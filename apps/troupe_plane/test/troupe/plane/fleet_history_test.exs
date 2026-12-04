defmodule Troupe.Plane.FleetHistoryTest do
  @moduledoc """
  The plane's record of how a profile's pods were used, a row a minute (`Fleet.History`).

  What a minute holds when the scaler samples it, that a second sample in the same minute
  keeps the most seen, that a create, a wait and a refusal at the ceiling are counted into
  the minute they happened in, that the hourly pass deletes what is past the period the
  setting keeps, and that `admin.fleet.history` answers an administrator only the profiles
  they may read. No person, session or team is in a row, and a test says so by the columns.
  """

  use Troupe.Plane.DataCase, async: false

  alias Troupe.Plane.{Admin, FakePod, Fleet, Harness, Sessions, Settings}
  alias Troupe.Plane.Admin.API
  alias Troupe.Plane.Control.{Connections, Listener}
  alias Troupe.Plane.Fleet.{History, Scaler}
  alias Troupe.Plane.Fleet.History.{Minute, PodMinute}

  @moduletag timeout: 60_000

  @now ~U[2026-11-20 10:15:42.123456Z]
  @minute ~U[2026-11-20 10:15:00Z]

  setup do
    start_supervised!({Registry, keys: :duplicate, name: Troupe.Plane.Control.Registry})
    start_supervised!(Connections)
    start_supervised!(Troupe.Plane.Singleton)
    start_supervised!({Listener, port: 0, verify: &FakePod.verify/1})

    team = team_with_grant("engineering", "dev", name: "engineering", budget_micros: 0)
    ada = person("ada@example.test", ["engineering"])

    %{team: team, ada: ada, caller: %{user: ada, platform_admin?: false}}
  end

  describe "a minute the scaler samples" do
    setup context do
      {:ok, _} =
        Fleet.put_profile(%{name: "dev", size_class: "standard", max_sessions: 10, replicas: 2})

      zero =
        pod("troupe-w-dev-0", 0,
          active_sessions: 2,
          memory_bytes: 900_000_000,
          cpu_millicores: 350
        )

      one =
        pod("troupe-w-dev-1", 1,
          active_sessions: 1,
          memory_bytes: 600_000_000,
          cpu_millicores: 120
        )

      # Three running: two on the first pod, one of them with a turn running, and one on the
      # second, acting. A fourth is being started on the second pod.
      session(context, "s-1", "active", zero, "thinking")
      session(context, "s-2", "active", zero, "idle")
      session(context, "s-3", "active", one, "acting")
      session(context, "s-4", "pending", one, "idle")

      %{zero: zero, one: one}
    end

    test "gives the row: two pods, three sessions, one waiting, two turns" do
      profile = Fleet.get_profile("dev")
      :ok = History.sample(profile, Scaler.plan(profile, @now), 2, nil, @now)

      assert [row] = Repo.all(Minute)

      assert %{
               profile: "dev",
               minute: @minute,
               pods: 2,
               wanted: 2,
               capacity: 8,
               active: 3,
               pending: 1,
               turns: 2,
               ceiling: 10,
               per_pod: 4,
               warm: 0,
               scale_ups: 0,
               scale_downs: 0
             } = row

      pods = Repo.all(from(p in PodMinute, order_by: p.pod))

      assert [
               %{
                 pod: "troupe-w-dev-0",
                 minute: @minute,
                 sessions: 2,
                 turns: 1,
                 memory_bytes: 900_000_000,
                 cpu_millicores: 350
               },
               %{
                 pod: "troupe-w-dev-1",
                 minute: @minute,
                 sessions: 1,
                 turns: 1,
                 memory_bytes: 600_000_000,
                 cpu_millicores: 120
               }
             ] = pods

      # A profile's name, a pod's name and numbers: nothing names a person, a session or a team.
      columns = Minute.__schema__(:fields) ++ PodMinute.__schema__(:fields)

      refute Enum.any?(
               columns,
               &(&1 in [:owner_subject, :session_id, :team_id, :subject, :user_id])
             )
    end

    test "keeps the most seen in the minute, and counts each scale", context do
      profile = Fleet.get_profile("dev")
      :ok = History.sample(profile, Scaler.plan(profile, @now), 2, :up, @now)

      # Later in the same minute: a session gone to sleep, a pod using less.
      {:ok, _} = Sessions.dormant("s-2")
      {:ok, _} = Fleet.heartbeat(context.zero, %{active_sessions: 1, memory_bytes: 400_000_000})
      later = DateTime.add(@now, 15, :second)
      :ok = History.sample(profile, Scaler.plan(profile, later), 3, :up, later)

      assert [%{active: 3, wanted: 3, scale_ups: 2}] = Repo.all(Minute)

      assert %{sessions: 2, memory_bytes: 900_000_000} =
               Repo.one(from(p in PodMinute, where: p.pod == "troupe-w-dev-0"))

      # The next minute starts again from what is there.
      next = DateTime.add(@now, 60, :second)
      :ok = History.sample(profile, Scaler.plan(profile, next), 3, nil, next)
      assert %{active: 2, scale_ups: 0} = Repo.get_by(Minute, minute: History.minute(next))
    end

    test "is written by the scaler's tick, with the scale it made" do
      {:ok, _} = Fleet.put_profile(%{name: "dev", replicas: 0})
      [%{changed: changed}] = Scaler.tick(@now)

      assert %{active: 3, pending: 1, ceiling: 10, wanted: 1, scale_ups: ups} =
               Repo.get_by(Minute, profile: "dev", minute: @minute)

      assert ups == if(changed, do: 1, else: 0)
    end
  end

  describe "what happened in a minute" do
    test "a session placed at once is a start, one that waited a wait, one past the ceiling a refusal",
         context do
      {:ok, _} = Fleet.put_profile(%{name: "dev", size_class: "standard", max_sessions: 2})
      _pod = FakePod.enrol(Listener.port(), "dev-token", "troupe-w-dev-0", capacity: 1)

      assert {:ok, %{"token" => _}} = create(context)
      assert_receive {:pushed, "session.activate", _}, 5_000

      assert {:ok, %{"state" => "pending"}} = create(context)
      assert {:error, %{message: "capacity"}} = create(context)

      _second = FakePod.enrol(Listener.port(), "dev-token", "troupe-w-dev-1", capacity: 1)
      Scaler.tick()
      assert_receive {:pushed, "session.activate", _}, 5_000

      now = DateTime.utc_now()

      summary =
        History.read("dev", DateTime.add(now, -3_600, :second), DateTime.add(now, 60, :second)).summary

      assert %{starts: 1, waits: 1, refused: 1} = summary

      assert is_integer(summary.wait_ms_typical) and
               summary.wait_ms_max >= summary.wait_ms_typical
    end

    test "counts into a minute nobody sampled, and the sample then fills it in" do
      {:ok, _} = Fleet.put_profile(%{name: "dev", max_sessions: 1})
      :ok = History.refused("dev", @now)
      :ok = History.started("dev", DateTime.add(@now, -4, :second), false, @now)
      :ok = History.started("dev", DateTime.add(@now, -30, :second), true, @now)
      :ok = History.started("dev", DateTime.add(@now, -10, :second), true, @now)

      assert %{
               refused: 1,
               starts: 1,
               start_ms: 4_000,
               waits: 2,
               wait_ms: 40_000,
               wait_ms_max: 30_000,
               active: 0
             } =
               Repo.get_by(Minute, profile: "dev", minute: @minute)

      profile = Fleet.get_profile("dev")
      :ok = History.sample(profile, Scaler.plan(profile, @now), 0, nil, @now)

      assert %{refused: 1, waits: 2, ceiling: 1} =
               Repo.get_by(Minute, profile: "dev", minute: @minute)
    end
  end

  describe "the period" do
    test "the pass deletes what is older than the days kept, and the setting changes them" do
      for days <- [40, 20, 0] do
        at = DateTime.add(@minute, -days * 86_400, :second)
        Repo.insert_all(Minute, [%{profile: "dev", minute: at}])
        Repo.insert_all(PodMinute, [%{profile: "dev", pod: "troupe-w-dev-0", minute: at}])
      end

      assert History.kept_days() == 30
      assert History.sweep(@now) == 2
      assert Repo.aggregate(Minute, :count) == 2

      {:ok, _} = Settings.put("fleet_history_days", "7", "root@example.test")
      assert History.kept_days() == 7
      assert History.sweep(@now) == 2
      assert [%{minute: @minute}] = Repo.all(Minute)
    end

    test "is a number of days from 1 to 366, never off" do
      assert {:error, {:invalid, reason}} =
               Settings.put("fleet_history_days", "off", "root@example.test")

      assert reason =~ "from 1 to 366"

      assert {:error, {:invalid, _}} =
               Settings.put("fleet_history_days", "0", "root@example.test")

      assert {:error, {:invalid, _}} =
               Settings.put("fleet_history_days", "400", "root@example.test")
    end
  end

  describe "admin.fleet.history" do
    setup do
      Application.put_env(:troupe_plane, :platform_admin_group, "platform")
      on_exit(fn -> Application.delete_env(:troupe_plane, :platform_admin_group) end)

      {:ok, _} = Fleet.put_profile(%{name: "dev", size_class: "standard"})
      {:ok, _} = Fleet.put_profile(%{name: "secret-lab", size_class: "heavy"})

      for {minute, active} <- [{0, 1}, {1, 3}, {2, 2}] do
        Repo.insert_all(Minute, [
          %{
            profile: "dev",
            minute: DateTime.add(@minute, minute * 60, :second),
            pods: 1,
            capacity: 4,
            active: active
          }
        ])
      end

      Repo.insert_all(Minute, [
        %{profile: "secret-lab", minute: @minute, pods: 1, capacity: 2, active: 2}
      ])

      :ok
    end

    test "answers a platform admin any profile, with what the period comes to" do
      root = %{subject: "root@example.test", role: :platform_admin, teams: []}

      assert {:ok, answer} =
               API.call(
                 "admin.fleet.history",
                 %{
                   "profile" => "dev",
                   "from" => "2026-11-20T10:00:00Z",
                   "to" => "2026-11-20T11:00:00Z"
                 },
                 root
               )

      assert answer.step_minutes == 1
      assert answer.kept_days == 30
      assert Enum.map(answer.minutes, & &1.active) == [1, 3, 2]

      assert %{minutes: 3, peak_active: 3, typical_active: 2, session_hours: 0.1, fill: 0.5} =
               answer.summary

      assert {:ok, %{profile: "secret-lab"}} =
               Admin.fleet_history(
                 root,
                 "secret-lab",
                 "2026-11-20T10:00:00Z",
                 "2026-11-20T11:00:00Z"
               )
    end

    test "answers a team admin the profiles their teams are granted, and no other" do
      bob = %{subject: "bob@example.test", role: :team_admin, teams: ["engineering"]}

      assert {:ok, %{profile: "dev"}} = Admin.fleet_history(bob, "dev", nil, nil)
      assert {:error, %{message: "not_found"}} = Admin.fleet_history(bob, "secret-lab", nil, nil)

      nobody = %{subject: "carol@example.test", role: :none, teams: []}
      assert {:error, %{message: "forbidden"}} = Admin.fleet_history(nobody, "dev", nil, nil)
    end

    test "says what is wrong with a period" do
      root = %{subject: "root@example.test", role: :platform_admin, teams: []}

      assert {:error, %{message: "invalid_params"}} =
               Admin.fleet_history(root, "dev", "2026-11-20T11:00:00Z", "2026-11-20T10:00:00Z")

      assert {:error, %{message: "invalid_params"}} =
               Admin.fleet_history(root, "dev", "yesterday", "2026-11-20T10:00:00Z")

      assert {:error, %{message: "invalid_params"}} =
               Admin.fleet_history(root, "dev", "2026-11-20T10:00:00Z", nil)
    end

    test "gathers thirty days into steps of half an hour" do
      root = %{subject: "root@example.test", role: :platform_admin, teams: []}

      assert {:ok, %{step_minutes: 30, minutes: [step]}} =
               Admin.fleet_history(root, "dev", "2026-10-21T10:30:00Z", "2026-11-20T10:30:00Z")

      assert %{at: ~U[2026-11-20 10:00:00Z], minutes: 3, active: 3} = step
    end
  end

  # -- helpers ----------------------------------------------------------------

  defp pod(name, ordinal, figures) do
    {:ok, worker} =
      Fleet.enrol(%{
        profile: "dev",
        ordinal: ordinal,
        pod_name: name,
        namespace: "troupe-w-dev",
        capacity: 4
      })

    {:ok, worker} = Fleet.heartbeat(worker, Map.new(figures))
    worker
  end

  defp session(context, id, state, worker, status) do
    {:ok, _} =
      Sessions.create(%{
        id: id,
        owner_id: context.ada.id,
        owner_subject: context.ada.subject,
        team_id: context.team.id,
        profile: "dev",
        state: state,
        epoch: 1
      })

    Repo.update_all(from(s in Troupe.Plane.Sessions.Session, where: s.id == ^id),
      set: [worker_id: worker.id, status: status]
    )
  end

  defp create(context) do
    Harness.call(
      "session.create",
      %{"profile" => "dev", "team" => "engineering", "prompt" => "hello"},
      context.caller
    )
  end
end
