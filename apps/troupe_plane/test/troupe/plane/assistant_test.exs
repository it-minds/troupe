defmodule Troupe.Plane.AssistantTest do
  @moduledoc """
  The plane's own model (#1441): one client, configured by settings and keyed by the
  deployment, every call kept, and the first purpose, a reading of the month's spend.
  Against a fake provider on one of this machine's own addresses.
  """

  use Troupe.Plane.DataCase, async: false

  import ExUnit.CaptureLog

  alias Troupe.Plane.{Admin, Assistant, Build, FakeModel, Identity, Ledger, Sessions, Settings}
  alias Troupe.Plane.Assistant.{Answers, Call, Client, UsageAnalysis}

  @key "sk-test-the-deployments-own-0451"
  @root %{subject: "root@example.test", role: :platform_admin, teams: []}
  @analysis %{"analysis" => "Most of the month went on fake-model-1 in engineering."}

  setup do
    Application.put_env(:troupe_plane, :assistant_key, @key)
    Application.put_env(:troupe_plane, :assistant_retry_ms, 0)

    on_exit(fn ->
      Application.delete_env(:troupe_plane, :assistant_key)
      Application.delete_env(:troupe_plane, :assistant_retry_ms)
    end)

    start_supervised!(Answers)
    :ok
  end

  # On, with the purpose on, at the fake provider answering `replies`.
  defp configure(replies, settings \\ %{}) do
    url = FakeModel.start!(replies)

    Map.merge(
      %{
        "assistant" => "true",
        "assistant_usage_analysis" => "true",
        "assistant_provider" => "openai",
        "assistant_base_url" => url,
        "assistant_model" => "fake-model-1"
      },
      settings
    )
    |> Enum.each(fn {key, value} -> {:ok, _} = Settings.put(key, value, "root@example.test") end)

    url
  end

  defp ask, do: Assistant.ask(UsageAnalysis, %{period: :this_month}, actor: "root@example.test")

  defp rows, do: Repo.all(Call)

  describe "the client" do
    test "reads a priced answer's cost from usage.cost, on digits" do
      configure([
        {200, [],
         FakeModel.answer(@analysis, %{
           "prompt_tokens" => 120,
           "completion_tokens" => 40,
           "cost" => 0.00042
         })}
      ])

      assert {:ok, @analysis, usage} = ask()
      assert usage.cost_micros == 420
      assert usage.priced
      assert usage.model == "fake-model-1"

      assert [row] = rows()
      assert row.purpose == "usage_analysis"
      assert row.outcome == "answered"
      assert {row.input_tokens, row.output_tokens, row.cost_micros} == {120, 40, 420}
      assert row.actor == "root@example.test"
      assert row.request_id == "chatcmpl-fake"
    end

    test "reads the gateway's cost header where the body has none, whatever the type" do
      configure(
        [
          {200, [{"x-litellm-response-cost", "1.05e-05"}, {"x-litellm-call-id", "litellm-7"}],
           FakeModel.answer(@analysis)}
        ],
        %{"assistant_provider" => "ollama"}
      )

      assert {:ok, _answer, %{cost_micros: 10, priced: true}} = ask()
      assert [%{request_id: "litellm-7", priced: true}] = rows()
    end

    test "says a call nobody priced is unpriced, at zero" do
      configure([{200, [], FakeModel.answer(@analysis)}])

      assert {:ok, _answer, %{cost_micros: 0, priced: false}} = ask()
      assert [%{priced: false, cost_micros: 0}] = rows()
    end

    test "asks once more without response_format when the provider refuses it with a 400" do
      configure([
        {400, [], %{"error" => %{"message" => "response_format is not supported"}}},
        {200, [], FakeModel.answer(@analysis)}
      ])

      assert {:ok, @analysis, _usage} = ask()

      assert_receive {:model_request, _path, _headers,
                      %{"response_format" => %{"type" => "json_schema"}}}

      assert_receive {:model_request, _path, _headers, second}
      refute Map.has_key?(second, "response_format")
      # The schema is in the instructions either way.
      assert hd(second["messages"])["content"] =~ ~s("required":["analysis"])
      assert [%{outcome: "answered_unformatted"}] = rows()
    end

    test "tries a 429 once more, and keeps one row that says so" do
      configure([{429, [], %{"error" => "slow down"}}, {200, [], FakeModel.answer(@analysis)}])

      assert {:ok, @analysis, _usage} = ask()
      assert [%{outcome: "answered_retried"}] = rows()
    end

    test "a 5xx twice is unreachable, in one row" do
      configure([{503, [], %{"error" => "down"}}])

      assert {:error, :provider_unreachable} = ask()
      assert_receive {:model_request, _, _, _}
      assert_receive {:model_request, _, _, _}
      refute_receive {:model_request, _, _, _}, 100
      assert [%{outcome: "unreachable_retried", priced: false}] = rows()
    end

    test "an answer that does not hold to the schema is malformed" do
      configure([{200, [], FakeModel.answer(%{"reading" => 42})}])

      assert {:error, :malformed_answer} = ask()
      assert [%{outcome: "malformed", input_tokens: 120}] = rows()
    end

    test "a refusal is the provider's, not a retry" do
      configure([{401, [], %{"error" => "bad key"}}])

      assert {:error, :provider_refused} = ask()
      assert [%{outcome: "refused"}] = rows()
    end

    test "names troupe-plane to a gateway in LiteLLM's metadata, and to every provider in the User-Agent" do
      configure([{200, [], FakeModel.answer(@analysis)}])
      assert {:ok, _answer, _usage} = ask()
      assert_receive {:model_request, "/v1/chat/completions", headers, body}

      assert headers["user-agent"] == "troupe-plane/" <> Build.version()
      assert headers["authorization"] == "Bearer " <> @key
      assert "troupe-plane" in body["metadata"]["tags"]
      assert "troupe-plane-usage_analysis" in body["metadata"]["tags"]

      assert body["metadata"]["spend_logs_metadata"] == %{
               "client" => "troupe-plane",
               "version" => Build.version(),
               "purpose" => "usage_analysis"
             }
    end

    test "sends an Ollama server the User-Agent alone" do
      configure([{200, [], FakeModel.answer(@analysis)}], %{"assistant_provider" => "ollama"})
      assert {:ok, _answer, _usage} = ask()
      assert_receive {:model_request, _path, headers, body}

      assert headers["user-agent"] =~ "troupe-plane/"
      refute Map.has_key?(body, "metadata")
    end

    test "puts Azure's key in api-key, at the deployment's address" do
      configure([{200, [], FakeModel.answer(@analysis)}], %{
        "assistant_provider" => "azure_openai"
      })

      assert {:ok, _answer, _usage} = ask()

      assert_receive {:model_request, "/openai/deployments/fake-model-1/chat/completions",
                      headers, _body}

      assert headers["api-key"] == @key
      refute Map.has_key?(headers, "authorization")
    end

    test "never says the key: not in an error, not in the log" do
      for reply <- [
            {401, [], %{"error" => @key}},
            {503, [], %{}},
            {200, [], FakeModel.answer("not json")}
          ] do
        Settings.invalidate()
        configure([reply])

        log =
          capture_log(fn ->
            result = ask()
            assert {:error, _class} = result
            refute inspect(result) =~ @key
            refute inspect(Assistant.error(elem(result, 1))) =~ @key
          end)

        refute log =~ @key
      end
    end

    test "reads a cost on its digits" do
      assert Client.micros(8.87) == 8_870_000
      assert Client.micros("0.000001") == 1
      assert Client.micros("0.0000019") == 1
      assert Client.micros("1.05e-05") == 10
      assert Client.micros(3) == 3_000_000
      assert Client.micros("free") == nil
      assert Client.micros(nil) == nil
    end
  end

  describe "the address" do
    test "is refused at save as a trigger's target is" do
      for url <- [
            "http://127.0.0.1:11434",
            "http://localhost:4000",
            "http://169.254.169.254/latest",
            "http://0.0.0.0:8080",
            "http://[fd00:ec2::254]/",
            "/v1",
            "file:///etc/passwd"
          ] do
        assert {:error, {:invalid, _reason}} = Settings.put("assistant_base_url", url, "root"),
               "#{url} was accepted"
      end

      assert {:ok, %{value: "http://10.1.2.3:4000/v1"}} =
               Settings.put("assistant_base_url", "http://10.1.2.3:4000/v1/", "root")
    end

    test "is checked again at every call: a name that now answers loopback is not asked" do
      configure([{200, [], FakeModel.answer(@analysis)}])
      Application.put_env(:troupe_plane, :notify_resolver, fn _host -> [{127, 0, 0, 1}] end)

      assert {:error, :provider_unreachable} = ask()
      refute_receive {:model_request, _, _, _}, 200
      assert [%{outcome: "unreachable"}] = rows()
    end
  end

  describe "the settings" do
    test "refuse anthropic, which does not speak Chat Completions" do
      assert {:error, {:invalid, reason}} =
               Settings.put("assistant_provider", "anthropic", "root")

      refute reason =~ "anthropic"
      assert {:ok, _} = Settings.put("assistant_provider", "gemini", "root")
    end

    test "show a purpose's switch only under assistant" do
      setting = Enum.find(Settings.all(), &(&1.key == "assistant_usage_analysis"))
      assert setting.shown_when == "assistant"
      assert setting.group == :assistant
      refute Map.has_key?(Enum.find(Settings.all(), &(&1.key == "assistant")), :shown_when)
    end

    test "are off by default, and say off before anything else" do
      assert Settings.get("assistant") == false
      assert Settings.get("assistant_usage_analysis") == false
      assert {:error, :assistant_off} = ask()

      {:ok, _} = Settings.put("assistant", "true", "root")
      assert {:error, :assistant_off} = ask()
      assert rows() == []
    end

    test "name each missing piece, and every ask answers not configured" do
      {:ok, _} = Settings.put("assistant", "true", "root")
      {:ok, _} = Settings.put("assistant_usage_analysis", "true", "root")
      Application.delete_env(:troupe_plane, :assistant_key)

      assert Assistant.missing() == [:key, :model]
      assert Assistant.note() =~ "Key: missing."
      assert Assistant.note() =~ "the model (assistant_model)"
      assert {:error, :assistant_not_configured} = ask()

      Application.put_env(:troupe_plane, :assistant_key, @key)
      {:ok, _} = Settings.put("assistant_model", "m", "root")
      {:ok, _} = Settings.put("assistant_provider", "azure_openai", "root")
      assert Assistant.missing() == [:url]
      assert Assistant.sentence(:assistant_not_configured) =~ "the address (assistant_base_url)"
      assert Assistant.note() =~ "Key: set."
      refute Assistant.note() =~ @key

      # Ollama needs no key, and its own address is somebody's machine, which the plane may not reach.
      {:ok, _} = Settings.put("assistant_provider", "ollama", "root")
      Application.delete_env(:troupe_plane, :assistant_key)
      assert Assistant.missing() == [:url]
      assert rows() == []
    end
  end

  describe "admin.assistant.usage" do
    setup do
      {:ok, group} =
        Identity.upsert_group(%{external_id: "engineering", display_name: "engineering"})

      {:ok, team} = Identity.enable_team(group, %{name: "engineering", budget_micros: 50_000_000})
      ada = person("ada@example.test", ["engineering"])
      {:ok, _} = ada |> Ecto.Changeset.change(budget_micros: 777_777) |> Repo.update()

      {:ok, _} =
        Sessions.create(%{id: "s-private-9f2", owner_subject: ada.subject, profile: "dev"})

      for {request, priced} <- [{"r-1", true}, {"r-2", false}] do
        {:ok, _} =
          Ledger.record(%{
            session_id: "s-private-9f2",
            team_id: team.id,
            owner_subject: ada.subject,
            model: "big-model",
            input_tokens: 1000,
            output_tokens: 300,
            cost_micros: if(priced, do: 2_500_000, else: 0),
            priced: priced,
            gateway_request_id: request
          })
      end

      %{team: team}
    end

    test "is a platform admin's" do
      bob = %{subject: "bob@example.test", role: :team_admin, teams: ["engineering"]}

      assert {:error, %{message: "forbidden", data: %{required_role: "platform_admin"}}} =
               Admin.assistant_usage(bob, nil, nil)
    end

    test "hands the model the ledger's figures and the ceilings, and never a person or a session" do
      configure([
        {200, [],
         FakeModel.answer(@analysis, %{
           "prompt_tokens" => 900,
           "completion_tokens" => 80,
           "cost" => "0.0031"
         })}
      ])

      assert {:ok, answer} = Admin.assistant_usage(@root, nil, "this_month")
      assert answer.analysis == @analysis["analysis"]
      assert answer.model == "fake-model-1"
      assert answer.cost_micros == 3100
      assert answer.priced
      assert %DateTime{} = answer.asked_at

      assert_receive {:model_request, _path, _headers, body}
      [_system, %{"content" => handed}] = body["messages"]
      figures = Jason.decode!(handed)

      assert figures["totals"]["calls"] == 2
      assert figures["totals"]["unpriced_calls"] == 1
      assert figures["totals"]["cost_micros"] == 2_500_000
      assert [%{"model" => "big-model", "calls" => 2}] = figures["by_model"]
      assert [%{"profile" => "dev"}] = figures["by_profile"]
      assert [%{"team" => "engineering"}] = figures["by_team"]

      assert [%{"team" => "engineering", "budget_micros" => 50_000_000}] =
               figures["ceilings"]["teams"]

      refute handed =~ "ada@example.test"
      refute handed =~ "s-private-9f2"
      refute handed =~ "777777"
      refute handed =~ "owner"
      refute handed =~ "session"
    end

    test "serves a repeat ask from the ten minutes it keeps, spending nothing" do
      configure([{200, [], FakeModel.answer(@analysis)}])

      assert {:ok, first} = Admin.assistant_usage(@root, nil, nil)
      assert {:ok, again} = Admin.assistant_usage(@root, nil, "this_month")
      assert again == first
      assert length(rows()) == 1
      assert_receive {:model_request, _, _, _}
      refute_receive {:model_request, _, _, _}, 100

      # Another team or period is another question.
      assert {:ok, _} = Admin.assistant_usage(@root, "engineering", nil)
      assert length(rows()) == 2
    end

    test "answers each class as unavailable, with the sentence a console shows" do
      assert {:error, %{message: "unavailable", data: %{class: "assistant_off", reason: off}}} =
               Admin.assistant_usage(@root, nil, nil)

      assert off =~ "off"

      for {reply, class} <- [
            {{401, [], %{}}, "provider_refused"},
            {{500, [], %{}}, "provider_unreachable"},
            {{200, [], FakeModel.answer(["not", "an", "object"])}, "malformed_answer"}
          ] do
        Answers.clear()
        configure([reply])

        assert {:error, %{message: "unavailable", data: %{class: ^class, reason: reason}}} =
                 Admin.assistant_usage(@root, nil, nil)

        assert is_binary(reason) and reason != ""
      end

      {:ok, _} = Settings.reset("assistant_model", "root")

      assert {:error, %{data: %{class: "assistant_not_configured", reason: reason}}} =
               Admin.assistant_usage(@root, nil, nil)

      assert reason =~ "assistant_model"
    end

    test "refuses a team that is not there and a period that is no period" do
      assert {:error, %{message: "not_found"}} = Admin.assistant_usage(@root, "nobody", nil)

      assert {:error, %{message: "invalid_params"}} =
               Admin.assistant_usage(@root, nil, "yesterday")
    end
  end

  describe "the record of calls" do
    test "is on a platform admin's overview for the calendar month, zeros when empty" do
      {:ok, overview} = Admin.overview(@root)

      assert overview.assistant.calls == 0
      assert overview.assistant.cost_micros == 0
      assert overview.assistant.unpriced == 0
      assert overview.assistant.since == Ledger.month_start()
      assert overview.assistant.asks == []

      configure([{200, [], FakeModel.answer(@analysis)}])
      assert {:ok, _answer, _usage} = ask()

      {:ok, overview} = Admin.overview(@root)
      assert %{calls: 1, unpriced: 1, asks: ["usage_analysis"]} = overview.assistant
    end

    test "is not on a team admin's overview" do
      {:ok, group} =
        Identity.upsert_group(%{external_id: "engineering", display_name: "engineering"})

      {:ok, _team} = Identity.enable_team(group, %{name: "engineering"})
      bob = %{subject: "bob@example.test", role: :team_admin, teams: ["engineering"]}

      {:ok, overview} = Admin.overview(bob)
      refute Map.has_key?(overview, :assistant)
    end

    test "loses its rows past thirteen months and keeps the younger" do
      now = DateTime.utc_now()

      for months <- [14, 12] do
        %Call{}
        |> Call.changeset(%{
          purpose: "usage_analysis",
          actor: "plane",
          outcome: "answered",
          occurred_at: DateTime.shift(now, month: -months)
        })
        |> Repo.insert!()
      end

      assert Assistant.sweep(now) == 1
      assert [young] = rows()
      assert DateTime.compare(young.occurred_at, DateTime.shift(now, month: -13)) == :gt
    end

    test "is a table of its own, read by when and by purpose and when" do
      %{rows: indexes} =
        Repo.query!("SELECT indexdef FROM pg_indexes WHERE tablename = 'assistant_calls'")

      definitions = Enum.map_join(indexes, "\n", &hd/1)
      assert definitions =~ ~r/\(occurred_at\)/
      assert definitions =~ ~r/\(purpose, occurred_at\)/
    end
  end
end
