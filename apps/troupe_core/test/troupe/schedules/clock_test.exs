defmodule Troupe.Schedules.ClockTest do
  @moduledoc """
  The daemon's clock for the schedules on this computer (#1282), ticked by hand: a schedule
  fires at the minute its cron names, once, and not between; a firing while the last run is
  awake starts nothing and is recorded so; a run is a session whose allow list is its own
  layer of rules, every other ask answered no in its log, its turns and its spend capped;
  its end is written as the schedule's `last_run`; its origin names the schedule; and the
  daemon is told its session id before it starts, which is how it is put under Local only.
  """

  use Troupe.SessionCase, async: true

  alias Troupe.Schedules
  alias Troupe.Schedules.Clock

  defp clock(context, model, extra \\ []) do
    fake =
      start_supervised!(
        {Troupe.LLM.Fake,
         steps: Keyword.get(model, :steps, []),
         default: {:text, "done"},
         delay_ms: Keyword.get(model, :delay_ms, 0),
         cost_micros: Keyword.get(model, :cost_micros, :derived)},
        id: {Troupe.LLM.Fake, System.unique_integer([:positive])}
      )

    me = self()
    name = :"clock_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Clock,
       [
         name: name,
         state_dir: context.state_dir,
         timer: false,
         on_start: fn sid ->
           send(me, {:on_start, sid, Troupe.get_session(sid)})
           :ok
         end,
         session: [
           fake: fake,
           config_overrides:
             [provider: "fake", model: "fake-model", state_dir: context.state_dir] ++
               Keyword.get(extra, :overrides, [])
         ]
       ] ++ Keyword.delete(extra, :overrides)}
    )

    name
  end

  defp put(context, extra) do
    {:ok, schedule, _created} =
      Schedules.put(
        Map.merge(
          %{
            "name" => "morning",
            "cron" => "0 7 * * *",
            "workspace" => context.workspace,
            "prompt" => "say what changed"
          },
          extra
        ),
        state_dir: context.state_dir
      )

    schedule
  end

  defp last_run(context, name \\ "morning"),
    do: Schedules.get(name, state_dir: context.state_dir)["last_run"]

  defp await_ended(context, name \\ "morning") do
    eventually(fn -> last_run(context, name)["ended"] not in [nil, "running"] end, 15_000)
    last_run(context, name)
  end

  test "fires at the minute its cron names, once, and records how the run ended", context do
    clock = clock(context, [])
    put(context, %{})

    assert Clock.tick(clock, ~U[2026-12-04 06:59:30Z]) == []
    assert [{"morning", {:started, sid}}] = Clock.tick(clock, ~U[2026-12-04 07:00:10Z])
    assert Clock.tick(clock, ~U[2026-12-04 07:00:50Z]) == []

    # Told before the session existed, so a turn it starts is already under Local only.
    assert_received {:on_start, ^sid, nil}

    assert %{"session_id" => ^sid, "at" => "2026-12-04T07:00:00Z", "ended" => "done"} =
             await_ended(context)

    [created] = events_of_type(sid, "session_created")

    assert %{"kind" => "schedule", "schedule" => "morning", "source" => "schedule"} =
             created.data["origin"]

    assert [%{data: %{"source" => "schedule"}}] = events_of_type(sid, "trigger_fired")
    assert %{origin: %{"kind" => "schedule", "schedule" => "morning"}} = Troupe.get_session(sid)
    Troupe.stop_session(sid)
  end

  test "a schedule switched off does not fire, and run now fires it once", context do
    clock = clock(context, [])
    put(context, %{})
    {:ok, _off} = Schedules.set_enabled("morning", false, state_dir: context.state_dir)

    assert Clock.tick(clock, ~U[2026-12-04 07:00:00Z]) == []
    assert {:started, sid} = Clock.run_now(clock, "morning")
    assert %{"session_id" => ^sid, "ended" => "done"} = await_ended(context)
    assert {:error, :not_found} = Clock.run_now(clock, "evening")
    Troupe.stop_session(sid)
  end

  test "a firing while the last run is awake starts nothing and says so", context do
    clock = clock(context, delay_ms: 300)
    put(context, %{"cron" => "* * * * *"})

    [{"morning", {:started, sid}}] = Clock.tick(clock, ~U[2026-12-04 07:00:00Z])

    assert [{"morning", {:skipped, "previous run awake"}}] =
             Clock.tick(clock, ~U[2026-12-04 07:01:00Z])

    schedule = Schedules.get("morning", state_dir: context.state_dir)

    assert %{
             "at" => "2026-12-04T07:01:00Z",
             "reason" => "previous run awake",
             "session_id" => ^sid
           } = schedule["last_skip"]

    assert %{"session_id" => ^sid} = await_ended(context)
    Troupe.stop_session(sid)
  end

  test "the allow list runs a tool unasked; what it does not name is refused in the log",
       context do
    clock = clock(context, steps: [{:tools, [{"needs_approval", %{}}]}, {:text, "done"}])
    put(context, %{"allow" => ["needs_approval"]})

    {:started, allowed} = Clock.run_now(clock, "morning")
    assert %{"ended" => "done"} = await_ended(context)
    assert events_of_type(allowed, "approval_requested") == []
    assert [%{data: %{"ok" => true}}] = events_of_type(allowed, "tool_call_completed")
    Troupe.stop_session(allowed)
  end

  test "a call the allow list does not name is answered no, and the run says it was refused",
       context do
    clock =
      clock(context, steps: [{:tools, [{"needs_approval", %{}}]}, {:text, "done without it"}])

    put(context, %{"allow" => ["web_fetch"]})

    {:started, refused} = Clock.run_now(clock, "morning")
    assert %{"ended" => "refused", "detail" => detail} = await_ended(context)
    assert detail =~ "an approval was refused, with nobody to ask"
    assert [_] = events_of_type(refused, "approval_requested")
    assert [%{data: %{"decision" => "deny"}}] = events_of_type(refused, "approval_decided")
    Troupe.stop_session(refused)
  end

  test "nothing else approves for a run: auto_approve is off whatever else said it", context do
    clock =
      clock(context, [steps: [{:tools, [{"needs_approval", %{}}]}, {:text, "done"}]],
        overrides: [auto_approve: true]
      )

    put(context, %{})

    {:started, sid} = Clock.run_now(clock, "morning")
    assert %{"ended" => "refused"} = await_ended(context)
    Troupe.stop_session(sid)
  end

  test "a run stops at its turns", context do
    steps = for n <- 1..5, do: {:tools, [{"needs_approval", %{"n" => n}}]}
    clock = clock(context, steps: steps)
    put(context, %{"allow" => ["needs_approval"], "max_turns" => 2})

    {:started, sid} = Clock.run_now(clock, "morning")

    assert %{"ended" => "turns_spent", "detail" => "stopped at its 2 turns"} =
             await_ended(context)

    Troupe.stop_session(sid)
  end

  test "a run stops at its budget, the turn cancelled once it has spent it", context do
    steps = for n <- 1..5, do: {:tools, [{"needs_approval", %{"n" => n}}]}
    clock = clock(context, steps: steps, delay_ms: 100, cost_micros: 40_000)
    put(context, %{"allow" => ["needs_approval"], "budget_micros" => 100_000})

    {:started, sid} = Clock.run_now(clock, "morning")

    assert %{"ended" => "over_budget", "detail" => detail, "spent_micros" => spent} =
             await_ended(context)

    assert detail =~ "stopped at its budget of $0.10"
    assert spent >= 100_000
    assert [_] = events_of_type(sid, "cancelled")
    Troupe.stop_session(sid)
  end

  test "a run that cannot start says why, and the clock goes on", context do
    clock = clock(context, [])
    put(context, %{"agent" => "nobody-here"})

    assert {:not_started, sentence} = Clock.run_now(clock, "morning")
    assert sentence =~ "nobody-here"
    assert %{"ended" => "not_started", "session_id" => nil} = last_run(context)
  end

  test "a run the record says was under way when the daemon stopped is written interrupted",
       context do
    put(context, %{})

    gone = %{
      "at" => "2026-12-04T07:00:00Z",
      "session_id" => "S0NEGONE",
      "ended" => "running",
      "detail" => nil
    }

    {:ok, _} = Schedules.record("morning", gone, state_dir: context.state_dir)

    _clock = clock(context, [])
    assert %{"ended" => "interrupted"} = last_run(context)
  end
end
