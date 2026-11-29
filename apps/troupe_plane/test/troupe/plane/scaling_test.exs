defmodule Troupe.Plane.ScalingTest do
  @moduledoc """
  Capacity, without a capacity question.

  `Placement` has always been a per-profile capacity controller with exactly the data an
  autoscaler would want, and its own documentation said what should happen when it
  refused: *it means the profile needs more replicas, and the caller should say so*. The
  system knew it needed another worker and its answer was to tell a person to go and type
  a number — and the refusal landed on whoever created the thirty-third session, for a
  number their administrator had guessed three weeks earlier.

  The claims are what the arithmetic is, that a full-but-growing profile makes somebody
  wait rather than refusing them, that a refusal survives only where a person set a
  ceiling and quotes them, and that a profile with nothing running ends up with no
  workers — which at this scale is worth more than scaling up.
  """

  use Troupe.Plane.DataCase, async: false

  alias Troupe.Plane.{Admin, Drain, FakeCluster, FakePod, Fleet, Harness, Identity, Placement, Provision, Sessions}
  alias Troupe.Plane.Control.{Connections, Listener}
  alias Troupe.Plane.Fleet.{Scaler, SizeClass, Sweeper, Worker}

  @moduletag timeout: 60_000

  @now ~U[2026-09-16 12:00:00.000000Z]

  setup do
    start_supervised!({Registry, keys: :duplicate, name: Troupe.Plane.Control.Registry})
    start_supervised!(Connections)
    start_supervised!(Troupe.Plane.Singleton)
    start_supervised!({Listener, port: 0, verify: &FakePod.verify/1})

    team = team_with_grant("engineering", "dev", name: "engineering", budget_micros: 0)
    ada = person("ada@example.test", ["engineering"])

    {:ok, profile} =
      Fleet.put_profile(%{name: "dev", config_bundle_channel: "stable", replicas: 0})

    %{team: team, ada: ada, profile: profile, caller: %{user: ada, platform_admin?: false}}
  end

  describe "the size class" do
    test "decides the seven numbers that left the admin surface" do
      {:ok, standard} = Fleet.put_profile(%{name: "dev", size_class: "standard"})
      assert standard.sessions_per_pod == 4

      {:ok, heavy} = Fleet.put_profile(%{name: "dev", size_class: "heavy"})
      assert heavy.sessions_per_pod == 2

      # Resources and storage follow it into the custom resource, where they belong. An
      # administrator answers one question and the plane writes seven fields.
      spec = SizeClass.spec("heavy")
      assert spec["sessionsPerPod"] == 2
      assert get_in(spec, ["resources", "limits", "cpu"]) == "4"
      assert spec["storage"]["size"] == "100Gi"

      # And both classes sit under the policy this release ships, so a deployment that
      # has never written a TroupePolicy gets both.
      assert get_in(SizeClass.spec("heavy"), ["resources", "limits", "memory"]) == "8Gi"
    end

    test "is refused when it is not one of the two", _context do
      assert {:error, changeset} = Fleet.put_profile(%{name: "dev", size_class: "isolated"})
      assert changeset.errors[:size_class]
    end
  end

  describe "the arithmetic" do
    test "asks for the workers the sessions need, and no more", context do
      {:ok, _} = Fleet.put_profile(%{name: "dev", size_class: "standard"})

      assert %{want: 0, active: 0, pending: 0} = plan(context)

      # Four fit on one worker; the fifth needs a second.
      seed(context, active: 4)
      assert %{want: 1} = plan(context)

      seed(context, active: 5)
      assert %{want: 2} = plan(context)

      # Sessions that are waiting count too. A count of the active alone would settle at
      # exactly the capacity that is already full.
      seed(context, active: 4, pending: 4)
      assert %{want: 2, pending: 4} = plan(context)
    end

    test "keeps a warm worker where somebody asked for one", context do
      {:ok, _} = Fleet.put_profile(%{name: "dev", size_class: "standard", warm_workers: 1})

      assert %{want: 1} = plan(context)

      seed(context, active: 5)
      assert %{want: 3} = plan(context)
    end

    test "stops at the ceiling, and says which one", context do
      {:ok, _} = Fleet.put_profile(%{name: "dev", size_class: "standard", max_sessions: 10})

      seed(context, active: 40)

      # Ten sessions at a time is three workers of four. The ceiling is in *sessions*,
      # because that is the number an administrator chose and the number a refusal quotes.
      assert %{want: 3, capped_by: :max_sessions, max_sessions: 10} = plan(context)
    end
  end

  describe "a profile with nothing running" do
    test "goes to zero, but not before the grace period" do
      {:ok, _} = Fleet.put_profile(%{name: "dev", size_class: "standard", replicas: 2})

      # First tick: found empty, clock started, worker kept. A profile whose last session
      # went dormant a minute ago is very often one somebody is about to wake.
      now = ~U[2026-09-16 12:00:00.000000Z]
      assert [%{want: want}] = Scaler.tick(now)
      assert want > 0
      assert Fleet.get_profile("dev").idle_since == now

      # Three minutes later, nothing has happened here.
      assert [%{want: 0, changed: _}] = Scaler.tick(DateTime.add(now, 180, :second))
      assert Fleet.get_profile("dev").replicas == 0
    end

    test "and the clock is cleared the moment something runs", context do
      {:ok, _} = Fleet.put_profile(%{name: "dev", size_class: "standard", replicas: 1})

      now = ~U[2026-09-16 12:00:00.000000Z]
      Scaler.tick(now)
      assert Fleet.get_profile("dev").idle_since == now

      seed(context, active: 1)
      Scaler.tick(DateTime.add(now, 30, :second))
      assert is_nil(Fleet.get_profile("dev").idle_since)

      # And it does not go to zero while that session is running, however long it waits.
      assert [%{want: 1}] = Scaler.tick(DateTime.add(now, 600, :second))
    end

    test "keeps its worker where somebody asked for one warm" do
      {:ok, _} = Fleet.put_profile(%{name: "dev", warm_workers: 1, replicas: 1})

      now = ~U[2026-09-16 12:00:00.000000Z]
      Scaler.tick(now)
      assert [%{want: 1}] = Scaler.tick(DateTime.add(now, 600, :second))
    end
  end

  describe "a profile that wants fewer workers" do
    # Two pods, as a StatefulSet has them, a session on the one it removes first and one on
    # the pod that stays: two sessions, one worker's worth.
    setup context do
      {:ok, _} = Fleet.put_profile(%{name: "dev", size_class: "standard", replicas: 2})
      zero = FakePod.enrol(Listener.port(), "dev-token", "troupe-w-dev-0", capacity: 4)
      one = FakePod.enrol(Listener.port(), "dev-token", "troupe-w-dev-1", capacity: 4)

      on_pod(context, zero.worker_id)
      %{zero: zero, one: one, session: on_pod(context, one.worker_id)}
    end

    test "drains the pod it will remove before it removes it", context do
      # One worker's worth, for longer than the grace period.
      Scaler.tick(@now)
      assert [%{want: 1, scale_down: %{retiring: ["troupe-w-dev-1"]}}] = Scaler.tick(later(180))

      # The pod is told to drain, and nothing is placed on it any more. Until its session
      # is dormant in object storage the count stays where it was: lowered now, the
      # StatefulSet would take the pod with the session and its unarchived files on it.
      assert_receive {:pushed, "drain", _}, 5_000
      assert Fleet.get_worker(context.one.worker_id).retiring
      assert Enum.map(Fleet.placeable("dev"), & &1.pod_name) == ["troupe-w-dev-0"]
      assert Fleet.get_profile("dev").replicas == 2
      assert Sessions.get(context.session.id).state == "active"

      # The pod puts the session to sleep and says so, which is the end of its drain.
      {:ok, _} = Sessions.dormant(context.session.id)

      assert [%{scale_down: %{removed: ["troupe-w-dev-1"]}}] = Scaler.tick(later(195))
      assert Fleet.get_profile("dev").replicas == 1

      # Gone, so no longer retiring: a pod that comes back at that ordinal is a new one.
      # The pod below the count was never touched.
      refute Fleet.get_worker(context.one.worker_id).retiring
      refute Fleet.get_worker(context.zero.worker_id).draining

      drains_finished()
    end

    test "keeps a pod whose session is still running, and tells it once", context do
      Scaler.tick(@now)
      Scaler.tick(later(180))
      assert_receive {:pushed, "drain", _}, 5_000

      # The pod is letting a turn finish, up to its drain timeout. However many ticks pass,
      # the count waits for it, and the pod is not asked again.
      for seconds <- [195, 210, 480] do
        assert [%{scale_down: %{retiring: [], removed: []}}] = Scaler.tick(later(seconds))
        assert Fleet.get_profile("dev").replicas == 2
      end

      refute_receive {:pushed, "drain", _}, 200

      {:ok, _} = Sessions.dormant(context.session.id)
      Scaler.tick(later(495))
      assert Fleet.get_profile("dev").replicas == 1

      drains_finished()
    end

    test "finishes a scale-down it started when the sessions come back", context do
      Scaler.tick(@now)
      Scaler.tick(later(180))
      assert_receive {:pushed, "drain", _}, 5_000

      # Three more on the pod that stays, while the drained pod's session is still going
      # to sleep: five sessions want two workers again, and the count stays.
      for _ <- 1..3, do: on_pod(context, context.zero.worker_id)
      assert [%{want: 2, scale_down: %{removed: []}}] = Scaler.tick(later(195))
      assert Fleet.get_profile("dev").replicas == 2

      # Asleep, and somebody opens another; the pod that stays is full, so it waits.
      {:ok, _} = Sessions.dormant(context.session.id)
      waiting(context)

      # The drained pod takes no session until it restarts, so kept it would be counted as
      # room it cannot give, and that session would wait for it. It goes, and the next tick
      # asks for the pod again, which the StatefulSet starts fresh.
      assert [%{want: 2, scale_down: %{removed: ["troupe-w-dev-1"]}}] = Scaler.tick(later(210))
      assert Fleet.get_profile("dev").replicas == 1

      assert [%{want: 2}] = Scaler.tick(later(225))
      assert Fleet.get_profile("dev").replicas == 2

      drains_finished()
    end

    test "leaves a pod an administrator drained, while the profile wants it", context do
      {:ok, _} = Fleet.put_profile(%{name: "dev", warm_workers: 1})
      {:ok, _} = Sessions.dormant(context.session.id)
      {:ok, _} = Fleet.drain(Fleet.get_worker(context.one.worker_id))

      # Drained and empty, but not by the scaler: it waits for the person who drained it,
      # as it always has, and is not taken for a scale-down's.
      for seconds <- [0, 180, 600] do
        assert [%{want: 2, scale_down: %{retiring: [], removed: []}}] =
                 Scaler.tick(later(seconds))
      end

      assert Fleet.get_profile("dev").replicas == 2
      refute Fleet.get_worker(context.one.worker_id).retiring
      refute_receive {:pushed, "drain", _}, 200
    end
  end

  describe "a count the cluster did not take" do
    # Direct mode, against an API server in memory that the plane writes the whole resource
    # to. The row is written before the cluster, so a write the cluster refused leaves a
    # row that already says the new count, and only the cluster can say it is not there.
    setup do
      FakeCluster.start()

      {:ok, profile} =
        Fleet.put_profile(%{
          name: "dev",
          size_class: "standard",
          image: "ghcr.io/troupe/worker:1.2.3",
          replicas: 1
        })

      {:ok, %{state: :applied}} =
        Provision.apply(profile, %{subject: "system:test", role: :platform_admin})

      :ok
    end

    test "is sent again on the next tick", context do
      # Two workers' worth of sessions, and an API server that is restarting.
      seed(context, active: 5)
      FakeCluster.refuse_next_write()

      assert [%{want: 2, changed: false}] = Scaler.tick(@now)
      assert Fleet.get_profile("dev").replicas == 2
      assert cluster_replicas() == 1

      # Nothing about the sessions changed; the cluster is still at one, which the next
      # tick reads and sends again.
      assert [%{want: 2, changed: true}] = Scaler.tick(later(15))
      assert cluster_replicas() == 2

      # Once the cluster has it, a tick reads it back and writes nothing.
      writes = FakeCluster.writes()
      assert [%{want: 2, changed: false}] = Scaler.tick(later(30))
      assert FakeCluster.writes() == writes
    end
  end

  # Issue #1141: a profile nobody used stayed at a pod, because a session `active` on no pod
  # was counted every tick and reached by no rescue, each of which starts from a pod.
  describe "a session counted as running on no pod" do
    test "is dormant after a sweep, and the profile then asks only for its warm worker",
         context do
      {:ok, _} = Fleet.put_profile(%{name: "dev", size_class: "standard", warm_workers: 1})
      adrift = adrift(context, "s-adrift", Sweeper.adrift_after_ms() + 1_000)

      assert %{active: 1, asks_for: 2, want: 2} = plan(context)

      :ok = Sweeper.run()

      assert %{state: "dormant", worker_id: nil} = Sessions.get(adrift.id)
      assert %{active: 0, asks_for: 1, want: 1} = plan(context)
    end

    test "is left alone in the moment between its row and its placement", context do
      fresh = adrift(context, "s-fresh", 0)

      :ok = Sweeper.run()

      assert Sessions.get(fresh.id).state == "active"
    end

    test "is said on the profile, in the sweep's words, until the sweep has marked it",
         context do
      adrift(context, "s-adrift", Sweeper.adrift_after_ms() + 1_000)
      admin = %{subject: "root", role: :platform_admin, teams: []}

      assert {:ok, [summary]} = Admin.profiles_list(admin)
      assert summary.sessions_without_pod == 1

      assert summary.sessions_without_pod_note ==
               "1 session counted as running has been on no pod for more than 1 min; the sweep " <>
                 "marks it dormant, and the profile's demand counts it until then"

      :ok = Sweeper.run()

      assert {:ok, [after_sweep]} = Admin.profiles_list(admin)
      assert after_sweep.sessions_without_pod == 0
      assert after_sweep.sessions_without_pod_note == nil
    end

    test "is listed to an administrator with no pod, beside one that has its pod", context do
      {:ok, _} = Fleet.put_profile(%{name: "dev", size_class: "standard"})
      _pod = FakePod.enrol(Listener.port(), "dev-token", "troupe-w-dev-0", capacity: 4)
      assert {:ok, %{"session_id" => placed}} = create(context)
      assert_receive {:pushed, "session.activate", _}, 5_000
      adrift(context, "s-adrift", 0)
      admin = %{subject: "root", role: :platform_admin, teams: []}

      assert {:ok, rows} = Admin.sessions_list(admin, state: "active")
      pods = Map.new(rows, &{&1.id, &1.pod})

      assert pods == %{placed => "troupe-w-dev-0", "s-adrift" => nil}
    end

    test "a wake with no pod to put it on waits for one, and the scaler asks for it",
         context do
      asleep(context, "s-asleep")

      assert {:ok, %{"state" => "pending", "mode" => "waiting"}} = wake(context, "s-asleep")

      # Waiting, not `active` on no pod: the scaler counts it as it counts a create that
      # waits, so a profile at no pods gets one; and the sweep, which puts to sleep only a
      # row left `active` on no pod, leaves it waiting however long it has been.
      assert %{state: "pending", worker_id: nil} = Sessions.get("s-asleep")
      assert %{active: 0, pending: 1, want: 1} = plan(context)

      written_ago("s-asleep", Sweeper.adrift_after_ms() + 1_000)

      :ok = Sweeper.run()

      assert %{state: "pending"} = Sessions.get("s-asleep")
      assert %{pending: 1, want: 1} = plan(context)
    end
  end

  describe "a rescue" do
    test "marks the row before it gives the slot back, so stopping between leaves no row on no pod",
         context do
      {:ok, _} = Fleet.put_profile(%{name: "dev", size_class: "standard"})
      _pod = FakePod.enrol(Listener.port(), "dev-token", "troupe-w-dev-0", capacity: 4)
      assert {:ok, %{"session_id" => id}} = create(context)
      assert_receive {:pushed, "session.activate", _}, 5_000
      worker = Fleet.get_worker(Sessions.get(id).worker_id)

      # The placement actor is held, so a rescue that reaches it waits there; the rescue
      # is then stopped where it waits, which is between its two writes.
      _ = Placement.inspect_state("dev")
      actor = :global.whereis_name({Placement, "dev"})
      :ok = :sys.suspend(actor)

      rescuer = spawn(fn -> Drain.strand(worker, id) end)

      try do
        assert eventually(fn -> Sessions.get(id).state == "dormant" end, 2_000),
               "the rescue gave the slot back before it marked the row"

        Process.exit(rescuer, :kill)
      after
        :sys.resume(actor)
      end

      assert %{state: "dormant", worker_id: nil} = Sessions.get(id)
    end

    test "read before a session moved leaves it where it went", context do
      {:ok, _} = Fleet.put_profile(%{name: "dev", size_class: "standard"})
      _pod = FakePod.enrol(Listener.port(), "dev-token", "troupe-w-dev-0", capacity: 4)
      _other = FakePod.enrol(Listener.port(), "dev-token", "troupe-w-dev-1", capacity: 4)
      assert {:ok, %{"session_id" => id}} = create(context)
      assert_receive {:pushed, "session.activate", _}, 5_000

      on = Fleet.get_worker(Sessions.get(id).worker_id)
      [elsewhere] = Enum.reject(Fleet.list_workers("dev"), &(&1.id == on.id))

      # A rescue of `elsewhere` that read the session as on it, before it moved to `on`.
      assert {:error, :moved} = Drain.strand(elsewhere, id)
      assert %{state: "active", worker_id: worker_id} = Sessions.get(id)
      assert worker_id == on.id
    end
  end

  describe "a pod that stops answering" do
    test "leaves its sessions dormant rather than active on a worker that is gone", context do
      {:ok, _} = Fleet.put_profile(%{name: "dev", size_class: "standard"})
      _pod = FakePod.enrol(Listener.port(), "dev-token", "troupe-w-dev-0", capacity: 4)

      assert {:ok, created} = create(context)
      assert_receive {:pushed, "session.activate", _}, 5_000
      session_id = created["session_id"]

      # Silence, which is the failure this exists for: not a pod that said goodbye but one
      # that cannot say anything. A scale-down removes a pod that never comes back, so the
      # re-enrolment reconciliation that used to be the only thing marking these dormant
      # never runs at all.
      gone_quiet()

      assert [worker] = Fleet.lost()
      assert worker.pod_name == "troupe-w-dev-0"

      assert [^session_id] = Drain.strand(worker)

      # Left `active` on a dead pod, opening this session takes the already-running
      # branch, tells nobody to restore, and answers `not_found` to every retry for ever.
      # Dormant is the answer: the log is sealed and the next open replays it elsewhere.
      assert Sessions.get(session_id).state == "dormant"
      assert is_nil(Sessions.get(session_id).worker_id)

      # And the slot came back. Released *before* the session was marked dormant, because
      # `dormant/1` clears the `worker_id` that `release/2` needs to find.
      assert %{used: 0} = Placement.inspect_state("dev")

      # Idempotent: a session that is already dormant is not on a worker, so the next
      # sweep has nothing to find and this does not run every five seconds for ever.
      assert Fleet.lost() == []
    end
  end

  # Issue #1149: a wake refused for room left the row `active` on no pod, and the next open
  # was handed a reader pod's endpoint in mode `activate` for a session nothing ran.
  describe "a wake on a full profile" do
    test "waits for a place, as a create does, with what its restore needs on its row",
         context do
      full_pod(context)
      asleep(context, "s-asleep")

      assert {:ok, answer} = wake(context, "s-asleep")
      assert answer["state"] == "pending"
      assert answer["mode"] == "waiting"
      assert answer["epoch"] == 2
      assert answer["profile"] == "dev"
      assert answer["retry_after_ms"] > 0
      refute Map.has_key?(answer, "token")
      refute Map.has_key?(answer, "endpoint")

      # The epoch the wake took stays on the row, with its team and its profile, and no
      # prompt: a wake brings none.
      assert %{state: "pending", epoch: 2, worker_id: nil, pending_prompt: nil} =
               Sessions.get("s-asleep")

      assert %{active: 1, pending: 1} = plan(context)
    end

    test "is answered waiting again, with no second row and no second epoch", context do
      full_pod(context)
      asleep(context, "s-asleep")

      assert {:ok, %{"state" => "pending"}} = wake(context, "s-asleep")
      assert {:ok, %{"state" => "pending", "epoch" => 2} = again} = wake(context, "s-asleep")
      refute Map.has_key?(again, "endpoint")

      assert {:ok, %{"state" => "pending"}} =
               Harness.call("token.mint", %{"session_id" => "s-asleep"}, context.caller)

      assert %{state: "pending", epoch: 2} = Sessions.get("s-asleep")
      assert %{active: 1, pending: 1} = plan(context)
    end

    test "is restored, not created, when the scaler finds it room", context do
      full_pod(context)
      asleep(context, "s-asleep")
      assert {:ok, %{"state" => "pending"}} = wake(context, "s-asleep")

      _second_pod = FakePod.enrol(Listener.port(), "dev-token", "troupe-w-dev-1", capacity: 1)
      Scaler.tick()

      # A restore: the epoch the wake took and the ledger's cursor, and neither the
      # workspace source nor a prompt, which only a session's first start carries.
      assert_receive {:pushed, "session.activate", pushed}, 5_000
      assert pushed["session_id"] == "s-asleep"
      assert pushed["epoch"] == 2
      assert Map.has_key?(pushed, "usage_seq")
      refute Map.has_key?(pushed, "source")
      refute Map.has_key?(pushed, "prompt")

      assert %{state: "active", epoch: 2, worker_id: worker_id} = Sessions.get("s-asleep")
      assert Fleet.get_worker(worker_id).pod_name == "troupe-w-dev-1"

      assert {:ok, %{"token" => token, "state" => "active"}} =
               Harness.call("token.mint", %{"session_id" => "s-asleep"}, context.caller)

      assert is_binary(token)
    end

    test "waits behind a create that began to wait before it, however old it is", context do
      asleep(context, "s-asleep")
      full_pod(context)
      {:ok, %{"session_id" => created, "state" => "pending"}} = create(context, prompt: "first")
      assert {:ok, %{"state" => "pending"}} = wake(context, "s-asleep")

      assert [^created, "s-asleep"] = Enum.map(Sessions.pending_for("dev"), & &1.id)
    end

    test "is left waiting when the pod it is restored on does not take it", context do
      full_pod(context)
      asleep(context, "s-asleep")
      assert {:ok, %{"state" => "pending"}} = wake(context, "s-asleep")

      refused = %{"code" => -32_603, "message" => "internal_error"}

      _second_pod =
        FakePod.enrol(Listener.port(), "dev-token", "troupe-w-dev-1",
          capacity: 1,
          refuse: %{"session.activate" => refused}
        )

      Scaler.tick()
      assert_receive {:pushed, "session.activate", %{"session_id" => "s-asleep"}}, 5_000

      # Its owner was told it is coming, so it waits for the next pass rather than being
      # put to sleep, and the slot it was given is back.
      assert eventually(fn -> Sessions.get("s-asleep").state == "pending" end, 5_000)
      assert %{state: "pending", worker_id: nil, epoch: 2} = Sessions.get("s-asleep")
      assert %{used: 1} = Placement.inspect_state("dev")
      assert %{active: 1, pending: 1} = plan(context)
    end

    test "is told its team has nothing left before it waits, and stays asleep", context do
      full_pod(context)
      {:ok, _} = Identity.update_team(context.team, %{budget_micros: 1})
      asleep(context, "s-asleep")

      assert {:error, error} = wake(context, "s-asleep")
      assert error.message == "budget_exhausted"
      assert %{state: "dormant", worker_id: nil} = Sessions.get("s-asleep")
      assert %{active: 1, pending: 0} = plan(context)
    end

    test "goes back to sleep at the ceiling and says whose number it is", context do
      full_pod(context)
      {:ok, _} = Fleet.put_profile(%{name: "dev", max_sessions: 1})
      asleep(context, "s-asleep")

      assert {:error, error} = wake(context, "s-asleep")
      assert error.message == "capacity"
      assert error.data.max_sessions == 1

      # Nobody will bring room for it, so it does not wait for any.
      assert %{state: "dormant", worker_id: nil} = Sessions.get("s-asleep")
      assert %{active: 1, pending: 0} = plan(context)
    end
  end

  describe "a session on a full profile" do
    test "waits, and is given no endpoint to pretend with", context do
      {:ok, _} = Fleet.put_profile(%{name: "dev", size_class: "standard"})
      _pod = FakePod.enrol(Listener.port(), "dev-token", "troupe-w-dev-0", capacity: 1)

      assert {:ok, first} = create(context)
      assert_receive {:pushed, "session.activate", _}, 5_000
      assert is_binary(first["token"])

      # The pod is full and the profile has no ceiling, so the plane is already asking
      # for another worker rather than refusing the person in front of it.
      assert {:ok, second} = create(context)
      assert second["state"] == "pending"
      assert is_binary(second["session_id"])
      refute Map.has_key?(second, "token")
      refute Map.has_key?(second, "endpoint")
      assert second["retry_after_ms"] > 0

      # The wait is visible: the session exists and says what it is doing.
      assert {:ok, listed} =
               Harness.call(
                 "session.get",
                 %{"session_id" => second["session_id"]},
                 context.caller
               )

      assert listed["state"] == "pending"

      # And asking again gets the same answer rather than an error to special-case.
      assert {:ok, again} =
               Harness.call("token.mint", %{"session_id" => second["session_id"]}, context.caller)

      assert again["state"] == "pending"

      # The scaler sees the demand: one running, one waiting, two workers' worth.
      assert %{active: 1, pending: 1} = plan(context)
    end

    test "is placed when the room arrives, and is then indistinguishable", context do
      {:ok, _} = Fleet.put_profile(%{name: "dev", size_class: "standard"})
      _pod = FakePod.enrol(Listener.port(), "dev-token", "troupe-w-dev-0", capacity: 1)

      {:ok, _first} = create(context)
      assert_receive {:pushed, "session.activate", _}, 5_000

      {:ok, waiting} = create(context, prompt: "the thing I asked for")
      assert waiting["state"] == "pending"

      # A second worker arrives, as the scaler asked for.
      _second_pod = FakePod.enrol(Listener.port(), "dev-token", "troupe-w-dev-1", capacity: 1)
      Scaler.tick()

      assert_receive {:pushed, "session.activate", pushed}, 5_000

      # The same push a session that never waited would have got, prompt included: a wait
      # that dropped the prompt would produce a session that started and then sat there.
      assert pushed["session_id"] == waiting["session_id"]
      assert pushed["prompt"] == "the thing I asked for"

      placed = Sessions.get(waiting["session_id"])
      assert placed.state == "active"
      assert is_nil(placed.pending_prompt)
      assert placed.worker_id

      # And now there is a token, from the same method that answered `pending` a moment
      # ago.
      assert {:ok, endpoint} =
               Harness.call("token.mint", %{"session_id" => placed.id}, context.caller)

      assert is_binary(endpoint["token"])
    end

    test "starts as the agent it was asked for, which its row says", context do
      {:ok, _} = Fleet.put_profile(%{name: "dev", size_class: "standard"})
      _pod = FakePod.enrol(Listener.port(), "dev-token", "troupe-w-dev-0", capacity: 1)

      {:ok, _first} = create(context)
      assert_receive {:pushed, "session.activate", _}, 5_000

      {:ok, waiting} = create(context, agent: "plan")
      assert waiting["state"] == "pending"

      # A listing says what it will run as before it runs, and when it was asked for.
      {:ok, row} =
        Harness.call("session.get", %{"session_id" => waiting["session_id"]}, context.caller)

      assert row["agent"] == "plan"
      assert {:ok, _at, _offset} = DateTime.from_iso8601(row["created_at"])

      _second_pod = FakePod.enrol(Listener.port(), "dev-token", "troupe-w-dev-1", capacity: 1)
      Scaler.tick()

      # A session that waited used to start as the profile's default, whatever was asked.
      assert_receive {:pushed, "session.activate", pushed}, 5_000
      assert pushed["session_id"] == waiting["session_id"]
      assert pushed["agent"] == "plan"

      # The pod reports a switch, and the row follows it; a report without one keeps it.
      {:ok, _} = Sessions.put_status(waiting["session_id"], %{"agent" => "build"})
      {:ok, _} = Sessions.put_status(waiting["session_id"], %{"status" => "idle", "agent" => nil})
      assert Sessions.get(waiting["session_id"]).agent == "build"
    end

    test "is told by the listing whether a create would wait or be refused", context do
      {:ok, _} = Fleet.put_profile(%{name: "dev", size_class: "standard"})

      assert {:ok, %{"profiles" => [open]}} = Harness.call("profiles.list", %{}, context.caller)
      assert open["max_sessions"] == nil
      assert open["teams"] == ["engineering"]

      {:ok, _} = Fleet.put_profile(%{name: "dev", max_sessions: 3})
      assert {:ok, %{"profiles" => [capped]}} = Harness.call("profiles.list", %{}, context.caller)
      assert capped["max_sessions"] == 3
    end

    test "is refused at the ceiling even when the worker has room", context do
      # A ceiling of one on a class that fits four. The cluster suite found this: the
      # ceiling was only consulted when *placement* failed, so it did not bind until four
      # sessions were running and a limit of one meant four.
      {:ok, _} = Fleet.put_profile(%{name: "dev", size_class: "standard", max_sessions: 1})
      _pod = FakePod.enrol(Listener.port(), "dev-token", "troupe-w-dev-0", capacity: 4)

      assert {:ok, _first} = create(context)
      assert_receive {:pushed, "session.activate", _}, 5_000

      assert {:error, error} = create(context)
      assert error.message == "capacity"
      assert error.data.max_sessions == 1

      # And the worker still has three slots, which is the whole point: this refusal is
      # about a number somebody chose, not about the pods being full.
      assert %{used: 1} = Placement.inspect_state("dev")
    end

    test "is refused only at a ceiling a person set, and told the number", context do
      {:ok, _} = Fleet.put_profile(%{name: "dev", size_class: "standard", max_sessions: 1})
      _pod = FakePod.enrol(Listener.port(), "dev-token", "troupe-w-dev-0", capacity: 1)

      assert {:ok, _first} = create(context)
      assert_receive {:pushed, "session.activate", _}, 5_000

      assert {:error, error} = create(context)
      assert error.message == "capacity"

      # The refusal names the decision rather than the machine that noticed it. "Every
      # pod is full, ask your administrator to add replicas" is not something anybody can
      # act on; this is.
      assert error.data.max_sessions == 1
      assert error.data.reason =~ "allows 1 session"

      # Refused means nothing left behind: no row and no budget held.
      assert Sessions.demand_for("dev") == %{active: 1, pending: 0}
    end
  end

  # Found by the cluster suite: a session erased while the scaler was placing it was written
  # back to `active` when its pod answered, with no pod, for good. It was counted against
  # the profile's ceiling, so a ceiling of one refused the next session, and the scaler kept
  # a worker for it.
  describe "a session its pod is still starting" do
    test "waits on that pod, and a client asking as often as it likes is not handed the pod before the pod has it",
         context do
      full_pod(context)

      assert {:ok, %{"session_id" => id, "state" => "pending"}} =
               create(context, prompt: "the thing")

      _slow =
        FakePod.enrol(Listener.port(), "dev-token", "troupe-w-dev-1",
          capacity: 1,
          hold: ["session.activate"]
        )

      admission = Task.async(fn -> Harness.admit(Sessions.get(id)) end)
      assert_receive {:held, "session.activate", %{"session_id" => ^id}, answer}, 5_000

      # The plane has chosen the pod and the pod has not made the session: the row names the
      # pod and still says it waits, with its prompt.
      assert %{state: "pending", worker_id: worker_id, pending_prompt: "the thing"} =
               Sessions.get(id)

      assert Fleet.get_worker(worker_id).pod_name == "troupe-w-dev-1"

      # A client that polls and joins the moment it may, as the web app does.
      answered = :atomics.new(1, [])
      test = self()
      poller = Task.async(fn -> poll_for_pod(context.caller, id, answered, test) end)

      for _ <- 1..5 do
        assert_receive {:polled, %{"state" => "pending", "step" => "pod_starting"} = polled},
                       5_000

        assert polled["reason"] == "the pod is starting the session"
        refute Map.has_key?(polled, "endpoint")
      end

      # Opened to wake it, or read, it is the same wait.
      assert {:ok, %{"state" => "pending", "step" => "pod_starting"} = opened} = wake(context, id)
      refute Map.has_key?(opened, "endpoint")

      assert {:ok, %{"state" => "pending"}} =
               Harness.call("session.get", %{"session_id" => id}, context.caller)

      # Counted once: one running, one waiting, and its slot taken. Not offered to the
      # scaler to place again, which would start it on a second pod.
      assert %{active: 1, pending: 1} = plan(context)
      assert Sessions.pending_for("dev") == []
      assert %{used: 2} = Placement.inspect_state("dev")

      :atomics.put(answered, 1, 1)
      answer.()
      assert {:ok, _admitted} = Task.await(admission)

      assert {:handed, true, %{"state" => "active", "token" => token}} =
               Task.await(poller, 10_000)

      assert is_binary(token)
      assert %{state: "active", worker_id: ^worker_id, pending_prompt: nil} = Sessions.get(id)
      assert %{active: 2, pending: 0} = plan(context)
    end

    test "is a wake that waited, restored the same way: waiting until its pod has it", context do
      full_pod(context)
      asleep(context, "s-asleep")

      assert {:ok, %{"state" => "pending", "step" => "waiting_for_a_pod"}} =
               wake(context, "s-asleep")

      _slow =
        FakePod.enrol(Listener.port(), "dev-token", "troupe-w-dev-1",
          capacity: 1,
          hold: ["session.activate"]
        )

      admission = Task.async(fn -> Harness.admit(Sessions.get("s-asleep")) end)

      assert_receive {:held, "session.activate", %{"session_id" => "s-asleep", "epoch" => 2},
                      answer},
                     5_000

      assert %{state: "pending", epoch: 2, worker_id: worker_id} = Sessions.get("s-asleep")
      assert is_binary(worker_id)

      assert {:ok, %{"state" => "pending", "step" => "pod_starting"} = again} =
               wake(context, "s-asleep")

      refute Map.has_key?(again, "token")

      assert {:ok, %{"state" => "pending", "step" => "pod_starting"}} =
               Harness.call("token.mint", %{"session_id" => "s-asleep"}, context.caller)

      answer.()
      assert {:ok, _admitted} = Task.await(admission)

      assert %{state: "active", epoch: 2, worker_id: ^worker_id} = Sessions.get("s-asleep")

      assert {:ok, %{"state" => "active", "token" => token}} =
               Harness.call("token.mint", %{"session_id" => "s-asleep"}, context.caller)

      assert is_binary(token)
    end

    test "is a wake with room: a second open while the pod restores it is told to wait",
         context do
      {:ok, _} = Fleet.put_profile(%{name: "dev", size_class: "standard"})

      _slow =
        FakePod.enrol(Listener.port(), "dev-token", "troupe-w-dev-0",
          capacity: 4,
          hold: ["session.activate"]
        )

      asleep(context, "s-asleep")
      first = Task.async(fn -> wake(context, "s-asleep") end)
      assert_receive {:held, "session.activate", %{"session_id" => "s-asleep"}, answer}, 5_000

      assert %{state: "pending", epoch: 2, worker_id: worker_id} = Sessions.get("s-asleep")
      assert is_binary(worker_id)

      assert {:ok, %{"state" => "pending", "step" => "pod_starting"} = second} =
               wake(context, "s-asleep")

      refute Map.has_key?(second, "endpoint")

      answer.()

      assert {:ok, %{"state" => "active", "epoch" => 2, "worker_id" => ^worker_id}} =
               Task.await(first)

      assert %{state: "active", worker_id: ^worker_id} = Sessions.get("s-asleep")
    end

    test "that does not take it gives its slot back, and the session waits for the next pass",
         context do
      full_pod(context)

      assert {:ok, %{"session_id" => id, "state" => "pending"}} =
               create(context, prompt: "the thing")

      _refusing =
        FakePod.enrol(Listener.port(), "dev-token", "troupe-w-dev-1",
          capacity: 1,
          refuse: %{"session.activate" => %{"code" => -32_603, "message" => "internal_error"}}
        )

      assert {:error, _not_taken} = Harness.admit(Sessions.get(id))

      assert %{state: "pending", worker_id: nil, pending_prompt: "the thing"} = Sessions.get(id)
      assert %{used: 1} = Placement.inspect_state("dev")
      assert [%{id: ^id}] = Sessions.pending_for("dev")
      assert %{active: 1, pending: 1} = plan(context)
    end

    test "is put to sleep by the sweep once nobody has written it back for a minute", context do
      {:ok, _} = Fleet.put_profile(%{name: "dev", size_class: "standard"})
      pod = FakePod.enrol(Listener.port(), "dev-token", "troupe-w-dev-0", capacity: 4)
      worker = Fleet.get_worker(pod.worker_id)

      # Placed by a replica that went away before the pod answered it.
      stale = waiting(context)
      {:ok, _} = Placement.reserve("dev", stale.id)
      written_ago(stale.id, Sweeper.adrift_after_ms() + 1_000)

      # And one being started now, which is the start's to finish.
      fresh = waiting(context)
      {:ok, _} = Placement.reserve("dev", fresh.id)

      :ok = Sweeper.run()

      assert %{state: "dormant", worker_id: nil} = Sessions.get(stale.id)
      assert %{state: "pending", worker_id: worker_id} = Sessions.get(fresh.id)
      assert worker_id == worker.id
      assert %{used: 1} = Placement.inspect_state("dev")
    end
  end

  describe "a session erased while it is being placed" do
    test "stays erased, uncounted, when the erasure comes first", context do
      {:ok, _} = Fleet.put_profile(%{name: "dev", size_class: "standard", max_sessions: 1})
      _pod = FakePod.enrol(Listener.port(), "dev-token", "troupe-w-dev-0", capacity: 4)

      # What the scaler read as waiting, before the erasure.
      read = waiting(context)

      assert {:ok, %{"erased" => true}} =
               Harness.call("session.erase", %{"session_id" => read.id}, context.caller)

      assert {:error, :erased} = Harness.admit(read)
      refute_receive {:pushed, "session.activate", _}, 200

      assert Sessions.get(read.id).state == "erased"
      assert Sessions.demand_for("dev") == %{active: 0, pending: 0}
      assert %{used: 0} = Placement.inspect_state("dev")
      assert {:ok, %{"session_id" => _}} = create(context)
    end

    test "stays erased, uncounted, when the pod answers after it", context do
      {:ok, _} = Fleet.put_profile(%{name: "dev", size_class: "standard", max_sessions: 1})

      _pod =
        FakePod.enrol(Listener.port(), "dev-token", "troupe-w-dev-0",
          capacity: 4,
          hold: ["session.activate"]
        )

      read = waiting(context)
      admission = Task.async(fn -> Harness.admit(read) end)

      # The pod has been asked to start it, and has not answered yet.
      assert_receive {:held, "session.activate", %{"session_id" => id}, answer}, 5_000
      assert id == read.id

      assert {:ok, %{"erased" => true}} =
               Harness.call("session.erase", %{"session_id" => id}, context.caller)

      assert_receive {:pushed, "session.erase", %{"session_id" => ^id}}, 5_000

      # It answers that it started it, after the erasure told it to drop it.
      answer.()
      assert {:error, :erased} = Task.await(admission)

      # So it is told again, now that it has it.
      assert_receive {:pushed, "session.erase", %{"session_id" => ^id}}, 5_000

      assert Sessions.get(id).state == "erased"
      assert Sessions.demand_for("dev") == %{active: 0, pending: 0}
      assert %{used: 0} = Placement.inspect_state("dev")
    end

    test "is never put back to wait, nor placed, once it is erased", context do
      {:ok, _} = Fleet.put_profile(%{name: "dev", size_class: "standard"})
      pod = FakePod.enrol(Listener.port(), "dev-token", "troupe-w-dev-0", capacity: 4)
      session = on_pod(context, pod.worker_id)

      assert {:ok, %{"erased" => true}} =
               Harness.call("session.erase", %{"session_id" => session.id}, context.caller)

      assert {:error, :erased} = Sessions.admitted(session.id)
      assert {:error, :erased} = Sessions.wait(session.id, "hello")
      assert {:error, :erased} = Sessions.place(session.id, Fleet.get_worker(pod.worker_id))

      assert Sessions.get(session.id).state == "erased"
      assert Sessions.demand_for("dev") == %{active: 0, pending: 0}
    end
  end

  # -- helpers ----------------------------------------------------------------

  defp plan(_context), do: Scaler.plan(Fleet.get_profile("dev"))

  defp later(seconds), do: DateTime.add(@now, seconds, :second)

  defp cluster_replicas,
    do: get_in(FakeCluster.get("WorkerProfile", "dev"), ["spec", "replicas"])

  # A session waiting for room, as a create on a full profile leaves it.
  defp waiting(context) do
    {:ok, session} =
      Sessions.create(%{
        id: "s-#{System.unique_integer([:positive])}",
        owner_id: context.ada.id,
        owner_subject: context.ada.subject,
        team_id: context.team.id,
        profile: "dev",
        state: "pending",
        epoch: 1
      })

    session
  end

  # A session running on a pod, as placement and the pod's answer leave it.
  defp on_pod(context, worker_id) do
    {:ok, session} = started_on(waiting(context).id, Fleet.get_worker(worker_id))
    session
  end

  # `token.mint` every 25 ms until the plane hands out the pod, each answer told to the
  # test, and whether the pod had answered by then.
  defp poll_for_pod(caller, id, answered, test) do
    {:ok, answer} = Harness.call("token.mint", %{"session_id" => id}, caller)
    send(test, {:polled, answer})

    if is_binary(answer["token"]) do
      {:handed, :atomics.get(answered, 1) == 1, answer}
    else
      Process.sleep(25)
      poll_for_pod(caller, id, answered, test)
    end
  end

  # A drain the scaler starts runs in the background until the plane's index has the pod
  # empty, which each test makes it. Waited for before the test ends, so that it does not
  # outlive the database it reads: found by its label and whom it was started for.
  defp drains_finished do
    test = self()

    for pid <- Process.list(),
        {:dictionary, dictionary} <- [Process.info(pid, :dictionary)],
        test in Keyword.get(dictionary, :"$callers", []),
        match?("troupe drain " <> _pod, Keyword.get(dictionary, :"$process_label")) do
      reference = Process.monitor(pid)

      receive do
        {:DOWN, ^reference, :process, _pid, _reason} -> :ok
      after
        5_000 -> flunk("a drain the scaler started did not finish")
      end
    end
  end

  # A dormant session of ada's on `dev`, as a pod's idle timer leaves it.
  defp asleep(context, id) do
    {:ok, session} =
      Sessions.create(%{
        id: id,
        owner_subject: context.ada.subject,
        owner_id: context.ada.id,
        team_id: context.team.id,
        profile: "dev",
        state: "dormant"
      })

    session
  end

  defp wake(context, id),
    do: Harness.call("session.open", %{"session_id" => id, "mode" => "activate"}, context.caller)

  # One pod of one place, taken by a session of ada's.
  defp full_pod(context) do
    {:ok, _} = Fleet.put_profile(%{name: "dev", size_class: "standard"})
    _pod = FakePod.enrol(Listener.port(), "dev-token", "troupe-w-dev-0", capacity: 1)
    assert {:ok, %{"token" => _}} = create(context)
    assert_receive {:pushed, "session.activate", _}, 5_000
  end

  # A session `active` on no pod, last written `ago_ms` ago.
  defp adrift(context, id, ago_ms) do
    {:ok, session} =
      Sessions.create(%{
        id: id,
        owner_subject: context.ada.subject,
        team_id: context.team.id,
        profile: "dev",
        state: "active"
      })

    %{session | updated_at: written_ago(id, ago_ms)}
  end

  defp written_ago(id, ago_ms) do
    at = DateTime.add(DateTime.utc_now(), -ago_ms, :millisecond)
    Repo.update_all(from(s in Sessions.Session, where: s.id == ^id), set: [updated_at: at])
    at
  end

  # Every worker of the profile, last heard from a minute ago. The lease is fifteen
  # seconds, so this is a pod the plane has every reason to presume lost.
  defp gone_quiet do
    Repo.update_all(
      from(w in Worker, where: w.profile == "dev"),
      set: [last_heartbeat_at: DateTime.add(DateTime.utc_now(), -60, :second)]
    )
  end

  defp create(context, opts \\ []) do
    Harness.call(
      "session.create",
      %{
        "profile" => "dev",
        "team" => "engineering",
        "prompt" => Keyword.get(opts, :prompt, "hello")
      }
      |> then(fn params ->
        if agent = opts[:agent], do: Map.put(params, "agent", agent), else: params
      end),
      context.caller
    )
  end

  # Rows straight into the index. What is under test here is the arithmetic over a count,
  # and driving it through `session.create` would need as many pods as sessions.
  defp seed(context, counts) do
    Repo.delete_all(Troupe.Plane.Sessions.Session)

    for state <- [:active, :pending], n <- 1..Keyword.get(counts, state, 0)//1 do
      {:ok, _} =
        Sessions.create(%{
          id: "s-#{state}-#{n}",
          owner_id: context.ada.id,
          owner_subject: context.ada.subject,
          team_id: context.team.id,
          profile: "dev",
          kind: "team",
          visibility: "private",
          state: to_string(state),
          epoch: 1
        })
    end
  end
end
