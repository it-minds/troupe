defmodule Troupe.Plane.ReconcileTest do
  @moduledoc """
  The ledger and the gateway, compared.

  Two systems keep a record of the same spend for different reasons, and the reconcile
  says whether they agree. The done item asks for two things: that a gateway request id
  is accepted exactly once, and that injected drift is reported — so every test here
  injects a specific kind of disagreement and checks it is named rather than summed away.
  """

  use Troupe.Plane.DataCase, async: false

  alias Troupe.Plane.{Audit, Ledger, Reconcile, Repo, Sessions}
  alias Troupe.Plane.Ledger.UsageRecord

  @moduletag timeout: 60_000

  setup do
    team = team_with_grant("engineering", "dev", name: "engineering", budget_micros: 0)
    user = person("ada@example.test", ["engineering"])

    {:ok, session} =
      Sessions.create(%{
        id: "s-#{System.unique_integer([:positive])}",
        owner_id: user.id,
        owner_subject: user.subject,
        team_id: team.id,
        profile: "dev",
        state: "active",
        epoch: 1
      })

    to = DateTime.utc_now() |> DateTime.add(1, :hour)
    from = DateTime.add(to, -2, :hour)

    %{team: team, user: user, session: session, from: from, to: to}
  end

  describe "the ledger itself" do
    test "accepts each gateway request id exactly once", context do
      attrs = usage(context, "req-1", 500)

      assert {:ok, first} = Ledger.record(attrs)

      # A repeat is a success, not an error: a worker replaying a queued report after a
      # reconnect has done nothing wrong and must not be told it has.
      assert {:duplicate, second} = Ledger.record(attrs)
      assert first.id == second.id
      assert Ledger.spent_micros(context.team.id) == 500

      # And a second report with different numbers does not overwrite the first. What
      # the gateway billed is what the first report said.
      assert {:duplicate, standing} = Ledger.record(usage(context, "req-1", 9_999))
      assert standing.cost_micros == 500
      assert Ledger.spent_micros(context.team.id) == 500
    end

    test "two different calls are two records", context do
      {:ok, _} = Ledger.record(usage(context, "req-1", 500))
      {:ok, _} = Ledger.record(usage(context, "req-2", 250))

      assert Ledger.spent_micros(context.team.id) == 750
      assert MapSet.size(Ledger.request_ids(context.from, context.to)) == 2
    end
  end

  describe "reconciling" do
    test "agreement is reported as agreement", context do
      {:ok, _} = Ledger.record(usage(context, "req-1", 500))
      {:ok, _} = Ledger.record(usage(context, "req-2", 250))

      result =
        Reconcile.compare(
          [gateway("req-1", 500), gateway("req-2", 250)],
          context.from,
          context.to
        )

      assert result.clean?
      assert result.drift_micros == 0
      assert result.missing == []
      assert result.extra == []
      assert result.mismatched == []
      assert result.gateway_records == 2
      assert result.ledger_records == 2
    end

    test "a call the gateway billed and the ledger never saw is named", context do
      {:ok, _} = Ledger.record(usage(context, "req-1", 500))

      result =
        Reconcile.compare(
          [gateway("req-1", 500), gateway("req-lost", 300)],
          context.from,
          context.to
        )

      refute result.clean?
      assert [%{request_id: "req-lost", cost_micros: 300}] = result.missing
      assert result.extra == []
      assert result.drift_micros == 300
    end

    test "a call the ledger has and the gateway does not is named separately", context do
      {:ok, _} = Ledger.record(usage(context, "req-1", 500))
      {:ok, _} = Ledger.record(usage(context, "req-phantom", 700))

      result = Reconcile.compare([gateway("req-1", 500)], context.from, context.to)

      refute result.clean?
      assert result.missing == []
      assert [%{request_id: "req-phantom", cost_micros: 700}] = result.extra
      assert result.drift_micros == 700
    end

    test "a call folded out of a log with no gateway is unmetered, not extra", context do
      {:ok, _} = Ledger.record(usage(context, "req-1", 500))
      # What `Troupe.Session.Usage` synthesises for a turn logged before a gateway told
      # anyone what it cost: real tokens, no cost, and an id no gateway would mint.
      {:ok, _} = Ledger.record(%{usage(context, "seq:s-old:12", 0) | model: "unknown"})

      result = Reconcile.compare([gateway("req-1", 500)], context.from, context.to)

      assert result.extra == []
      assert [%{request_id: "seq:s-old:12", cost_micros: 0}] = result.unmetered

      # And it is not drift: nothing was billed twice and nothing was lost, so the
      # comparison is still clean.
      assert result.drift_micros == 0
      assert result.clean?
    end

    test "a cost both have and disagree about is named with both numbers", context do
      {:ok, _} = Ledger.record(usage(context, "req-1", 500))

      result = Reconcile.compare([gateway("req-1", 650)], context.from, context.to)

      refute result.clean?
      assert [mismatch] = result.mismatched
      assert mismatch.request_id == "req-1"
      assert mismatch.gateway_micros == 650
      assert mismatch.ledger_micros == 500
      assert mismatch.session_id == context.session.id
      assert result.drift_micros == 150
    end

    test "drift over the threshold is distinguished from drift under it", context do
      {:ok, _} = Ledger.record(usage(context, "req-1", 500))

      small =
        Reconcile.compare(
          [gateway("req-1", 500), gateway("req-lost", 10)],
          context.from,
          context.to,
          threshold_micros: 1_000
        )

      refute small.clean?
      refute small.over_threshold?

      large =
        Reconcile.compare(
          [gateway("req-1", 500), gateway("req-lost", 50_000)],
          context.from,
          context.to,
          threshold_micros: 1_000
        )

      assert large.over_threshold?
    end

    test "only the window is compared", context do
      {:ok, _} = Ledger.record(usage(context, "req-now", 500))

      long_ago = DateTime.add(context.from, -30, :day)
      {:ok, _} = Ledger.record(usage(context, "req-then", 900, occurred_at: long_ago))

      result = Reconcile.compare([gateway("req-now", 500)], context.from, context.to)

      assert result.clean?
      assert result.ledger_records == 1
    end

    test "a gateway's own shapes are read, whatever it calls things", context do
      {:ok, _} = Ledger.record(usage(context, "req-1", 1_500_000))

      # LiteLLM reports whole currency units as a float, under `data`, keyed `id`.
      body = %{"data" => [%{"id" => "req-1", "spend" => 1.5, "model" => "m"}]}

      fetched = fn _from, _to -> {:ok, normalise(body)} end
      assert {:ok, records} = Reconcile.fetch(context.from, context.to, fetcher: fetched)

      result = Reconcile.compare(records, context.from, context.to)
      assert result.clean?, "1.5 units should read as 1,500,000 micros"
    end

    test "with no gateway configured it says so rather than reporting a clean ledger", context do
      assert {:error, :no_gateway_configured} = Reconcile.fetch(context.from, context.to)
    end
  end

  defmodule FakeGateway do
    @moduledoc false
    @behaviour Plug

    import Plug.Conn

    @impl Plug
    def init(state), do: state

    @impl Plug
    def call(conn, {test, store}) do
      conn = fetch_query_params(conn)
      send(test, {:query, conn.query_params})

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(Agent.get(store, & &1)))
    end
  end

  describe "the window request to a gateway" do
    setup context do
      {:ok, store} = Agent.start_link(fn -> [] end)

      server =
        start_supervised!(
          {Bandit,
           plug: {FakeGateway, {self(), store}},
           port: 0,
           ip: {127, 0, 0, 1},
           startup_log: false}
        )

      {:ok, {_ip, port}} = ThousandIsland.listener_info(server)

      previous = Application.get_env(:troupe_plane, :gateway)
      Application.put_env(:troupe_plane, :gateway, base_url: "http://127.0.0.1:#{port}", key: "k")

      on_exit(fn ->
        if previous,
          do: Application.put_env(:troupe_plane, :gateway, previous),
          else: Application.delete_env(:troupe_plane, :gateway)
      end)

      Map.put(context, :answer, fn body -> Agent.update(store, fn _old -> body end) end)
    end

    test "asks by day for one row per request", context do
      context.answer.([])

      assert {:ok, []} = Reconcile.fetch(context.from, context.to)

      assert_receive {:query, query}
      assert query["start_date"] == context.from |> DateTime.to_date() |> Date.to_iso8601()
      assert query["end_date"] == context.to |> DateTime.to_date() |> Date.to_iso8601()
      assert query["summarize"] == "false"
    end

    test "a summarised answer, a row with no request id, is refused", context do
      context.answer.([%{"startTime" => "2026-12-10", "spend" => 1.5, "models" => %{"m" => 1.5}}])

      assert {:error, :summarised_spend_log} = Reconcile.fetch(context.from, context.to)
    end

    test "a cost is read to micros without a float, the way the stream cost is", context do
      at = context.from |> DateTime.add(1, :minute) |> DateTime.to_iso8601()

      context.answer.([
        %{"request_id" => "a", "spend" => "0.0000125", "startTime" => at},
        %{"request_id" => "b", "spend" => "0.12345678", "startTime" => at},
        %{"request_id" => "c", "spend" => 1.05e-5, "startTime" => at},
        %{"request_id" => "d", "spend" => nil, "cost" => "2", "startTime" => at}
      ])

      assert {:ok, records} = Reconcile.fetch(context.from, context.to)

      assert Map.new(records, &{&1["request_id"], &1["cost_micros"]}) ==
               %{"a" => 12, "b" => 123_456, "c" => 10, "d" => 2_000_000}
    end

    test "rows outside the window, on its whole days, are left out", context do
      inside = context.from |> DateTime.add(10, :minute) |> DateTime.to_iso8601()
      before = context.from |> DateTime.add(-1, :minute) |> DateTime.to_iso8601()

      context.answer.([
        %{"request_id" => "in", "spend" => 1, "startTime" => inside},
        %{"request_id" => "before", "spend" => 1, "startTime" => before},
        %{"request_id" => "after", "spend" => 1, "startTime" => DateTime.to_iso8601(context.to)}
      ])

      assert {:ok, [%{"request_id" => "in"}]} = Reconcile.fetch(context.from, context.to)
    end
  end

  describe "pricing unpriced calls" do
    test "a dry run says what it would price and writes nothing", context do
      {:ok, _} = Ledger.record(unpriced(context, "req-late"))

      assert {:ok, result} =
               Reconcile.price_unpriced([gateway("req-late", 4_000)], context.from, context.to)

      refute result.written?
      assert [%{request_id: "req-late", cost_micros: 4_000, team: "engineering"}] = result.calls
      assert result.total_micros == 4_000

      stored = Repo.get_by!(UsageRecord, gateway_request_id: "req-late")
      refute stored.priced
      assert stored.cost_micros == 0
      assert Ledger.spent_micros(context.team.id) == 0
      assert Audit.list(kind: "ledger") == []
    end

    test "an unpriced call the gateway now prices takes its figure, and what is summed follows",
         context do
      {:ok, _} = Ledger.record(usage(context, "req-priced", 1_000))
      {:ok, _} = Ledger.record(unpriced(context, "req-late"))

      # Read once before, so a remembered sum would be what is read after.
      assert Ledger.spent_micros(context.team.id) == 1_000
      assert %{calls: 1} = Ledger.unpriced({:team, context.team})

      assert {:ok, result} =
               Reconcile.price_unpriced([gateway("req-late", 4_000)], context.from, context.to,
                 write: true
               )

      assert result.written?
      assert [%{request_id: "req-late", cost_micros: 4_000}] = result.calls
      period = Calendar.strftime(DateTime.utc_now(), "%Y-%m")

      assert [%{team: "engineering", period: ^period, calls: 1, cost_micros: 4_000}] =
               result.by_team

      stored = Repo.get_by!(UsageRecord, gateway_request_id: "req-late")
      assert stored.priced
      assert stored.cost_micros == 4_000
      assert %DateTime{} = stored.repriced_at
      assert Repo.get_by!(UsageRecord, gateway_request_id: "req-priced").repriced_at == nil

      assert Ledger.spent_micros(context.team.id) == 5_000
      assert Ledger.spent_micros_for(context.user.subject) == 5_000
      assert Ledger.session_cost_micros(context.session.id) == 5_000
      assert Ledger.unpriced({:team, context.team}) == nil
      assert Ledger.unpriced({:person, context.user.subject}) == nil

      assert [event] = Audit.list(kind: "ledger")
      assert event.action == "ledger.reprice"
      assert event.actor == "system:ledger.reconcile"
      assert %{"calls" => 1, "cost_micros" => 4_000, "still_unpriced" => 0} = event.detail
    end

    test "a call the gateway still has no cost for stays unpriced", context do
      {:ok, _} = Ledger.record(unpriced(context, "req-unknown"))
      {:ok, _} = Ledger.record(unpriced(context, "req-zero"))

      assert {:ok, result} =
               Reconcile.price_unpriced([gateway("req-zero", 0)], context.from, context.to,
                 write: true
               )

      assert result.calls == []
      assert result.still_unpriced == 2
      assert %{calls: 2} = Ledger.unpriced({:team, context.team})
      assert [%{detail: %{"calls" => 0, "still_unpriced" => 2}}] = Audit.list(kind: "ledger")
    end

    test "a priced call that disagrees is reported by the comparison and never changed",
         context do
      {:ok, _} = Ledger.record(usage(context, "req-1", 500))

      assert {:ok, result} =
               Reconcile.price_unpriced([gateway("req-1", 650)], context.from, context.to,
                 write: true
               )

      assert result.calls == []
      assert Repo.get_by!(UsageRecord, gateway_request_id: "req-1").cost_micros == 500

      assert [%{request_id: "req-1", gateway_micros: 650, ledger_micros: 500}] =
               Reconcile.compare([gateway("req-1", 650)], context.from, context.to).mismatched
    end

    test "the gateway is asked for each unpriced call by its id, and answers only for it",
         context do
      {:ok, _} = Ledger.record(unpriced(context, "req-late"))
      {:ok, _} = Ledger.record(%{unpriced(context, "seq:s-old:3") | model: "unknown"})

      test_pid = self()

      # A gateway that ignores the filter and answers with its whole log.
      requester = fn request_id, _occurred_at ->
        send(test_pid, {:asked, request_id})
        {:ok, [gateway("req-late", 4_000), gateway("req-other", 9_000)]}
      end

      rows = Ledger.unpriced_records(context.from, context.to)
      assert {:ok, [%{"request_id" => "req-late"}]} = Reconcile.fetch_requests(rows, requester: requester)
      assert_received {:asked, "req-late"}
      refute_received {:asked, "seq:s-old:3"}

      assert {:error, :no_gateway_configured} = Reconcile.fetch_requests(rows)
    end

    test "the task's report says a dry run is one, by team and month", context do
      {:ok, _} = Ledger.record(unpriced(context, "req-late"))

      {:ok, result} =
        Reconcile.price_unpriced([gateway("req-late", 4_000)], context.from, context.to)

      report = Mix.Tasks.Troupe.Ledger.Reconcile.priced_report(result)

      assert report =~ "would price    : 1 call(s), 4000 micros"
      assert report =~ "still unpriced : 0"
      assert report =~ "a dry run: nothing is written without --write"
      assert report =~ "engineering  #{Calendar.strftime(DateTime.utc_now(), "%Y-%m")}  1 call(s)"
      assert report =~ "would price  req-late  4000"
    end
  end

  # -- helpers ----------------------------------------------------------------

  defp unpriced(context, request_id) do
    context |> usage(request_id, 0) |> Map.put(:priced, false)
  end

  defp usage(context, request_id, cost_micros, opts \\ []) do
    %{
      session_id: context.session.id,
      team_id: context.team.id,
      owner_subject: context.user.subject,
      model: "fake-model",
      input_tokens: 10,
      output_tokens: 2,
      cost_micros: cost_micros,
      gateway_request_id: request_id,
      occurred_at: Keyword.get(opts, :occurred_at, DateTime.utc_now())
    }
  end

  defp gateway(request_id, cost_micros) do
    %{"request_id" => request_id, "cost_micros" => cost_micros, "model" => "fake-model"}
  end

  # The normalisation `Reconcile.fetch/3` does for an HTTP gateway, applied by hand so
  # the test can exercise it without an HTTP server.
  defp normalise(%{"data" => records}) do
    Enum.map(records, fn record ->
      %{
        "request_id" => record["id"],
        "cost_micros" => round(record["spend"] * 1_000_000),
        "model" => record["model"]
      }
    end)
  end
end
