defmodule Troupe.Worker.LifecycleReportTest do
  @moduledoc """
  The three moments the plane tells a pod session's person of, as the pod reports them
  (#1345): `session.lifecycle`, one report each, as the session logs it, with the status
  after it, why, and a key naming the occurrence. Lifecycle only: a question's text, a
  tool's name or a turn's words never go in it.
  """

  use ExUnit.Case, async: false

  alias Troupe.Protocol.Event
  alias Troupe.Worker.Session.Manager
  alias Troupe.Worker.Sessions

  setup do
    start_supervised!(Sessions)
    :ok
  end

  test "an approval or a question asked is waiting, keyed by its call" do
    reports =
      moments([
        event(1, "approval_requested", ["root"], %{"call_id" => "c-1", "tool" => "bash"}),
        event(2, "question_asked", ["root", "helper"], %{
          "call_id" => "c-2",
          "question" => "which branch?"
        })
      ])

    assert [
             %{"event" => "waiting", "reason" => "approval", "key" => "call:c-1"} = approval,
             %{"event" => "waiting", "reason" => "question", "key" => "call:c-2"} = question
           ] = reports

    assert approval["state"] == "waiting"
    assert approval["session_id"] == "lifecycle"
    assert approval["epoch"] == nil

    # The question's words are the session's, and stay on the pod.
    refute inspect(question) =~ "which branch"
    refute inspect(approval) =~ "bash"
  end

  test "the root's turn ending is turn_ended, with the harness's reason; a subagent's is not" do
    reports =
      moments([
        event(1, "turn_ended", ["root", "helper"], %{}),
        event(2, "turn_ended", ["root"], %{}),
        event(3, "user_input", ["root"], %{"source" => "user", "text" => "again"}),
        event(4, "turn_ended", ["root"], %{"reason" => "tool_failures"})
      ])

    assert [
             %{"event" => "turn_ended", "key" => "seq:2", "reason" => nil, "state" => "idle"},
             %{"event" => "turn_ended", "key" => "seq:4", "reason" => "tool_failures"}
           ] = reports
  end

  test "a loop's turns are its own, its end is the news, and a turn that failed in it is told" do
    reports =
      moments([
        event(1, "loop_started", ["root"], %{"loop_id" => "l-1", "goal" => "green tests"}),
        event(2, "turn_ended", ["root"], %{}),
        event(3, "turn_ended", ["root"], %{"reason" => "agent_failed", "detail" => "boom"}),
        event(4, "loop_stopped", ["root"], %{"loop_id" => "l-1", "reason" => "goal_complete"}),
        event(5, "turn_ended", ["root"], %{})
      ])

    assert [
             %{"event" => "turn_ended", "key" => "seq:3", "reason" => "agent_failed"} = failed,
             %{"event" => "loop_stopped", "key" => "seq:4", "reason" => "goal_complete"},
             %{"event" => "turn_ended", "key" => "seq:5"}
           ] = reports

    refute inspect(failed) =~ "boom"
  end

  test "a manager that is not running a session reports nothing" do
    test = self()
    opts = [session_id: "asleep", report: &send(test, {:report, &1})]
    manager = start_supervised!({Manager, opts})

    send(
      manager,
      {:troupe_event, "asleep", event(1, "question_asked", ["root"], %{"call_id" => "c"})}
    )

    :sys.get_state(manager)

    refute_received {:report, %{"type" => "session.lifecycle"}}
  end

  describe "a trigger's run's finish (#1536)" do
    @report %{
      "summary" => "the report is rebuilt",
      "ran" => "mix run build.exs",
      "passed" => "the page renders",
      "unverified" => "none",
      "needs" => "none",
      "changed" => %{"files" => []}
    }

    test "is said in its status once its root reports one, in the parts a delegation's finish has" do
      statuses = statuses(trigger_origin(), nil, [done(1, @report)])

      assert %{"finish" => finish} = List.last(statuses)
      assert finish == Map.delete(@report, "changed")
    end

    test "is said for no other session, and for no sensitive run" do
      statuses = statuses(%{"kind" => "user"}, nil, [done(1, @report)])
      refute Enum.any?(statuses, &Map.has_key?(&1, "finish"))

      sensitive = %{"at" => "2026-12-10T10:00:00Z", "by" => "rule", "how" => "rule"}
      statuses = statuses(trigger_origin(), sensitive, [done(1, @report)])
      refute Enum.any?(statuses, &Map.has_key?(&1, "finish"))
    end

    test "is said of the root's finish only, not a subagent's" do
      statuses =
        statuses(trigger_origin(), nil, [
          %Event{seq: 1, type: "agent_done", agent: ["root", "helper"], data: %{"report" => @report}}
        ])

      refute Enum.any?(statuses, &Map.has_key?(&1, "finish"))
    end

    defp trigger_origin, do: %{"kind" => "trigger", "trigger" => "nightly"}

    defp done(seq, report),
      do: %Event{seq: seq, type: "agent_done", agent: ["root"], data: %{"report" => report}}

    # The `session.status` reports a manager made for a session started as `origin`, marked
    # `sensitive` or not, sent `events` in order.
    defp statuses(origin, sensitive, events) do
      test = self()
      id = "run-#{System.unique_integer([:positive])}"
      opts = [session_id: id, origin: origin, report: &send(test, {:report, &1})]
      manager = start_supervised!({Manager, opts}, id: id)

      :sys.replace_state(manager, fn state ->
        %{state | status: :active, lifecycle: %{state.lifecycle | sensitive: sensitive}}
      end)

      for event <- events, do: send(manager, {:troupe_event, id, event})
      :sys.get_state(manager)

      collect("session.status", [])
    end
  end

  # One manager with no tree behind it, marked active so that it reports, sent `events` in
  # order; the `session.lifecycle` reports it made, in the order it made them.
  defp moments(events) do
    test = self()
    opts = [session_id: "lifecycle", report: &send(test, {:report, &1})]
    manager = start_supervised!({Manager, opts})
    :sys.replace_state(manager, &%{&1 | status: :active})

    for event <- events, do: send(manager, {:troupe_event, "lifecycle", event})
    # A call is answered after every event sent before it is folded.
    :sys.get_state(manager)

    collect("session.lifecycle", [])
  end

  defp collect(type, acc) do
    receive do
      {:report, %{"type" => ^type} = report} -> collect(type, [report | acc])
      {:report, _other} -> collect(type, acc)
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp event(seq, type, agent, data), do: %Event{seq: seq, type: type, agent: agent, data: data}
end
