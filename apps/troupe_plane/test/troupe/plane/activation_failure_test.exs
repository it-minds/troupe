defmodule Troupe.Plane.ActivationFailureTest do
  @moduledoc """
  A session its pods cannot wake is said, and tried again with a growing wait (#1459).

  Before, a pod's refusal put the session back to sleep with nothing on its row, the person
  was told the pod did not accept it, and the next open tried again the same way, for ever.
  These pin what the row keeps (class, sentence, tries, when the next is due), the wait
  doubling, the scaler's pass leaving a session alone until it is due, the park after three
  tries a try cannot change, Try again, and that a wake clears it all.
  """

  use Troupe.Plane.DataCase, async: false

  import Ecto.Query

  alias Troupe.Plane.{Admin, FakePod, Harness, Identity, Repo, Sessions}
  alias Troupe.Plane.Admin.API
  alias Troupe.Plane.Control.{Connections, Listener}
  alias Troupe.Plane.Sessions.Session

  @moduletag timeout: 60_000

  setup do
    start_supervised!({Registry, keys: :duplicate, name: Troupe.Plane.Control.Registry})
    start_supervised!(Connections)
    start_supervised!(Troupe.Plane.Singleton)
    start_supervised!({Listener, port: 0, verify: &FakePod.verify/1})

    team = team_with_grant("engineering", "dev", name: "engineering")
    user = person("ada@example.test", ["engineering"])

    %{port: Listener.port(), team: team, user: user}
  end

  test "a refused wake keeps the session waiting with why on its row, and gives its room back",
       context do
    %{worker_id: pod} =
      refusing(context, "object_missing", "its workspace archive is missing from storage")

    session = dormant!(context)

    assert {:ok, answer} = open(session, context)
    assert_receive {:pushed, "session.activate", _}, 5_000

    # The person is told it waits, and why, rather than that a pod did not accept it.
    assert %{"state" => "pending", "step" => "not_woken", "reason" => reason} = answer
    assert reason =~ "missing from storage"
    assert %{"class" => "object_missing", "attempts" => 1} = answer["activation_error"]

    row = Sessions.get(session.id)
    assert row.state == "pending"
    assert is_nil(row.worker_id)

    assert %{
             "class" => "object_missing",
             "message" => "its workspace archive is missing from storage",
             "attempts" => 1
           } = row.activation_error

    # The first wait is the scaler's pass.
    assert wait_ms(row) == 15_000
    assert Map.get(placement("dev").capacities, pod, 0) == 0

    # `session.get` carries it, as the session's page reads it.
    assert {:ok, %{"activation_error" => %{"attempts" => 1}}} =
             Harness.call("session.get", %{"session_id" => session.id}, as(context.user))
  end

  test "each refusal after doubles the wait, and the scaler's pass leaves the session until it is due",
       context do
    refusing(context, "object_missing", "gone from storage")
    session = dormant!(context)
    assert {:ok, _waiting} = open(session, context)

    # Not due: the pass does not try it.
    refute Enum.any?(Sessions.pending_for("dev"), &(&1.id == session.id))

    due!(session.id)
    assert Enum.any?(Sessions.pending_for("dev"), &(&1.id == session.id))

    # The pass's try is refused too: the room is not what is missing, so the pass goes on.
    assert {:error, :not_woken} = Harness.admit(Sessions.get(session.id))
    assert wait_ms(Sessions.get(session.id)) == 30_000

    due!(session.id)
    assert {:error, :not_woken} = Harness.admit(Sessions.get(session.id))
    row = Sessions.get(session.id)
    assert wait_ms(row) == 60_000
    assert row.activation_error["attempts"] == 3

    # A cause that may change keeps being tried: a missing object can be an outage.
    due!(session.id)
    assert {:error, :not_woken} = Harness.admit(Sessions.get(session.id))

    assert %Session{state: "pending", activation_error: %{"attempts" => 4}} =
             Sessions.get(session.id)
  end

  test "the wait stops growing at ten minutes", context do
    session = dormant!(context)

    for _try <- 1..8, do: {:ok, _} = Sessions.activation_failed(session.id, "other", "no")

    assert wait_ms(Sessions.get(session.id)) == 600_000
  end

  test "three refusals a try cannot change park the session read-only, said with what failed",
       context do
    refusing(
      context,
      "restore_refused",
      "its workspace archive could not be unpacked: unsafe path"
    )

    session = dormant!(context)

    assert {:ok, %{"state" => "pending"}} = open(session, context)
    assert {:error, :not_woken} = Harness.admit(Sessions.get(session.id))
    assert {:error, :not_woken} = Harness.admit(Sessions.get(session.id))

    parked = Sessions.get(session.id)
    assert parked.state == "read_only"
    assert is_nil(parked.worker_id)
    assert %{"class" => "restore_refused", "attempts" => 3} = parked.activation_error

    # Refused before any pod is asked, with what failed, and nothing tries it again.
    flush_pushes()
    assert {:error, error} = open(parked, context)
    assert error.message == "forbidden"
    assert error.data.reason =~ "could not be woken: its workspace archive could not be unpacked"
    assert error.data.reason =~ "it is read-only now"
    refute_receive {:pushed, "session.activate", _}, 200

    assert {:error, %{message: "conflict"}} =
             Harness.call("session.retry", %{"session_id" => session.id}, as(context.user))
  end

  test "Try again wakes the session at once, and a wake clears the failure", context do
    _pod = FakePod.enrol(context.port, "dev-token", "troupe-w-dev-0")
    session = dormant!(context)

    # Woken once and refused: waiting, its next try a quarter of a minute away.
    {:ok, woken} = Sessions.activate(session.id)
    {:ok, _} = Sessions.wait(woken.id, nil)

    {:ok, _} =
      Sessions.activation_failed(woken.id, "other", "the pod could not reach object storage")

    refute Enum.any?(Sessions.pending_for("dev"), &(&1.id == session.id))

    assert {:ok, row} =
             Harness.call("session.retry", %{"session_id" => session.id}, as(context.user))

    assert_receive {:pushed, "session.activate", _}, 5_000

    assert row["state"] == "active"
    assert row["activation_error"] == nil
    assert Sessions.get(session.id).activation_error == nil
  end

  test "Try again makes the next try due now, and the wait after it the first again", context do
    session = dormant!(context)
    {:ok, _} = Sessions.wait(session.id, nil)
    {:ok, _} = Sessions.activation_failed(session.id, "object_missing", "gone")
    {:ok, _} = Sessions.activation_failed(session.id, "object_missing", "gone")

    assert {:ok, retried} = Sessions.retry(session.id)
    assert retried.activation_error["attempts"] == 2
    assert retried.activation_error["next_at"] == nil
    assert Enum.any?(Sessions.pending_for("dev"), &(&1.id == session.id))

    # And the wait after the next failure is the first one again.
    {:ok, _} = Sessions.activation_failed(session.id, "object_missing", "gone")
    assert wait_ms(Sessions.get(session.id)) == 15_000
  end

  test "admin.sessions.list shows why a session could not be woken", context do
    Application.put_env(:troupe_plane, :platform_admin_group, "platform")
    on_exit(fn -> Application.delete_env(:troupe_plane, :platform_admin_group) end)
    {:ok, group} = Identity.upsert_group(%{external_id: "platform", display_name: "platform"})
    {:ok, _} = Identity.enable_team(group, %{name: "platform"})
    root = person("root@example.test", ["platform"])

    session = dormant!(context)

    {:ok, _} =
      Sessions.activation_failed(
        session.id,
        "decrypt_failed",
        "a part of its history would not decrypt"
      )

    assert {:ok, rows} = API.call("admin.sessions.list", %{}, Admin.actor_for(root))
    listed = Enum.find(rows, &(&1.id == session.id))
    assert %{"class" => "decrypt_failed", "attempts" => 1} = listed.activation_error
  end

  defp refusing(context, class, message) do
    refused = %{
      "code" => -32_603,
      "message" => "internal_error",
      "data" => %{"reason" => "inspected", "class" => class, "message" => message}
    }

    FakePod.enrol(context.port, "dev-token", "troupe-w-dev-0",
      refuse: %{"session.activate" => refused}
    )
  end

  defp dormant!(context) do
    {:ok, session} =
      Sessions.create(%{
        id: "s-wake-#{System.unique_integer([:positive])}",
        owner_id: context.user.id,
        owner_subject: context.user.subject,
        team_id: context.team.id,
        profile: "dev",
        visibility: "private",
        state: "dormant",
        epoch: 1
      })

    session
  end

  defp open(session, context) do
    Harness.call(
      "session.open",
      %{"session_id" => session.id, "mode" => "activate"},
      as(context.user)
    )
  end

  defp as(user), do: %{user: user, platform_admin?: false}

  defp wait_ms(%Session{activation_error: %{"last_at" => last, "next_at" => next}}) do
    {:ok, last, _} = DateTime.from_iso8601(last)
    {:ok, next, _} = DateTime.from_iso8601(next)
    DateTime.diff(next, last, :millisecond)
  end

  # Its next try moved to a moment ago, as if the wait had passed.
  defp due!(session_id) do
    %Session{activation_error: error} = Sessions.get(session_id)
    past = DateTime.utc_now() |> DateTime.add(-1, :second)

    moved =
      Map.merge(error, %{
        "next_at" => DateTime.to_iso8601(past),
        "last_at" => error["last_at"] |> shifted(error["next_at"], past)
      })

    Repo.update_all(from(s in Session, where: s.id == ^session_id),
      set: [activation_error: moved]
    )
  end

  # The last try moved back by as much as the next, so the wait between them is kept.
  defp shifted(last, next, past) do
    {:ok, last, _} = DateTime.from_iso8601(last)
    {:ok, next, _} = DateTime.from_iso8601(next)

    past
    |> DateTime.add(-DateTime.diff(next, last, :millisecond), :millisecond)
    |> DateTime.to_iso8601()
  end

  defp flush_pushes do
    receive do
      {:pushed, _method, _params} -> flush_pushes()
    after
      0 -> :ok
    end
  end

  defp placement(profile) do
    :sys.get_state(:global.whereis_name({Troupe.Plane.Placement, profile}))
  end
end
