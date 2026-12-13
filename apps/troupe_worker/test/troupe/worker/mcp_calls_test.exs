defmodule Troupe.Worker.MCPCallsTest do
  @moduledoc """
  A turn's MCP tool calls go to the plane in one report when the root's turn ends: the
  calls in the order they were made, each the server, the tool, the verdict and when, and
  nothing a call carried. A turn holds a bounded number of them and the report says how
  many it left out.
  """

  use ExUnit.Case, async: false

  alias Troupe.Protocol.Event
  alias Troupe.Worker.MCPCalls
  alias Troupe.Worker.Session.Manager
  alias Troupe.Worker.Sessions

  defp call(tool, verdict, answer \\ nil) do
    %{
      server: "jira",
      tool: tool,
      verdict: verdict,
      answer: answer,
      agent: "root",
      at: ~U[2026-12-12 10:00:00.000000Z]
    }
  end

  # A collector whose sending is a function this test controls, under the default name,
  # because the gate reaches it by that name.
  defp collector(opts \\ []) do
    test = self()
    send_fn = Keyword.get(opts, :send, &send(test, {:report, &1}))
    start_supervised!({MCPCalls, [send: send_fn, max_calls: Keyword.get(opts, :max_calls, 500)]})
  end

  test "three calls with three verdicts are one report at the turn's end, in order, without arguments" do
    collector()

    MCPCalls.record("s-1", call("create_issue", "allowed"))
    MCPCalls.record("s-1", call("comment", "asked", "allow"))
    MCPCalls.record("s-1", call("delete_issue", "refused"))
    MCPCalls.record("s-2", call("page", "allowed"))

    MCPCalls.turn_ended("s-1")

    assert_receive {:report, %{"type" => "session.mcp_calls", "session_id" => "s-1", "calls" => calls} = report}

    assert [
             %{"server" => "jira", "tool" => "create_issue", "verdict" => "allowed", "agent" => "root"} = first,
             %{"tool" => "comment", "verdict" => "asked", "answer" => "allow"},
             %{"tool" => "delete_issue", "verdict" => "refused"} = last
           ] = calls

    assert first["at"] == "2026-12-12T10:00:00.000000Z"
    refute Map.has_key?(first, "answer")
    refute Map.has_key?(last, "answer")
    refute Map.has_key?(report, "truncated")
    refute inspect(report) =~ "arguments"

    # The other session's turn is still open, and the reported one is empty again.
    assert %{"s-2" => %{count: 1}} = MCPCalls.info()
    refute Map.has_key?(MCPCalls.info(), "s-1")
  end

  test "a turn that called nothing sends no report, and the next turn starts empty" do
    collector()

    MCPCalls.turn_ended("s-quiet")
    refute_receive {:report, _report}, 50

    MCPCalls.record("s-1", call("create_issue", "allowed"))
    MCPCalls.turn_ended("s-1")
    assert_receive {:report, %{"calls" => [_one]}}

    MCPCalls.turn_ended("s-1")
    refute_receive {:report, _report}, 50
  end

  test "a turn holds at most the bound, and the report says how many calls it left out" do
    collector(max_calls: 3)

    for n <- 1..5, do: MCPCalls.record("s-1", call("tool_#{n}", "allowed"))
    MCPCalls.turn_ended("s-1")

    assert_receive {:report, %{"calls" => calls, "truncated" => 2}}
    assert Enum.map(calls, & &1["tool"]) == ["tool_1", "tool_2", "tool_3"]
  end

  test "with no collector running, the gate's record and the turn's end are nothing" do
    refute Process.whereis(MCPCalls)
    assert MCPCalls.record("s-1", call("create_issue", "allowed")) == :ok
    assert MCPCalls.turn_ended("s-1") == :ok
  end

  test "the session's manager ends the turn when the root's turn_ended is logged, a subagent's not" do
    start_supervised!(Sessions)
    collector()
    test = self()

    opts = [session_id: "s-managed", report: &send(test, {:lifecycle, &1})]
    manager = start_supervised!({Manager, opts})
    :sys.replace_state(manager, &%{&1 | status: :active})

    MCPCalls.record("s-managed", call("create_issue", "allowed"))

    send(manager, {:troupe_event, "s-managed", %Event{seq: 1, type: "turn_ended", agent: ["root", "helper"], data: %{}}})
    :sys.get_state(manager)
    refute_receive {:report, _report}, 50

    send(manager, {:troupe_event, "s-managed", %Event{seq: 2, type: "turn_ended", agent: ["root"], data: %{}}})
    :sys.get_state(manager)
    assert_receive {:report, %{"session_id" => "s-managed", "calls" => [%{"tool" => "create_issue"}]}}
  end
end
