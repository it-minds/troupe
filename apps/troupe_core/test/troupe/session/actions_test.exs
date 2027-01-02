defmodule Troupe.Session.ActionsTest do
  use ExUnit.Case, async: true

  alias Troupe.Protocol.Event
  alias Troupe.Session.Actions

  defp call(seq, name, data \\ %{}, agent \\ ["root"]),
    do: %Event{
      seq: seq,
      type: "tool_call_completed",
      agent: agent,
      data: Map.merge(%{"name" => name, "ok" => true}, data)
    }

  defp row(server, tool, counts),
    do:
      Map.merge(
        %{
          "server" => server,
          "tool" => tool,
          "ok" => 0,
          "failed" => 0,
          "refused" => 0,
          "stopped" => 0
        },
        counts
      )

  test "counts by server, tool and how it ended" do
    events = [
      call(1, "mcp.mail.send"),
      call(2, "mcp.mail.send", %{"ok" => false}),
      call(3, "mcp.mail.send", %{"ok" => false, "refused" => "rule"}, ["root", "0"]),
      call(4, "client.laptop.notes.search", %{"ok" => false, "closed" => "cancelled"}),
      call(5, "shell", %{"timed_out" => true}),
      %Event{seq: 6, type: "llm_response", agent: ["root"], data: %{}}
    ]

    assert Actions.rows(Actions.fold(events)) == [
             row("mail", "send", %{"ok" => 1, "failed" => 1, "refused" => 1}),
             row("laptop", "notes.search", %{"stopped" => 1}),
             row(nil, "shell", %{"failed" => 1})
           ]
  end

  test "sums what passes 100" do
    events = for n <- 1..103, do: call(n, "mcp.s.tool#{n}")
    rows = Actions.rows(Actions.fold(events))

    assert length(rows) == 101
    assert List.last(rows) == row(nil, "*", %{"ok" => 3})
  end

  test "a fold from the log equals the running count, and an event counted is not counted again" do
    events = [call(1, "read_file"), call(2, "read_file")]
    running = Enum.reduce(events, Actions.new(), &Actions.count(&2, &1))

    assert running == Actions.fold(events)

    assert Actions.rows(Enum.reduce(events, running, &Actions.count(&2, &1))) ==
             Actions.rows(running)
  end
end
