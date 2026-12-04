defmodule Troupe.Plane.NotificationDeliveriesTest do
  @moduledoc """
  The plane tells a pod session's person of it itself, and records what became of each
  notification (#1345): a channel instance per choice, three attempts for a retry, the
  terminal state and its reason on the person's own list, nobody told one thing twice.

  That a pod's report reaches here over the control channel is in
  `Troupe.Plane.ControlTest`; that a run's ending is told and recorded, in
  `Troupe.Plane.TriggerNotifyTest`.
  """

  use Troupe.Plane.DataCase, async: false

  import Phoenix.ConnTest

  alias Troupe.Plane.{FakeWatch, Identity, Notifications, OIDC, Sessions, Tokens}
  alias Troupe.Plane.Notifications.{Deliveries, Delivery, Events}
  alias Troupe.Plane.Remote.Watch
  alias Troupe.Protocol.Token

  @endpoint Troupe.Plane.Web.Endpoint

  setup do
    team = team_with_grant("engineering", "dev", name: "engineering")
    bo = person("bo@example.test", ["engineering"])

    {:ok, session} =
      Sessions.create(%{id: "s-bo", owner_subject: bo.subject, profile: "dev", team_id: team.id})

    %{bo: bo, session: session}
  end

  describe "a pod session's events" do
    test "are each told on the person's open app, in the fixed shape, lifecycle only", context do
      FakeWatch.open(context.bo.subject)

      for {event, key, state, reason} <- [
            {"waiting", "call:c-1", "waiting", "approval"},
            {"turn_ended", "seq:7", "idle", nil},
            {"loop_stopped", "seq:9", "idle", "goal_complete"}
          ] do
        assert :ok = Events.session(report(event, key, state, reason))

        assert_receive {:told, "bo@example.test", "notifications.event", told}, 5_000

        assert Map.keys(told) |> Enum.sort() ==
                 ~w(at event id link reason session_id state team trigger)

        assert %{"event" => ^event, "state" => ^state, "reason" => ^reason} = told
        assert told["id"] == "s-bo:" <> key
        assert told["session_id"] == "s-bo"
        assert told["team"] == "engineering"
        assert told["trigger"] == nil
        assert told["link"] == "/app#/session/s-bo"
      end

      assert eventually(fn -> states(context.bo) == ~w(delivered delivered delivered) end)
    end

    test "of a session given to the team are told to each member and each person invited, never to others",
         context do
      ada = person("ada@example.test", ["engineering"])
      eve = person("eve@example.test", ["docs"])
      cy = person("cy@example.test", ["docs"])
      team = Identity.get_team("engineering")

      {:ok, _} =
        Sessions.create(%{
          id: "s-shared",
          owner_subject: context.bo.subject,
          profile: "dev",
          team_id: team.id,
          visibility: "team"
        })

      {:ok, _} = Sessions.grant_access("s-shared", eve.subject, "collaborator")

      for user <- [context.bo, ada, eve, cy], do: FakeWatch.open(user.subject)

      assert :ok =
               Events.session(%{
                 "session_id" => "s-shared",
                 "epoch" => 1,
                 "event" => "waiting",
                 "key" => "call:c-9",
                 "state" => "waiting",
                 "reason" => "question"
               })

      for subject <- ~w(bo@example.test ada@example.test eve@example.test) do
        assert_receive {:told, ^subject, "notifications.event",
                        %{"id" => "s-shared:call:c-9", "session_id" => "s-shared"}},
                       5_000
      end

      refute_receive {:told, "cy@example.test", _, _}, 300
      assert eventually(fn -> Repo.aggregate(Delivery, :count) == 3 end)
      assert Sessions.readers(Sessions.get("s-bo")) == ["bo@example.test"]
    end

    test "wait for an app of theirs to open, and are delivered once it takes them", context do
      backoff(2_000)

      assert :ok = Events.session(report("waiting", "call:c-1", "waiting", "question"))

      # Nobody's app was open at the first attempt: it waits for the next, recorded so.
      assert eventually(fn ->
               match?(
                 [
                   %Delivery{
                     state: "pending",
                     attempts: 1,
                     last_error: "no app was open"
                   }
                 ],
                 Repo.all(Delivery)
               )
             end)

      FakeWatch.open(context.bo.subject)

      assert_receive {:told, "bo@example.test", "notifications.event", %{"event" => "waiting"}},
                     5_000

      assert eventually(fn ->
               match?([%Delivery{state: "delivered", attempts: n}] when n > 1, Repo.all(Delivery))
             end)

      assert [%Delivery{delivered_at: %DateTime{}}] = Repo.all(Delivery)
    end

    test "that fail three times end undelivered, listed with the reason", context do
      assert :ok = Events.session(report("turn_ended", "seq:3", "idle", "agent_failed"))

      assert eventually(fn -> states(context.bo) == ["undelivered"] end)

      assert %{"result" => %{"instances" => ["app", "push"], "deliveries" => [listed]}} =
               rpc(context.bo, "me.notifications.deliveries", %{})

      assert %{
               "event" => "turn_ended",
               "instance" => "app",
               "state" => "undelivered",
               "attempts" => 3,
               "reason" => "no app was open",
               "session_id" => "s-bo",
               "team" => "engineering"
             } = listed

      # Nobody reads another person's.
      cy = person("cy@example.test", ["engineering"])

      assert %{"result" => %{"deliveries" => []}} =
               rpc(cy, "me.notifications.deliveries", %{})

      assert %{"error" => %{"data" => %{"field" => "limit"}}} =
               rpc(context.bo, "me.notifications.deliveries", %{"limit" => 0})
    end

    test "is a retry where an open app never takes it", context do
      Application.put_env(:troupe_plane, :notification_ack_ms, 50)
      on_exit(fn -> Application.delete_env(:troupe_plane, :notification_ack_ms) end)
      FakeWatch.open(context.bo.subject, silent: true)

      assert :ok = Events.session(report("waiting", "call:c-1", "waiting", "approval"))

      assert eventually(fn ->
               match?(
                 [
                   %Delivery{state: "undelivered", attempts: 3, last_error: "no open app took it"}
                 ],
                 Repo.all(Delivery)
               )
             end)
    end

    test "are told once, however often the pod reports one", context do
      FakeWatch.open(context.bo.subject)
      asked = report("waiting", "call:c-1", "waiting", "question")

      assert :ok = Events.session(asked)
      assert :ok = Events.session(asked)

      assert_receive {:told, "bo@example.test", "notifications.event", _told}, 5_000
      refute_receive {:told, _subject, _method, _told}, 300
      assert Repo.aggregate(Delivery, :count) == 1
    end

    test "go by the person's choice, named by channel instance", context do
      FakeWatch.open(context.bo.subject)

      assert {:ok, chosen} =
               Notifications.set(context.bo, %{
                 "event" => "waiting",
                 "instance" => "app",
                 "enabled" => false
               })

      assert chosen["instances"] == ["app", "push"]
      assert chosen["kinds"] == ["app", "push"]

      assert :ok = Events.session(report("waiting", "call:c-1", "waiting", "question"))
      refute_receive {:told, _subject, _method, _told}, 300
      assert Repo.aggregate(Delivery, :count) == 0

      # Another event is another choice.
      assert :ok = Events.session(report("turn_ended", "seq:4", "idle", nil))

      assert_receive {:told, "bo@example.test", "notifications.event",
                      %{"event" => "turn_ended"}},
                     5_000

      # An instance there is not is refused, by either name.
      for field <- ~w(instance kind) do
        assert {:error, %{data: %{field: ^field}}} =
                 Notifications.set(context.bo, %{
                   "event" => "waiting",
                   field => "pager",
                   "enabled" => false
                 })
      end
    end

    test "tell nobody of a session no person owns, or of one the pod no longer holds",
         context do
      {:ok, _} =
        Sessions.create(%{id: "s-svc", owner_subject: "svc:engineering/nightly", profile: "dev"})

      assert :ok =
               Events.session(%{
                 report("waiting", "call:c-1", "waiting", "approval")
                 | "session_id" => "s-svc"
               })

      assert Repo.aggregate(Delivery, :count) == 0

      {:ok, _} =
        context.session
        |> Ecto.Changeset.change(epoch: 3)
        |> Repo.update()

      assert {:error, :stale_epoch} =
               Events.session(%{
                 report("waiting", "call:c-2", "waiting", "approval")
                 | "epoch" => 2
               })

      assert {:error, :not_found} =
               Events.session(%{
                 report("waiting", "call:c-3", "waiting", "approval")
                 | "session_id" => "s-none"
               })

      assert {:error, :invalid} = Events.session(report("said_something", "seq:1", "idle", nil))
      assert Repo.aggregate(Delivery, :count) == 0
    end
  end

  describe "a delivery left pending by a stop" do
    test "is ended undelivered with the reason once nothing has touched it for the stale period",
         context do
      now = DateTime.utc_now()

      row = fn key, touched ->
        %{
          id: Ecto.UUID.generate(),
          user_id: context.bo.id,
          key: key,
          event: "waiting",
          instance: "app",
          session_id: "s-bo",
          team: "engineering",
          payload: %{},
          state: "pending",
          attempts: 1,
          inserted_at: touched,
          updated_at: touched
        }
      end

      # The task that was making the attempts died with the plane; the other is still being
      # tried, its last attempt a moment ago.
      Repo.insert_all(Delivery, [
        row.("s-bo:dead", DateTime.add(now, -11 * 60, :second)),
        row.("s-bo:live", DateTime.add(now, -20, :second))
      ])

      assert Deliveries.end_stale(now) == 1
      assert Deliveries.end_stale(now) == 0

      assert %{"result" => %{"deliveries" => listed}} =
               rpc(context.bo, "me.notifications.deliveries", %{})

      by_state = Map.new(listed, &{&1["state"], &1})
      assert %{"reason" => reason} = by_state["undelivered"]
      assert reason =~ "the plane stopped before this was sent"
      assert %{"reason" => nil} = by_state["pending"]
    end
  end

  describe "a watch" do
    test "writes a session's event as notifications.event, and acknowledges it", context do
      event = %{"id" => "s-bo:seq:1", "event" => "turn_ended", "session_id" => "s-bo"}
      state = %{user: context.bo}
      ref = make_ref()

      assert {:push, {:text, frame}, ^state} =
               Watch.handle_info({:notification_event, event, {self(), ref}}, state)

      assert %{"method" => "notifications.event", "params" => ^event} = Jason.decode!(frame)
      assert_receive {:notification_told, ^ref}
    end
  end

  # -- helpers ----------------------------------------------------------------

  defp report(event, key, state, reason) do
    %{
      "session_id" => "s-bo",
      "epoch" => 1,
      "event" => event,
      "key" => key,
      "state" => state,
      "reason" => reason
    }
  end

  defp states(user) do
    Repo.all(
      from(d in Delivery, where: d.user_id == ^user.id, order_by: d.inserted_at, select: d.state)
    )
  end

  defp backoff(ms) do
    Application.put_env(:troupe_plane, :notification_backoff_ms, ms)
    on_exit(fn -> Application.put_env(:troupe_plane, :notification_backoff_ms, 0) end)
  end

  defp rpc(user, method, params) do
    {:ok, token, _payload} =
      Tokens.mint(
        %{
          "sub" => user.subject,
          "name" => user.display_name,
          "scopes" => Enum.map(Token.scopes_for("owner"), &Atom.to_string/1)
        },
        audience: OIDC.audience()
      )

    build_conn()
    |> Plug.Conn.put_req_header("content-type", "application/json")
    |> Plug.Conn.put_req_header("authorization", "Bearer " <> token)
    |> post(
      "/rpc",
      Jason.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params})
    )
    |> Map.fetch!(:resp_body)
    |> Jason.decode!()
  end
end
