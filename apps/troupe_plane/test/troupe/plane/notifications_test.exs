defmodule Troupe.Plane.NotificationsTest do
  @moduledoc """
  What each person chose to be told about, and where (#1329): the five events by the two
  kinds of channel, each on until the person turns it off, kept on the plane so the choice
  is the same in every client of theirs, and never anybody else's to read or set.

  That a run's ending honours it is in `Troupe.Plane.TriggerNotifyTest`, beside the rest of
  what a trigger tells the people it names.
  """

  use Troupe.Plane.DataCase, async: false

  import Phoenix.ConnTest

  alias Troupe.Plane.{Notifications, OIDC, Tokens}
  alias Troupe.Plane.Notifications.Preference
  alias Troupe.Plane.Remote.Watch
  alias Troupe.Protocol.Token

  @endpoint Troupe.Plane.Web.Endpoint

  @events ~w(waiting turn_ended loop_stopped run_ended run_failed feedback)

  setup do
    team_with_grant("engineering", "dev", name: "engineering")

    %{
      ada: person("ada@example.test", ["engineering"]),
      bo: person("bo@example.test", ["engineering"])
    }
  end

  describe "me.notifications" do
    test "answers every event on every kind of channel, on for a person who chose nothing",
         context do
      assert %{"result" => %{"kinds" => ["app", "push"], "events" => events}} =
               rpc(context.ada, "me.notifications", %{})

      assert Enum.map(events, & &1["event"]) == @events
      assert Enum.all?(events, &(&1["channels"] == %{"app" => true, "push" => true}))
      assert Repo.aggregate(Preference, :count) == 0

      # It says what it takes, so a client keeps the choices here only on a plane that has it.
      assert %{"result" => %{"capabilities" => %{"notifications" => true}}} =
               rpc(context.ada, "initialize", %{"protocol_version" => "1"})
    end

    test "keeps one choice, for the person who made it and nobody else", context do
      off = %{"event" => "turn_ended", "kind" => "app", "enabled" => false}

      assert %{"result" => %{"events" => events}} =
               rpc(context.ada, "me.notifications.set", off)

      assert channels(events, "turn_ended") == %{"app" => false, "push" => true}
      assert channels(events, "waiting") == %{"app" => true, "push" => true}

      # Asked again, as another install of theirs asks, it is as they left it.
      assert %{"result" => %{"events" => again}} = rpc(context.ada, "me.notifications", %{})
      assert again == events

      assert %{"result" => %{"events" => others}} = rpc(context.bo, "me.notifications", %{})
      assert channels(others, "turn_ended") == %{"app" => true, "push" => true}

      # Said twice it is one row, and it turns back on.
      assert %{"result" => _same} = rpc(context.ada, "me.notifications.set", off)
      assert Repo.aggregate(Preference, :count) == 1

      assert %{"result" => %{"events" => on}} =
               rpc(context.ada, "me.notifications.set", %{off | "enabled" => true})

      assert channels(on, "turn_ended") == %{"app" => true, "push" => true}
    end

    test "refuses an event, a kind or a value there is not", context do
      good = %{"event" => "waiting", "kind" => "app", "enabled" => false}

      for {field, value} <- [
            {"event", "mentions"},
            {"kind", "email"},
            {"kind", "slack"},
            {"enabled", "no"}
          ] do
        assert %{"error" => %{"message" => "invalid_params", "data" => %{"field" => ^field}}} =
                 rpc(context.ada, "me.notifications.set", %{good | field => value})
      end

      assert Repo.aggregate(Preference, :count) == 0
    end
  end

  describe "wanting/3" do
    test "leaves out who turned the event off on that kind, and adds nobody", context do
      both = [context.ada.subject, context.bo.subject]

      {:ok, _} =
        Notifications.set(context.ada, %{
          "event" => "run_failed",
          "kind" => "push",
          "enabled" => false
        })

      assert Notifications.wanting(both, "run_failed", "push") == [context.bo.subject]
      # Another kind, and another event, are other choices.
      assert Notifications.wanting(both, "run_failed", "app") == both
      assert Notifications.wanting(both, "run_ended", "push") == both
      assert Notifications.wanting([], "run_ended", "app") == []

      assert Notifications.run_event(%{"state" => "failed"}) == "run_failed"
      assert Notifications.run_event(%{"state" => "done"}) == "run_ended"
    end
  end

  describe "a change" do
    test "is told to the person's watch, and only theirs", context do
      :ok = Notifications.subscribe()

      {:ok, chosen} =
        Notifications.set(context.ada, %{
          "event" => "waiting",
          "kind" => "app",
          "enabled" => false
        })

      assert_receive {:notifications_changed, "ada@example.test", ^chosen}

      state = %{user: context.ada}

      assert {:push, {:text, frame}, ^state} =
               Watch.handle_info({:notifications_changed, "ada@example.test", chosen}, state)

      assert %{"method" => "notifications.changed", "params" => ^chosen} = Jason.decode!(frame)

      theirs = %{user: context.bo}

      assert {:ok, ^theirs} =
               Watch.handle_info({:notifications_changed, "ada@example.test", chosen}, theirs)
    end
  end

  defp channels(events, event), do: Enum.find(events, &(&1["event"] == event))["channels"]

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
