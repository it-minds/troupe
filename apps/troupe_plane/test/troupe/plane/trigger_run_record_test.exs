defmodule Troupe.Plane.TriggerRunRecordTest do
  @moduledoc """
  A trigger's run is a temporary session with a record of its own (#1536).

  A new trigger's runs are throwaway, and one from before keeps the lifespan it has. The
  run's session says whose run it is. The run's record carries how it ended, why, what it
  published and the finish its root reported, written as the pod reports the session's
  turns ending, so a card reads the same after the sweep erased the session. A run whose
  session no pod holds while it was working is ended by the fleet's sweep.
  """

  use Troupe.Plane.DataCase, async: false

  alias Troupe.Plane.{
    Admin,
    Artifacts,
    Audit,
    FakePod,
    Harness,
    Identity,
    Repo,
    Sessions,
    Triggers
  }

  alias Troupe.Plane.Control.{Connections, Listener}
  alias Troupe.Plane.Fleet.Sweeper
  alias Troupe.Plane.Proposals.Made
  alias Troupe.Plane.Sessions.Session
  alias Troupe.Plane.Triggers.Run

  @moduletag timeout: 60_000

  @finish %{
    "summary" => "the weekly report is rebuilt from the new export",
    "ran" => "build.exs over the export",
    "passed" => "the page renders, 42 rows",
    "unverified" => "the totals against last week",
    "needs" => "none"
  }

  setup do
    start_supervised!({Registry, keys: :duplicate, name: Troupe.Plane.Control.Registry})
    start_supervised!(Connections)
    start_supervised!(Troupe.Plane.Singleton)
    start_supervised!({Listener, port: 0, verify: &FakePod.verify/1})

    team = team_with_grant("engineering", "dev", name: "engineering", budget_micros: 0)
    {:ok, principal, _secret} = principal!(team, %{name: "nightly", profiles: ["dev"]})
    # Room for every run a test fires at once.
    pod = FakePod.enrol(Listener.port(), "dev-token", "troupe-w-dev-0", capacity: 16)

    %{team: team, principal: principal, pod: pod}
  end

  describe "a trigger's lifespan" do
    test "is throwaway for a new trigger, and one from before keeps its own through a put",
         context do
      assert trigger!(context, "fresh").lifespan == "throwaway"

      # A row from before the default moved, as the migration leaves it.
      older = trigger!(context, "older")

      {1, _} =
        Repo.update_all(from(t in Triggers.Trigger, where: t.id == ^older.id),
          set: [lifespan: "normal"]
        )

      {:ok, switched} =
        Triggers.put(context.team, %{"name" => "older", "enabled" => false}, "root")

      assert switched.lifespan == "normal"
      assert Triggers.trigger_json(switched)["lifespan"] == "normal"
    end
  end

  describe "a run's session" do
    test "says which trigger and which run made it, as fields a client reads", context do
      trigger = trigger!(context, "nightly")
      {run, session} = fire!(trigger, "cron:1")

      row = Sessions.get(session.id)
      assert row.trigger_id == trigger.id
      assert row.run_id == run.id

      owner = Identity.get_user(session.owner_subject)

      assert {:ok, %{"sessions" => [listed]}} =
               Harness.call("sessions.list", %{"trigger" => "nightly"}, %{
                 user: owner,
                 platform_admin?: false
               })

      assert listed["trigger_id"] == trigger.id
      assert listed["run_id"] == run.id
    end
  end

  describe "the run's record" do
    test "is written each time its session's root ends a turn or a loop, and on a status that ends it",
         context do
      trigger = trigger!(context, "nightly", %{"concurrency" => 4})

      {done, session} = fire!(trigger, "cron:done")
      # A subagent resting is no ending.
      lifecycle(context.pod, session, "turn_ended", "waiting")
      status(context.pod, session, %{"status" => "thinking"})
      eventually(fn -> Sessions.get(session.id).status == "thinking" end)
      assert Repo.get(Run, done.id).outcome == nil

      lifecycle(context.pod, session, "turn_ended", nil)
      assert %Run{outcome: "done", reason: nil, ended_at: %DateTime{}} = settled(done)

      {failed, session} = fire!(trigger, "cron:failed")
      lifecycle(context.pod, session, "turn_ended", "tool_failures")
      assert %Run{outcome: "failed", reason: reason} = settled(failed)
      assert reason =~ "tools failed too often"

      {stopped, session} = fire!(trigger, "cron:stopped")
      lifecycle(context.pod, session, "loop_stopped", "requested")

      assert %Run{outcome: "stopped", reason: "its loop was stopped: requested"} =
               settled(stopped)

      {cut, session} = fire!(trigger, "cron:cut")
      status(context.pod, session, %{"status" => "interrupted"})
      assert %Run{outcome: "interrupted"} = settled(cut)
    end

    test "a run a limit ended says which one and its size", context do
      trigger = trigger!(context, "nightly", %{"concurrency" => 10})

      rows = [
        {%{"limit" => "max_turns", "amount" => 40}, "it made the 40 model calls it may"},
        {%{"limit" => "max_input_tokens", "amount" => 2_000_000}, "it reached its 2,000,000 input tokens"},
        {%{"limit" => "max_output_tokens", "amount" => 400_000}, "it reached its 400,000 output tokens"},
        {%{"limit" => "wall_clock", "amount" => 1_800_000}, "it worked the 30 min it may"},
        {%{"limit" => "budget_micros", "amount" => 1_000_000}, "it spent its budget of $1.00"},
        {%{"limit" => "budget_micros", "amount" => 500}, "it spent its budget of under a cent"},
        {nil, "it reached one of its session's limits"}
      ]

      for {{done_limit, sentence}, i} <- Enum.with_index(rows) do
        {run, session} = fire!(trigger, "cron:limit-#{i}")

        status(context.pod, session, %{
          "status" => "done",
          "done_reason" => "budget_exhausted",
          "done_limit" => done_limit
        })

        assert %Run{outcome: "done", reason: ^sentence} = settled(run)
      end
    end

    test "a loop a limit stopped says which one", context do
      trigger = trigger!(context, "nightly")
      {run, session} = fire!(trigger, "cron:loop")

      report(context.pod, "session.lifecycle", %{
        "session_id" => session.id,
        "epoch" => session.epoch,
        "event" => "loop_stopped",
        "key" => "seq:9",
        "state" => "idle",
        "reason" => "budget",
        "done_limit" => %{"limit" => "max_turns", "amount" => 40}
      })

      assert %Run{outcome: "done", reason: "its loop stopped: it made the 40 model calls it may"} =
               settled(run)
    end

    test "keeps the finish its root reported, and the artifact and version it published",
         context do
      trigger = trigger!(context, "nightly")
      {run, session} = fire!(trigger, "cron:1")

      status(context.pod, session, %{
        "status" => "idle",
        "finish" => Map.put(@finish, "changed", %{"files" => []})
      })

      eventually(fn -> Repo.get(Run, run.id).finish != nil end)
      assert Repo.get(Run, run.id).finish == @finish

      :ok = Triggers.published(session.id, "art-report", 3)

      assert %Run{artifact_id: "art-report", artifact_version: 3, published_at: %DateTime{}} =
               Repo.get(Run, run.id)

      # A part longer than the record keeps is cut, and says which.
      long = String.duplicate("é", 3_000)
      :ok = Triggers.record_finish(session.id, Map.put(@finish, "summary", long))
      kept = Repo.get(Run, run.id).finish
      assert kept["cut"] == ["summary"]
      assert byte_size(kept["summary"]) <= 4_096
      assert String.valid?(kept["summary"])
    end

    test "says what its session published, each version as it is published", context do
      Application.put_env(:troupe_plane, :artifacts, url: "https://artifacts.example.test")
      on_exit(fn -> Application.delete_env(:troupe_plane, :artifacts) end)
      delete_artifact_objects_on_exit()

      trigger = trigger!(context, "nightly")
      {run, session} = fire!(trigger, "cron:1")
      ada = person("ada@example.test", ["engineering"])
      page = [%{"path" => "index.html", "bytes" => Base.encode64("<h1>Weekly</h1>")}]
      from_run = [session: Sessions.get(session.id)]

      {:ok, first} =
        Artifacts.publish(
          ada,
          %{"title" => "Weekly", "kind" => "html", "files" => page},
          from_run
        )

      id = first["id"]

      assert %Run{artifact_id: ^id, artifact_version: 1, published_at: %DateTime{}} =
               Repo.get(Run, run.id)

      {:ok, _second} =
        Artifacts.publish(
          ada,
          %{"id" => id, "title" => "Weekly", "kind" => "html", "files" => page},
          from_run
        )

      assert %Run{artifact_id: ^id, artifact_version: 2} = Repo.get(Run, run.id)

      # Published from no run, it is on no run's record.
      {:ok, _own} =
        Artifacts.publish(ada, %{"title" => "Mine", "kind" => "html", "files" => page})

      assert %Run{artifact_id: ^id} = Repo.get(Run, run.id)
    end

    test "keeps no finish for a sensitive session, nor for a session no trigger made", context do
      trigger = trigger!(context, "nightly")
      {run, session} = fire!(trigger, "cron:1")

      {1, _} =
        Repo.update_all(from(s in Session, where: s.id == ^session.id),
          set: [sensitive_at: DateTime.utc_now(), sensitive_by: "rule"]
        )

      :ok = Triggers.record_finish(session.id, @finish)
      assert Repo.get(Run, run.id).finish == nil
      assert :ok = Triggers.record_finish("not-a-run", @finish)
    end

    test "is what a card reads once the session is erased, and a link to it says erased",
         context do
      trigger = trigger!(context, "nightly")
      {run, session} = fire!(trigger, "cron:1")
      lifecycle(context.pod, session, "turn_ended", nil)
      settled(run)
      :ok = Triggers.published(session.id, "art-report", 2)

      {1, _} =
        Repo.update_all(from(s in Session, where: s.id == ^session.id), set: [state: "erased"])

      assert [{run, _trigger, session}] = Triggers.runs(context.team, trigger: "nightly")
      json = Triggers.run_json(run, session)
      assert json["state"] == "done"
      assert json["outcome"] == "done"
      assert json["session_erased"] == true
      assert json["artifact_id"] == "art-report"
      assert json["artifact_version"] == 2
      # An administrator's listing never carries what the session said.
      refute Map.has_key?(json, "finish")

      note = Triggers.note(%{run | finish: @finish}, trigger)
      assert note =~ "A run of the trigger nightly"
      assert note =~ "ended done."
      assert note =~ "It published the artifact art-report, version 2."
      assert note =~ "unverified: the totals against last week"
    end

    test "the runs of the triggers a session made, for an administrator", context do
      trigger = trigger!(context, "nightly")
      _other = trigger!(context, "other")
      {run, _session} = fire!(trigger, "cron:1")

      Repo.insert_all(Made, [
        %{
          trigger_id: trigger.id,
          team_id: context.team.id,
          user_id: person("ada@example.test", ["engineering"]).id,
          session_id: "s-first",
          proposal: "p-1",
          artifact_id: "art-1",
          inserted_at: DateTime.utc_now()
        }
      ])

      root = %{subject: "root@example.test", role: :platform_admin, teams: ["engineering"]}

      assert {:ok, [listed]} = Admin.runs_list(root, team: "engineering", from_session: "s-first")
      assert listed["id"] == run.id
      assert {:ok, []} = Admin.runs_list(root, team: "engineering", from_session: "s-none")
      assert Triggers.trigger_json(trigger)["made_from_session"] == "s-first"
    end
  end

  describe "a run whose session no pod holds" do
    test "is ended by the fleet's sweep, interrupted, audited, and only once", context do
      trigger = trigger!(context, "nightly", %{"concurrency" => 4})
      {lost, session} = fire!(trigger, "cron:lost")
      status(context.pod, session, %{"status" => "thinking"})
      eventually(fn -> Sessions.get(session.id).status == "thinking" end)
      asleep!(session, "dormant")

      # One waiting on a person, and one that ended, are left as they are.
      {waiting, session} = fire!(trigger, "cron:waiting")
      status(context.pod, session, %{"status" => "waiting", "pending_questions" => 1})
      eventually(fn -> Sessions.get(session.id).status == "waiting" end)
      asleep!(session, "dormant")

      {erased, session} = fire!(trigger, "cron:erased")
      status(context.pod, session, %{"status" => "acting"})
      eventually(fn -> Sessions.get(session.id).status == "acting" end)
      asleep!(session, "erased")

      :ok = Sweeper.run()

      assert %Run{outcome: "interrupted", reason: reason} = Repo.get(Run, lost.id)
      assert reason =~ "the pod lost it"

      assert %Run{outcome: "stopped", reason: "its session was erased before the run ended"} =
               Repo.get(Run, erased.id)

      assert Repo.get(Run, waiting.id).outcome == nil

      assert [{run, _t, session}] =
               Enum.filter(Triggers.runs(context.team), fn {r, _, _} -> r.id == lost.id end)

      assert Triggers.state_of(run, session) == "failed"

      assert [_, _] =
               Audit.list(actor: "system:sweeper")
               |> Enum.filter(&(&1.action == "trigger.run.end"))

      assert Triggers.end_unheld(0) == []
    end

    test "is not ended while its session is awake on a pod, or written within the window",
         context do
      trigger = trigger!(context, "nightly")
      {run, session} = fire!(trigger, "cron:1")
      status(context.pod, session, %{"status" => "thinking"})
      eventually(fn -> Sessions.get(session.id).status == "thinking" end)

      assert Triggers.end_unheld(0) == []

      {1, _} =
        Repo.update_all(from(s in Session, where: s.id == ^session.id), set: [state: "dormant"])

      assert Triggers.end_unheld(60_000) == []
      assert Repo.get(Run, run.id).outcome == nil
    end
  end

  # -- helpers ----------------------------------------------------------------

  describe "what a run did" do
    @counts [
      %{"server" => "mail", "tool" => "send", "ok" => 7, "failed" => 1, "refused" => 0, "stopped" => 0},
      %{"server" => nil, "tool" => "shell", "ok" => 0, "failed" => 0, "refused" => 2, "stopped" => 0}
    ]

    test "keeps the counts its session reported, newest whole, and a shape it does not know not at all", context do
      trigger = trigger!(context, "nightly")
      {run, session} = fire!(trigger, "cron:1")

      status(context.pod, session, %{"status" => "thinking", "actions" => @counts})
      eventually(fn -> Repo.get(Run, run.id).actions != nil end)
      assert Repo.get(Run, run.id).actions == @counts

      :ok = Triggers.record_actions(session.id, [%{"server" => "mail", "tool" => "send"}])
      :ok = Triggers.record_actions(session.id, "nine")
      assert Repo.get(Run, run.id).actions == @counts

      :ok = Triggers.record_actions(session.id, Enum.take(@counts, 1))
      assert length(Repo.get(Run, run.id).actions) == 1
    end

    test "a done run with a failed call has problems, a refused one has none", context do
      trigger = trigger!(context, "nightly")
      {run, session} = fire!(trigger, "cron:1")
      :ok = Triggers.record_actions(session.id, @counts)

      assert %{"problems" => 1, "actions" => @counts} = Triggers.run_json(Repo.get(Run, run.id), nil)

      :ok = Triggers.record_actions(session.id, tl(@counts))
      assert %{"problems" => 0} = Triggers.run_json(Repo.get(Run, run.id), nil)

      {other, _session} = fire!(trigger!(context, "quiet"), "cron:2")
      assert %{"problems" => 0, "actions" => []} = Triggers.run_json(Repo.get(Run, other.id), nil)
    end

    test "a run whose prompt never ran is failed and says why, and a later turn overwrites it", context do
      trigger = trigger!(context, "nightly")
      {run, session} = fire!(trigger, "cron:never")

      report(context.pod, "session.dormant", %{
        "session_id" => session.id,
        "epoch" => session.epoch,
        "last_seq" => 2,
        "status" => "idle",
        "never_ran" => true,
        "actions" => []
      })

      assert %Run{outcome: "failed", reason: reason} = settled(run)
      assert reason =~ "its prompt was never run"
      assert Triggers.run_json(Repo.get(Run, run.id), Sessions.get(session.id))["state"] == "failed"

      :ok = Triggers.turn_ended(session.id, nil)
      assert %Run{outcome: "done", reason: nil} = Repo.get(Run, run.id)
      refute Triggers.never_ran(session.id)
    end
  end

  defp trigger!(context, name, attrs \\ %{}) do
    base = %{
      "name" => name,
      "principal" => context.principal.subject,
      "profile" => "dev",
      "source" => %{"kind" => "webhook", "provider" => "generic"},
      "prompt_template" => "rebuild the report",
      "visibility" => "private"
    }

    {:ok, trigger} = Triggers.put(context.team, Map.merge(base, attrs), "root@example.test")
    trigger
  end

  defp fire!(trigger, key) do
    assert {:ok, fired} = Triggers.fire(trigger, "webhook", key, %{}, "hatchet")
    assert_receive {:pushed, "session.activate", _}, 5_000
    {fired.run, fired.session}
  end

  defp lifecycle(pod, session, event, reason) do
    report(pod, "session.lifecycle", %{
      "session_id" => session.id,
      "epoch" => session.epoch,
      "event" => event,
      "key" => "seq:#{System.unique_integer([:positive])}",
      "state" => "idle",
      "reason" => reason
    })
  end

  defp status(pod, session, fields) do
    report(
      pod,
      "session.status",
      Map.merge(
        %{
          "session_id" => session.id,
          "epoch" => session.epoch,
          "pending_approvals" => 0,
          "pending_questions" => 0,
          "cost_micros" => 100
        },
        fields
      )
    )
  end

  # The session put somewhere no pod holds it, and nothing written of it for a while.
  defp asleep!(session, state) do
    long_ago = DateTime.add(DateTime.utc_now(), -600, :second)

    {1, _} =
      Repo.update_all(from(s in Session, where: s.id == ^session.id),
        set: [state: state, worker_id: nil, updated_at: long_ago]
      )
  end

  defp settled(%Run{id: id}) do
    eventually(fn -> Repo.get(Run, id).outcome != nil end)
    Repo.get(Run, id)
  end

  defp report(pod, method, params) do
    notification = %{"jsonrpc" => "2.0", "method" => method, "params" => params}
    :ok = :gen_tcp.send(pod.socket, [Jason.encode!(notification), ?\n])
  end
end
