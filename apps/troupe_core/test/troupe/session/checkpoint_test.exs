defmodule Troupe.Session.CheckpointTest do
  @moduledoc """
  The checkpoint's contract (#1181): the facts a `checkpoint` carries, then the events after
  its `through`, fold to what the whole log folds to; and the facts are the fold of the log
  up to `through`. Held over generated logs, with checkpoints written where the session's
  writer would write them, and over the recorded logs in `test/fixtures/checkpoints/`.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Troupe.Protocol.Event
  alias Troupe.Session.Checkpoint
  alias Troupe.Sessions.Fork

  @recorded Path.expand(Path.join([File.cwd!(), "..", "..", "test", "fixtures", "checkpoints"]))

  @agents [
    ["root"],
    ["root"],
    ["root"],
    ["root", "general#1"],
    ["root", "general#2"],
    ["root", "general#1", "explore#1"]
  ]
  @calls ["c1", "c2", "c3", "c4"]
  @tools ["read_file", "shell", "mcp.jira.search_issues", "pick_colour", "skill"]

  # A step of a session, and a number to pick its details by.
  @ops [
    :input,
    :llm,
    :llm,
    :tool,
    :approval,
    :decide,
    :question,
    :answer,
    :todo,
    :goal,
    :clear_goal,
    :delegate,
    :child_done,
    :compact,
    :compact,
    :rest,
    :rest,
    :cancel,
    :scratch,
    :warning,
    :error,
    :visibility,
    :lifespan,
    :loop,
    :taint,
    :switch,
    :done,
    :woken,
    :restarted
  ]

  property "the facts from any checkpoint plus the tail are the facts of the whole log" do
    check all(
            steps <- list_of(tuple({member_of(@ops), integer(0..1_000)}), max_length: 120),
            max_runs: 300
          ) do
      log = steps |> render() |> with_checkpoints()
      whole = log |> Checkpoint.fold_all() |> Checkpoint.facts()

      for checkpoint <- Enum.filter(log, &(&1.type == "checkpoint")) do
        assert_from(log, checkpoint, whole)
      end
    end
  end

  test "a log compacted and rested has its checkpoints, and they hold" do
    steps = [
      {:input, 0},
      {:llm, 1},
      {:approval, 2},
      {:compact, 3},
      {:rest, 4},
      {:input, 5},
      {:compact, 6},
      {:rest, 7}
    ]

    log = steps |> render() |> with_checkpoints()

    assert [first, second] = Enum.filter(log, &(&1.type == "checkpoint"))
    assert second.data["previous"] == first.seq
    whole = log |> Checkpoint.fold_all() |> Checkpoint.facts()
    assert_from(log, first, whole)
    assert_from(log, second, whole)
  end

  test "the facts say how long the session lasts once its log has said, and follow a change" do
    created = %Event{
      type: "session_created",
      seq: 1,
      agent: ["root"],
      data: %{"profile" => "build", "lifespan" => "throwaway"}
    }

    changed = %Event{
      type: "session_lifespan_changed",
      seq: 2,
      agent: ["root"],
      data: %{"from" => "throwaway", "to" => "normal", "actor" => "user:a"}
    }

    assert Checkpoint.fold_all([created]) |> Checkpoint.facts() |> Map.get("lifespan") == "throwaway"
    assert Checkpoint.fold_all([created, changed]) |> Checkpoint.facts() |> Map.get("lifespan") == "normal"

    before = %{created | data: %{"profile" => "build"}}
    refute Checkpoint.fold_all([before]) |> Checkpoint.facts() |> Map.has_key?("lifespan")
  end

  test "the facts count the model calls and the money of the root's ended turns" do
    log =
      [{:input, 0}, {:rest, 4}, {:input, 1}, {:cancel, 6}, {:input, 2}, {:rest, 7}]
      |> render()
      |> with_checkpoints()

    facts = log |> Checkpoint.fold_all() |> Checkpoint.facts()
    # 2 + 1 + 2 calls; 400 + 100 + 200 micro-dollars; a subagent's own cancel counts nothing.
    assert {facts["calls"], facts["turns_cost_micros"]} == {5, 700}

    child = ev("cancelled", ["root", "general#1"], %{"turn" => turn_spend(1)})
    assert (log ++ [%{child | seq: 99}]) |> Checkpoint.fold_all() |> Checkpoint.facts() == facts
  end

  test "a checkpoint written before calls were counted starts them from 0" do
    old = Checkpoint.data(Checkpoint.new())
    old = %{old | "facts" => Map.drop(old["facts"], ["calls", "turns_cost_micros"])}
    checkpoint = %Event{type: "checkpoint", agent: ["root"], seq: 1, data: old}

    {:ok, start} = Checkpoint.from_checkpoint(checkpoint)
    tail = [%{events(:rest, 4, nil, nil) | seq: 2}]
    facts = tail |> Checkpoint.fold_all(start) |> Checkpoint.facts()
    assert {facts["calls"], facts["turns_cost_micros"], facts["turns"]} == {2, 400, 1}
  end

  test "a delegation still running says when it began" do
    started = %{
      ev("delegation_started", ["root"], %{
        "call_id" => "c1",
        "agent" => "general",
        "child_path" => ["root", "general#1"],
        "wait" => false
      })
      | seq: 3,
        ts: "2026-11-23T10:00:03Z"
    }

    facts = [started] |> Checkpoint.fold_all() |> Checkpoint.facts()
    assert [%{"ts" => "2026-11-23T10:00:03Z", "seq" => 3}] = facts["running"]
  end

  test "a checkpoint carries the time of the compaction it follows, beside its own" do
    log = [{:input, 0}, {:compact, 1}, {:input, 2}, {:rest, 3}] |> render() |> with_checkpoints()

    [compacted] = Enum.filter(log, &(&1.type == "compacted"))
    [checkpoint] = Enum.filter(log, &(&1.type == "checkpoint"))
    assert checkpoint.data["compacted_at"] == compacted.ts
    assert checkpoint.ts != compacted.ts
  end

  test "one written before it carried that is read as it is, and the next carries its own" do
    [old | _] = "manual" |> recorded() |> Enum.filter(&(&1.type == "checkpoint"))
    old = %{old | data: Map.delete(old.data, "compacted_at")}
    assert {:ok, start} = Checkpoint.from_checkpoint(old)
    refute Map.has_key?(Checkpoint.data(start), "compacted_at")

    through = old.data["through"]
    compacted = disk(%{ev("compacted", ["root"], %{"summary" => "again"}) | seq: through + 2})
    rest = disk(%{ev("turn_ended", ["root"], %{}) | seq: through + 3})
    fold = Checkpoint.fold_all([old, compacted, rest], start)

    assert Checkpoint.owed?(fold)
    assert Checkpoint.data(fold)["compacted_at"] == compacted.ts
    assert {:ok, again} = Checkpoint.from_checkpoint(%Event{old | data: Checkpoint.data(fold)})
    assert Checkpoint.data(again)["compacted_at"] == compacted.ts
  end

  test "a checkpoint in a shape this build does not read is not started from" do
    event = %Event{type: "checkpoint", seq: 9, data: %{"shape" => "session/0", "through" => 8}}
    assert {:error, :unknown_shape} = Checkpoint.from_checkpoint(event)
  end

  describe "the session's calls" do
    test "a log with no call counts no tool and no skill" do
      facts = [] |> render() |> Checkpoint.fold_all() |> Checkpoint.facts()
      assert {facts["tools"], facts["skills"]} == {%{}, %{}}
    end

    test "each tool by the name it was called by, every agent's, with how many failed" do
      facts =
        fold_calls([
          call(["root"], "c1", "read_file", %{"ok" => true}),
          call(["root"], "c2", "read_file", %{"ok" => false}),
          call(["root"], "c3", "mcp.jira.search_issues", %{"ok" => true}),
          # A client's own tool, offered with `tools_registered`, by the name it offered.
          call(["root"], "c4", "pick_colour", %{"ok" => true}),
          call(["root", "general#1"], "c5", "read_file", %{"ok" => true}),
          call(["root", "general#1", "explore#1"], "c6", "mcp.jira.search_issues", %{"ok" => false}),
          # A command that ran and exited non-zero is a call that ran; one its timeout
          # killed did not finish.
          call(["root"], "c7", "shell", %{"ok" => true, "exit_status" => 1}),
          call(["root"], "c8", "shell", %{"ok" => true, "timed_out" => true})
        ])

      assert facts["tools"] == %{
               "read_file" => %{"calls" => 3, "failed" => 1},
               "mcp.jira.search_issues" => %{"calls" => 2, "failed" => 1},
               "pick_colour" => %{"calls" => 1, "failed" => 0},
               "shell" => %{"calls" => 2, "failed" => 1}
             }

      assert facts["skills"] == %{}
    end

    test "a call the harness closed is a call and no failure, and one run again counts once" do
      facts =
        fold_calls([
          ev("tool_call_started", ["root"], %{"call_id" => "c1", "name" => "shell"}),
          ev("agent_restarted", ["root"], %{"interrupted" => true, "incomplete_calls" => ["c1"]}),
          ev("tool_call_completed", ["root"], %{
            "call_id" => "c1",
            "name" => "shell",
            "ok" => false,
            "closed" => "interrupted"
          }),
          ev("tool_call_started", ["root"], %{"call_id" => "c2", "name" => "read_file"}),
          ev("agent_restarted", ["root"], %{"interrupted" => false, "incomplete_calls" => ["c2"]}),
          call(["root"], "c2", "read_file", %{"ok" => true}),
          call(["root"], "c3", "read_file", %{"ok" => false, "closed" => "cancelled"})
        ])

      assert facts["tools"] == %{
               "shell" => %{"calls" => 1, "failed" => 0},
               "read_file" => %{"calls" => 2, "failed" => 0}
             }
    end

    test "a skill read twice counts 2, and a name the skill tool could not read counts none" do
      facts =
        fold_calls([
          call(["root"], "c1", "skill", %{"ok" => true, "skill" => "deploy"}),
          call(["root", "general#1"], "c2", "skill", %{"ok" => true, "skill" => "deploy"}),
          call(["root"], "c3", "skill", %{"ok" => true, "skill" => "release-notes"}),
          call(["root"], "c4", "skill", %{"ok" => false})
        ])

      assert facts["skills"] == %{"deploy" => 2, "release-notes" => 1}
      assert facts["tools"] == %{"skill" => %{"calls" => 4, "failed" => 1}}
    end

    test "a checkpoint of the shape before the counts is not started from, and the log is" do
      old = Checkpoint.data(Checkpoint.new())

      old = %{
        old
        | "shape" => "session/1",
          "facts" => Map.drop(old["facts"], ["tools", "skills"])
      }

      log =
        [{:input, 0}, {:tool, 1}, {:tool, 2}, {:rest, 3}]
        |> render()
        |> Enum.with_index(1)
        |> Enum.map(fn {event, seq} -> %{event | seq: seq} end)

      at = length(log) + 1
      checkpoint = %Event{type: "checkpoint", agent: ["root"], seq: at, data: %{old | "through" => at - 1}}
      tail = [%{events(:input, 4, nil, nil) |> hd() | seq: at + 1}]

      assert {:error, :unknown_shape} = Checkpoint.from_checkpoint(checkpoint)

      facts = Checkpoint.fold_all(log ++ [checkpoint] ++ tail) |> Checkpoint.facts()
      assert facts["tools"] == %{"shell" => %{"calls" => 1, "failed" => 0}, "mcp.jira.search_issues" => %{"calls" => 1, "failed" => 0}}
    end
  end

  describe "a recorded log" do
    for name <- ["manual", "threshold", "overflow", "background_approval", "calls"] do
      test "#{name}: from each checkpoint plus the tail is the whole, and each is the fold at through" do
        log = recorded(unquote(name))
        checkpoints = Enum.filter(log, &(&1.type == "checkpoint"))
        assert checkpoints != [], "the recording has its checkpoints in place"

        whole = log |> Checkpoint.fold_all() |> Checkpoint.facts()
        Enum.each(checkpoints, &assert_from(log, &1, whole))
      end
    end

    test "background_approval: the approval its child holds open is in the checkpoint" do
      [checkpoint | _] =
        "background_approval" |> recorded() |> Enum.filter(&(&1.type == "checkpoint"))

      assert [%{"agent" => [_root, _child]}] = checkpoint.data["facts"]["open_approvals"]
      assert [%{"wait" => false}] = checkpoint.data["facts"]["running"]
    end
  end

  describe "a fork" do
    test "moves what a carried checkpoint names with the rest, so it holds in the child" do
      parent = recorded("background_approval")
      {:ok, %{events: child}} = Fork.chain("s-parent", parent)
      child = Enum.map(child, &json/1)

      [before] = Enum.filter(parent, &(&1.type == "checkpoint"))
      [carried] = Enum.filter(child, &(&1.type == "checkpoint"))
      assert carried.data["through"] == before.data["through"] + 1
      assert carried.data["compacted"] == before.data["compacted"] + 1
      [approval] = carried.data["facts"]["open_approvals"]
      assert Enum.find(child, &(&1.seq == approval["seq"])).type == "approval_requested"

      whole = child |> Checkpoint.fold_all() |> Checkpoint.facts()
      assert_from(child, carried, whole)
    end

    test "moves the event a repair skipped" do
      parent = [
        sealed(1, "agent_started", %{"profile" => "build"}),
        sealed(2, "user_input", %{"text" => "unreadable"}),
        sealed(3, "log_repaired", %{"event" => 2, "by" => "user:a"})
      ]

      {:ok, %{events: [_forked | child]}} = Fork.chain("s-parent", parent)
      repaired = List.last(child)
      assert repaired.data["event"] == 3
      assert Enum.find(child, &(&1.seq == 3)).type == "user_input"
    end
  end

  defp sealed(seq, type, data), do: %Event{type: type, agent: ["root"], seq: seq, data: data}

  # One call, started and ended by `agent`, what it ended with in `done`.
  defp call(agent, id, name, done),
    do: [
      ev("tool_call_started", agent, %{"call_id" => id, "name" => name}),
      ev("tool_call_completed", agent, Map.merge(%{"call_id" => id, "name" => name}, done))
    ]

  # A log of calls after a session's opening, folded from seq 1, as written and read.
  defp fold_calls(calls) do
    [] |> render() |> Kernel.++(List.flatten(calls)) |> Enum.with_index(1)
    |> Enum.map(fn {event, seq} -> disk(%{event | seq: seq}) end)
    |> Checkpoint.fold_all()
    |> Checkpoint.facts()
  end

  defp json(event), do: event |> Event.to_json() |> Jason.encode!() |> Jason.decode!() |> Event.from_json()

  defp assert_from(log, checkpoint, whole) do
    through = checkpoint.data["through"]
    at = log |> Enum.filter(&(&1.seq <= through)) |> Checkpoint.fold_all() |> Checkpoint.facts()
    assert checkpoint.data["facts"] == at, "the facts at #{through}"

    {:ok, start} = Checkpoint.from_checkpoint(checkpoint)
    tail = Enum.filter(log, &(&1.seq > through))

    assert tail |> Checkpoint.fold_all(start) |> Checkpoint.facts() == whole,
           "from #{checkpoint.seq}"
  end

  defp recorded(name) do
    [@recorded, name <> ".jsonl"]
    |> Path.join()
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&(&1 |> Jason.decode!() |> Event.from_json()))
  end

  # -- a generated session ----------------------------------------------------------

  # Where the writer writes: after a root rest that follows a compaction no checkpoint
  # covers. Through JSON, as everything a reader folds is.
  defp with_checkpoints(events) do
    {log, _fold, _seq} =
      Enum.reduce(events, {[], Checkpoint.new(), 0}, fn event, {log, fold, seq} ->
        event = disk(%{event | seq: seq + 1})
        fold = Checkpoint.fold(fold, event)

        if Checkpoint.rest?(event) and Checkpoint.owed?(fold) do
          checkpoint =
            disk(%Event{
              type: "checkpoint",
              agent: ["root"],
              seq: seq + 2,
              data: Checkpoint.data(fold)
            })

          {[checkpoint, event | log], Checkpoint.fold(fold, checkpoint), seq + 2}
        else
          {[event | log], fold, seq + 1}
        end
      end)

    Enum.reverse(log)
  end

  defp disk(event),
    do:
      %{event | ts: "2026-11-23T10:00:#{rem(event.seq, 60)}Z"}
      |> Event.to_json()
      |> Jason.encode!()
      |> Jason.decode!()
      |> Event.from_json()

  defp render(steps) do
    opening = [
      ev("agent_started", ["root"], %{"profile" => "build", "bundle_version" => "v1"}),
      ev("session_created", ["root"], %{
        "profile" => "build",
        "kind" => "team",
        "visibility" => "team",
        "workspace" => "/w"
      })
    ]

    opening ++ Enum.flat_map(steps, &step/1)
  end

  defp step({op, n}), do: op |> events(n, pick(@agents, n), pick(@calls, n)) |> List.wrap()

  defp pick(list, n), do: Enum.at(list, rem(n, length(list)))

  defp ev(type, agent, data), do: %Event{type: type, agent: agent, data: data}

  defp turn_spend(n),
    do: %{"calls" => 1 + rem(n, 3), "cost_micros" => rem(n, 5) * 100, "unpriced" => rem(n, 2)}

  defp events(:input, n, _agent, _call),
    do: [
      ev("input_accepted", ["root"], %{"command_id" => "in-#{n}"}),
      ev("user_input", ["root"], %{"text" => "go #{n}"})
    ]

  defp events(:llm, n, agent, _call) do
    usage = %{
      "input_tokens" => n,
      "cache_read" => rem(n, 7),
      "cache_write" => rem(n, 3),
      "output_tokens" => rem(n, 50)
    }

    gateway = if rem(n, 4) == 0, do: %{}, else: %{"cost_micros" => n * 10}

    [
      ev("llm_request", agent, %{"model" => "m"}),
      ev("llm_response", agent, %{"usage" => usage, "gateway" => gateway})
    ]
  end

  # A built-in, a command, an MCP server's, a client's own and a skill read, some failing,
  # some closed by the harness.
  defp events(:tool, n, agent, call) do
    name = pick(@tools, n)
    done = %{"call_id" => call, "name" => name, "ok" => rem(n, 5) != 0}

    done =
      cond do
        rem(n, 11) == 0 -> Map.merge(done, %{"ok" => false, "closed" => "interrupted"})
        name == "shell" and rem(n, 7) == 0 -> Map.put(done, "timed_out", true)
        name == "skill" and done["ok"] -> Map.put(done, "skill", pick(["deploy", "review"], div(n, 5)))
        true -> done
      end

    [
      ev("tool_call_started", agent, %{"call_id" => call, "name" => name}),
      ev("tool_call_completed", agent, done)
    ]
  end

  defp events(:approval, n, agent, call),
    do:
      ev("approval_requested", agent, %{
        "call_id" => call,
        "tool" => "shell",
        "args" => %{"command" => "ls #{n}"}
      })

  defp events(:decide, _n, agent, call),
    do: ev("approval_decided", agent, %{"call_id" => call, "decision" => "allow"})

  defp events(:question, n, agent, call),
    do:
      ev("question_asked", agent, %{
        "call_id" => "q-" <> call,
        "question" => "which #{n}?",
        "options" => []
      })

  defp events(:answer, n, _agent, call) do
    type = pick(["question_answered", "budget_ask_answered", "tool_failures_ask_answered"], n)
    ev(type, ["root"], %{"call_id" => "q-" <> call, "text" => "this"})
  end

  defp events(:todo, n, _agent, _call),
    do:
      ev("todo_updated", ["root"], %{
        "items" => [%{"id" => "t#{n}", "content" => "step #{n}", "status" => "in_progress"}]
      })

  defp events(:goal, n, _agent, _call), do: ev("goal_set", ["root"], %{"text" => "reach #{n}"})
  defp events(:clear_goal, _n, _agent, _call), do: ev("goal_cleared", ["root"], %{})

  defp events(:delegate, n, _agent, call) do
    child = pick([["root", "general#1"], ["root", "general#2"]], n)

    [
      ev("delegation_started", ["root"], %{
        "call_id" => call,
        "agent" => "general",
        "child_path" => child,
        "task" => "look",
        "wait" => rem(n, 2) == 0
      }),
      ev("agent_started", child, %{"profile" => "general"})
    ]
  end

  defp events(:child_done, n, _agent, call) do
    child = pick([["root", "general#1"], ["root", "general#2"]], n)

    [
      ev("agent_done", child, %{"reason" => "finished"}),
      ev("tool_call_completed", ["root"], %{"call_id" => call, "ok" => true})
    ]
  end

  defp events(:compact, n, _agent, _call) do
    usage = %{"input_tokens" => n, "output_tokens" => 3}

    ev("compacted", ["root"], %{
      "summary" => "summary #{n}",
      "reason" => "threshold",
      "usage" => usage,
      "gateway" => %{"cost_micros" => 5}
    })
  end

  defp events(:rest, n, _agent, _call),
    do: ev("turn_ended", ["root"], %{"turn" => turn_spend(n)})

  defp events(:cancel, n, agent, _call),
    do: ev("cancelled", agent, %{"turn" => turn_spend(n)})

  defp events(:scratch, n, _agent, _call),
    do:
      ev("scratch_updated", ["root"], %{
        "name" => pick(["plan.md", "notes.md"], n),
        "version" => n,
        "kind" => "markdown"
      })

  defp events(:warning, n, _agent, _call),
    do:
      ev("budget_warning", ["root"], %{
        "dimension" => pick(["turns", "input", "wall", "context"], n),
        "limit" => n
      })

  defp events(:error, n, agent, _call), do: ev("llm_error", agent, %{"reason" => "failed #{n}"})

  defp events(:visibility, n, _agent, _call),
    do:
      ev("session_visibility_changed", ["root"], %{"visibility" => pick(["team", "private"], n)})

  defp events(:lifespan, n, _agent, _call),
    do:
      ev("session_lifespan_changed", ["root"], %{
        "to" => pick(["throwaway", "normal", "persistent"], n),
        "actor" => "user:a"
      })

  defp events(:loop, n, _agent, _call) do
    id = "loop-#{rem(n, 2)}"

    pick(
      [
        ev("loop_started", ["root"], %{"loop_id" => id, "goal" => "g", "max_iterations" => 5}),
        ev("loop_iteration_started", ["root"], %{"loop_id" => id, "iteration" => rem(n, 5)}),
        ev("loop_iteration_finished", ["root"], %{
          "loop_id" => id,
          "iteration" => rem(n, 5),
          "outcome" => "continue"
        }),
        ev("loop_stopped", ["root"], %{
          "loop_id" => id,
          "reason" => "requested",
          "iterations" => 2
        })
      ],
      n
    )
  end

  defp events(:taint, n, _agent, _call),
    do:
      ev("session_tainted", ["root"], %{
        "kind" => "personal_connector",
        "tools" => ["t#{n}"],
        "actor" => "user:a"
      })

  defp events(:switch, n, agent, _call),
    do: ev("profile_switched", agent, %{"from" => "build", "to" => pick(["plan", "build"], n)})

  defp events(:done, n, agent, _call),
    do:
      ev("agent_done", agent, %{
        "reason" => pick(["finished", "budget_exhausted"], n),
        "limit" => "max_turns"
      })

  defp events(:woken, _n, agent, _call), do: ev("agent_woken", agent, %{"from" => "finished"})

  defp events(:restarted, n, _agent, _call),
    do:
      ev("agent_restarted", ["root"], %{"interrupted" => rem(n, 2) == 0, "replayed_events" => n})
end
