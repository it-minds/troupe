defmodule Troupe.RemoteTranslateTest do
  @moduledoc """
  The worker's events, as PROTOCOL.md §4 spells them, become the local events the
  TUI folds. Pure: no fake, no socket — the shapes are the ones the live worker
  sends (Decision 98).
  """

  use ExUnit.Case, async: true

  alias Troupe.Remote.Translate
  alias Troupe.UI.TUI.Model

  @moduletag :remote

  defp durable(type, data, extra \\ %{}) do
    Map.merge(
      %{
        "seq" => 7,
        "prev_hash" => "sha256:abc",
        "ts" => "2026-09-19T15:39:27.000Z",
        "actor" => %{"kind" => "user", "subject" => "idp|martin", "display_name" => "Martin"},
        "agent" => ["root"],
        "type" => type,
        "v" => 1,
        "data" => data
      },
      extra
    )
  end

  defp translate(event) do
    {events, _memory} =
      Translate.durable("s-1", event, Translate.remember(Translate.memory(), "root"))

    events
  end

  # After a budget stop the harness drops what is sent and writes `input_after_done`; only a
  # root that finished is woken, with `agent_woken` (troupe #987).
  defp translate_all(events) do
    {out, _memory} =
      Enum.reduce(events, {[], Translate.remember(Translate.memory(), "root")}, fn e, {acc, m} ->
        {events, m} = Translate.durable("s-1", e, m)
        {acc ++ events, m}
      end)

    out
  end

  defp notes(events), do: for(%{type: :remote_note, data: %{text: t}} <- events, do: t)

  describe "input after the agent is done" do
    test "a message after a budget stop was not taken, with the limit, and the window learns why" do
      events =
        translate_all([
          durable("budget_warning", %{
            "dimension" => "wall",
            "used" => 1_440_000,
            "limit" => 1_800_000,
            "fraction" => 0.8,
            "detail" => "working time 24m/30m (80%)"
          }),
          durable("agent_done", %{"reason" => "budget_exhausted", "limit" => "wall_clock"}),
          durable("budget_exhausted", %{"limit" => "wall_clock"}),
          durable("input_after_done", %{"source" => "user"})
        ])

      assert [%{data: %{why: "its 30-minute working limit is spent"}}] =
               Enum.filter(events, &(&1.type == :stopped))

      assert List.last(notes(events)) ==
               "Your message was not taken: the session had stopped " <>
                 "(its 30-minute working limit is spent). Start a new session to continue."

      refute Enum.any?(notes(events), &(&1 =~ "picked"))
    end

    test "the limit comes from budget_exhausted when the agent_done did not name it" do
      events =
        translate_all([
          durable("agent_done", %{"reason" => "budget_exhausted"}),
          durable("budget_exhausted", %{"limit" => "max_turns"})
        ])

      assert [%{data: %{why: "its budget is spent"}}, %{data: %{why: "its turn limit is spent"}}] =
               Enum.filter(events, &(&1.type == :stopped))
    end

    test "a finished agent takes input, and says it picked the conversation up when woken" do
      events =
        translate_all([
          durable("agent_done", %{"reason" => "finished"}),
          durable("agent_woken", %{"from" => "finished", "source" => "user"})
        ])

      refute Enum.any?(events, &(&1.type == :stopped))

      assert List.last(notes(events)) ==
               "the agent had finished; new input picked the conversation back up"
    end

    test "a model error leaves input open; a subagent's stop is not its window's" do
      assert [] =
               translate_all([durable("agent_done", %{"reason" => "llm_error"})])
               |> Enum.filter(&(&1.type == :stopped))

      assert [] =
               translate_all([
                 durable("agent_done", %{"reason" => "budget_exhausted"}, %{
                   "agent" => ["root", "explore#1"]
                 })
               ])
               |> Enum.filter(&(&1.type == :stopped))
    end

    test "each limit is said with its size where the session said it" do
      assert Translate.limit_words("wall_clock", %{"wall" => 7_200_000}) ==
               "its 2-hour working limit"

      assert Translate.limit_words("max_turns", %{"turns" => 40}) == "its 40-turn limit"

      assert Translate.limit_words("max_input_tokens", %{"input" => 6_000_000}) ==
               "its 6M input-token limit"

      assert Translate.limit_words("max_output_tokens", %{"output" => 1_500_000}) ==
               "its 1.5M output-token limit"

      assert Translate.limit_words(nil, %{}) == "its budget"
    end
  end

  # A file the agent made for the person (root issue #765): where it is on this machine, or
  # on a pod the path and the command that saves it here. A headless run prints the line.
  test "a file_ready is a line with where the file is, or how to save it from a pod" do
    local = %{
      "path" => "out/q3.md",
      "size" => 5,
      "hash" => "sha256:ab",
      "local_path" => "/home/ada/repo/out/q3.md"
    }

    assert [%{type: :remote_note, data: %{text: "file ready: /home/ada/repo/out/q3.md"}}] =
             translate(durable("file_ready", local))

    pod = Map.delete(local, "local_path")

    assert [%{type: :remote_note, data: %{text: text}}] = translate(durable("file_ready", pod))

    assert text ==
             "file ready in the session's workspace: out/q3.md; /save out/q3.md saves it on this machine"
  end

  # `troupe run build …` printed `spawned /root`: the session's own agent is `root` on the
  # wire, and its window is named for the profile it was started with, as the window the
  # worker opens before any event is.
  test "the root window is named for the session's profile, when the client knows it" do
    event = durable("user_input", %{"source" => "user", "text" => "hi"})

    {[spawned, _input], _memory} =
      Translate.durable("s-1", event, Translate.memory(:shared, "build"))

    assert {spawned.type, spawned.agent_path, spawned.data.name} ==
             {:branch_spawned, "root", "build"}

    {[spawned, _input], _memory} = Translate.durable("s-1", event, Translate.memory(:remote))
    assert spawned.data.name == "root"

    branch = durable("user_input", %{"text" => "hi"}, %{"agent" => ["code-3"]})

    {[spawned, _input], _memory} =
      Translate.durable("s-1", branch, Translate.memory(:shared, "build"))

    assert spawned.data.name == "code"
  end

  # A fork's seq 1 names no agent. Now that a subscription starts at the first event, it
  # arrives, and must not open a window of its own beside the session's `root`.
  test "a fork's opening event belongs to the root window, not a second one" do
    event = Map.delete(durable("session_forked", %{"reason" => "branch"}), "agent")

    {events, memory} = Translate.durable("s-1", event, Translate.memory())

    assert [%{agent_path: "root", type: :branch_spawned}] =
             Enum.filter(events, &(&1.type == :branch_spawned))

    assert MapSet.member?(memory.agents, "root")
    refute MapSet.member?(memory.agents, "session-1")
  end

  test "an agent path arrives as a list and becomes this client's spelling" do
    [event] = translate(durable("user_input", %{"source" => "user", "text" => "hello"}))
    assert event.agent_path == "root"

    [child] =
      translate(durable("llm_request", %{"model" => "m"}, %{"agent" => ["root", "explore#1"]}))

    assert child.agent_path == "root/explore#1"
    assert Translate.root_of(%{"agent" => ["root", "explore#1"]}) == "root"
  end

  test "input events: user_input, input_queued and input_accepted" do
    [input] = translate(durable("user_input", %{"source" => "user", "text" => "fix it"}))
    assert input.type == :input
    assert input.data.content == "fix it"
    assert input.data.actor == "Martin"
    assert input.seq == 7

    [queued] =
      translate(
        durable("input_queued", %{"command_id" => "cmd_1", "author" => "m", "text" => "later"})
      )

    assert queued.type == :input
    assert queued.data.command_id == "cmd_1"

    [accepted] = translate(durable("input_accepted", %{"command_id" => "cmd_1", "author" => "m"}))
    assert accepted.type == :input_accepted
    assert accepted.data.command_id == "cmd_1"
    assert Translate.command_id(durable("input_accepted", %{"command_id" => "cmd_1"})) == "cmd_1"
  end

  # Issue #181: every copy of a line names the send's command id, and the window draws the
  # line once, from whichever copy it sees first.
  test "a line is drawn once, however many of its copies arrive" do
    queued =
      durable("input_queued", %{"command_id" => "cmd_1", "author" => "m", "text" => "and this"})

    accepted = durable("input_accepted", %{"command_id" => "cmd_1", "author" => "m"})

    taken =
      durable("user_input", %{"source" => "user", "text" => "and this", "command_id" => "cmd_1"})

    optimistic =
      Troupe.Event.transient("s-1", "root", :input, %{
        content: "and this",
        source: :user,
        command_id: "cmd_1",
        optimistic: true
      })

    mid_turn = Enum.flat_map([queued, accepted, taken], &translate/1)
    idle = Enum.flat_map([accepted, taken], &translate/1)

    # Typed here, at a working agent and at an idle one.
    assert %{transcript: [{:user, "and this"}]} = folded([optimistic | mid_turn])
    assert %{transcript: [{:user, "and this"}]} = folded([optimistic | idle])
    # Typed elsewhere, or rebuilt from the journal, which never has the optimistic copy.
    assert %{transcript: [{:user, "and this"}], drawn_inputs: drawn} = folded(mid_turn)
    # The `user_input` is the last copy, and the window forgets the id with it.
    assert drawn == %{}

    # Two lines that say the same thing are two lines, and a log written before the id was
    # on `user_input` draws each of its lines.
    again = durable("user_input", %{"source" => "user", "text" => "again"})

    assert %{transcript: [{:user, "again"}, {:user, "again"}]} =
             folded(translate(again) ++ translate(again))

    # A copy that says something else is drawn too: a task edit sent mid-turn is queued as
    # the edit and taken as the note the agent makes of it.
    edit = durable("input_queued", %{"command_id" => "cmd_2", "author" => "m", "text" => "%Edit{}"})

    note =
      durable("user_input", %{
        "source" => "tui_todo_edit",
        "text" => "added a task",
        "command_id" => "cmd_2"
      })

    assert %{transcript: [{:user, "%Edit{}"}, {:user, "added a task"}], drawn_inputs: drawn} =
             folded(translate(edit) ++ translate(note))

    assert drawn == %{}
  end

  test "llm_response carries the whole message; its text and tool uses are kept" do
    data = %{
      "message" => %{
        "role" => "assistant",
        "content" => [
          %{"type" => "text", "text" => "Hello."},
          %{
            "type" => "tool_use",
            "id" => "call_1",
            "name" => "read_file",
            "input" => %{"path" => "a"}
          }
        ]
      },
      "usage" => %{"input_tokens" => 12, "output_tokens" => 3},
      "stop_reason" => "tool_use",
      "model" => "code-default"
    }

    [message] = translate(durable("llm_response", data))
    assert message.type == :assistant_message

    # the tool use is not in the message: `tool_call_started` is what draws it
    assert [%{type: :text, text: "Hello."}] = message.data.content

    assert message.data.usage.input == 12
    assert message.data.usage.output == 3
    assert message.data.model == "code-default"
  end

  test "llm_response keeps its reasoning blocks for a replay to draw, but not a redacted or empty one (#659)" do
    data = %{
      "message" => %{
        "role" => "assistant",
        "content" => [
          %{"type" => "reasoning", "provider" => "openai", "text" => "look first"},
          %{"type" => "reasoning", "provider" => "anthropic", "text" => "", "redacted" => true},
          %{"type" => "reasoning", "provider" => "openai", "text" => "  "},
          %{"type" => "text", "text" => "Hello."}
        ]
      }
    }

    [message] = translate(durable("llm_response", data))

    assert [%{type: :reasoning, text: "look first"}, %{type: :text, text: "Hello."}] =
             message.data.content

    assert Troupe.Client.Message.text(message.data.content) == "Hello."
    assert Troupe.Client.Message.reasoning(message.data.content) == "look first"
  end

  test "tool calls, approvals and todos in the worker's spelling" do
    [started] =
      translate(
        durable("tool_call_started", %{
          "call_id" => "c1",
          "name" => "shell",
          "args" => %{"cmd" => "ls"}
        })
      )

    assert started.type == :tool_started
    assert started.data == %{call_id: "c1", name: "shell", input: %{"cmd" => "ls"}}

    [completed] =
      translate(
        durable("tool_call_completed", %{
          "call_id" => "c1",
          "name" => "shell",
          "ok" => true,
          "content" => "a\nb"
        })
      )

    assert completed.type == :tool_call_completed
    assert completed.data.ok
    assert completed.data.content == "a\nb"

    [asked] =
      translate(
        durable("approval_requested", %{
          "call_id" => "c2",
          "tool" => "shell",
          "args" => %{},
          "agent_path" => ["root"]
        })
      )

    assert asked.type == :approval_requested
    assert asked.data.name == "shell"

    [decided] =
      translate(
        durable("approval_decided", %{
          "call_id" => "c2",
          "tool" => "shell",
          "decision" => "allow",
          "actor" => "m"
        })
      )

    assert decided.type == :approval_answered
    assert decided.data.decision == :allow

    [todos] =
      translate(
        durable("todo_updated", %{
          "items" => [%{"id" => "t1", "content" => "write tests", "status" => "in_progress"}],
          "source" => "model"
        })
      )

    assert todos.type == :todo_updated
    assert [%{text: "write tests", status: :in_progress, id: "t1"}] = todos.data.items
  end

  # A child in the background (root Decision 853): its delegation says so, its stop says who
  # stopped it, and its end handed to its parent is a line rather than the person's words.
  test "a child in the background, its stop and its end handed to its parent are lines" do
    started = %{
      "call_id" => "c1",
      "agent" => "general",
      "child_path" => ["root", "general#1"],
      "task" => "Goal: count",
      "wait" => false
    }

    assert [%{type: :remote_note, data: %{text: "delegated to root/general#1, in the background"}}] =
             translate(durable("delegation_started", started))

    stopped = %{
      "reason" => "stopped",
      "by" => ["root"],
      "summary" => "It was stopped by its parent"
    }

    assert [
             %{type: :remote_note, data: %{text: "stopped by its parent"}},
             %{type: :agent_state, data: %{to: :done, reason: "stopped"}}
           ] = translate(durable("agent_done", stopped, %{"agent" => ["root", "general#1"]}))

    handed = %{
      "source" => "subagent",
      "text" => "[You stopped root/general#1 before it finished. What it had done:]",
      "child_path" => ["root", "general#1"],
      "ended" => "stopped"
    }

    assert [%{type: :remote_note, data: %{text: text}}] = translate(durable("user_input", handed))

    assert text ==
             "root/general#1, in the background: stopped by its parent; its end reached its parent"
  end

  test "lifecycle events become state and notes" do
    assert [%{type: :agent_state, data: %{to: :thinking}}] =
             translate(durable("llm_request", %{"model" => "m"}))

    # The note first: a headless run ends at the state.
    assert [
             %{type: :remote_note, data: %{text: "done: all green"}},
             %{type: :agent_state, data: %{to: :done, reason: "finished"}}
           ] =
             translate(durable("agent_done", %{"reason" => "finished", "summary" => "all green"}))

    # A finish in parts is said from its report (troupe #968): the summary beside it ends its
    # changed line on the read_branch call that reads the diff, which a person cannot make.
    report = %{
      "summary" => "add.py adds now",
      "ran" => "none",
      "passed" => "none",
      "unverified" => "none",
      "needs" => "none",
      "changed" => %{
        "files" => [%{"path" => "add.py", "added" => 2, "removed" => 0, "whole" => true}],
        "added" => 2,
        "removed" => 0,
        "commands" => 1,
        "session_id" => "s-branch",
        "agent" => ["root"]
      }
    }

    summary =
      "add.py adds now\n\nchanged: 1 file, +2 -0; the full diff: " <>
        ~s[read_branch(session_id: "s-branch", diff: true)\n  add.py +2 -0 (written whole)]

    assert [%{type: :remote_note, data: %{text: finished}}, %{type: :agent_state}] =
             translate(
               durable("agent_done", %{
                 "reason" => "finished",
                 "summary" => summary,
                 "report" => report
               })
             )

    assert finished ==
             Enum.join(
               [
                 "done: add.py adds now",
                 "",
                 "changed: 1 file, +2 -0",
                 "  add.py +2 -0 (written whole)",
                 "  not counted: what its 1 command changed",
                 "ran: none",
                 "passed: none",
                 "unverified: none",
                 "needs: none"
               ],
               "\n"
             )

    refute finished =~ "read_branch("

    # The end of a turn, from the log: the same `idle` the live `agent_state` says, with the
    # durable event's `seq`, which is how a reader tells the two apart.
    assert [%{type: :agent_state, data: %{to: :idle} = idle, seq: 7}] =
             translate(durable("turn_ended", %{}))

    refute Map.has_key?(idle, :reason)

    # One the harness stopped says why (troupe-remote Decision 687).
    assert [%{type: :agent_state, data: %{to: :idle, reason: "tool_failures"}}] =
             translate(durable("turn_ended", %{"reason" => "tool_failures"}))

    # And one whose agent kept crashing says what it raised (Decision 727).
    crashed = %{"reason" => "agent_failed", "detail" => "** (RuntimeError) boom"}

    assert [
             %{
               type: :agent_state,
               data: %{to: :idle, reason: "agent_failed", detail: "** (RuntimeError) boom"}
             }
           ] = translate(durable("turn_ended", crashed))

    assert [
             %{type: :cancelled},
             %{type: :agent_state, data: %{to: :idle, reason: "cancelled"}}
           ] = translate(durable("cancelled", %{}))

    # Said in the reader's words: a session wakes and goes to sleep on the platform, and the
    # pod it was placed on is not theirs to know.
    assert [
             %{type: :remote_note, data: %{text: "session woke on the platform"}},
             %{type: :remote_status, data: %{state: :active}}
           ] =
             translate(durable("session_activated", %{"epoch" => 2, "pod" => "troupe-w-dev-0"}))

    assert [
             %{type: :remote_note, data: %{text: "session went to sleep"}},
             %{type: :remote_status, data: %{state: :dormant}}
           ] =
             translate(durable("session_dormant", %{"last_seq" => 40}))

    assert [
             %{
               type: :remote_note,
               data: %{text: "the agent had finished; new input picked the conversation back up"}
             },
             %{type: :agent_state, data: %{to: :thinking}}
           ] =
             translate(durable("agent_woken", %{"from" => "finished", "source" => "user"}))

    assert [] = translate(durable("tool_results", %{"results" => []}))

    # A documented event, not one to render generically: `/context` shows what it says.
    loaded = %{"budget" => 16_000, "used" => 0, "searched" => [], "files" => []}
    assert [] = translate(durable("instructions_loaded", loaded))
  end

  test "ephemerals: a delta's kind decides what it is, and agent_state is the agent's word" do
    memory = Translate.memory()

    {[delta], _} =
      Translate.ephemeral(
        "s-1",
        %{
          "ephemeral" => true,
          "type" => "llm_delta",
          "agent" => ["root"],
          "data" => %{"kind" => "text", "text" => "Let me "}
        },
        memory
      )

    assert delta.type == :llm_delta
    assert delta.data == %{text: "Let me "}

    {[thinking], _} =
      Translate.ephemeral(
        "s-1",
        %{
          "ephemeral" => true,
          "type" => "llm_delta",
          "agent" => ["root"],
          "data" => %{"kind" => "reasoning", "text" => "hmm"}
        },
        memory
      )

    assert thinking.data == %{text: "hmm", reasoning: true}

    {[state], _} =
      Translate.ephemeral(
        "s-1",
        %{
          "ephemeral" => true,
          "type" => "agent_state",
          "agent" => ["root"],
          "data" => %{"state" => "acting", "profile" => "build"}
        },
        memory
      )

    assert state.type == :agent_state
    assert state.data == %{to: :acting}

    {[], _} =
      Translate.ephemeral(
        "s-1",
        %{"ephemeral" => true, "type" => "summary_diff", "agent" => ["root"], "data" => %{}},
        memory
      )
  end

  test "a question asked and answered: the menu the model draws, and what clears it" do
    [asked] =
      translate(
        durable("question_asked", %{
          "call_id" => "q1",
          "agent_path" => ["root"],
          "question" => "Which colour?",
          "options" => [
            %{"label" => "red", "description" => nil},
            %{"label" => "blue", "description" => "calm"},
            "green"
          ],
          "multiple" => true
        })
      )

    assert asked.type == :question_asked
    assert asked.data.call_id == "q1"
    assert asked.data.question == "Which colour?"
    assert asked.data.multiple == true

    assert asked.data.options == [
             %{label: "red", description: nil},
             %{label: "blue", description: "calm"},
             %{label: "green", description: nil}
           ]

    [answered] = translate(durable("question_answered", %{"call_id" => "q1", "text" => "blue"}))
    assert answered.type == :question_answered
    assert answered.data == %{call_id: "q1", text: "blue"}
  end

  test "the budget question is one item, filled in by the question it rides on, and the harness's notes are notes" do
    memory = Translate.remember(Translate.memory(), "root")

    {[started], memory} =
      Translate.durable(
        "s-1",
        durable("budget_ask_started", %{
          "call_id" => "budget-1",
          "dimension" => "turns",
          "used" => 40,
          "limit" => 40,
          "detail" => "turns 40/40 (100%)"
        }),
        memory
      )

    assert started.type == :budget_ask_started

    assert started.data == %{
             call_id: "budget-1",
             detail: "turns 40/40 (100%)",
             dimension: :turns,
             question: "",
             options: []
           }

    # The question the harness wrote beside it draws the same item again, now with its
    # words and its options (Decision 120); the window keeps one per id.
    {[filled], _memory} =
      Translate.durable(
        "s-1",
        durable("question_asked", %{
          "call_id" => "budget-1",
          "agent_path" => ["root"],
          "question" => "turns 40/40 (100%): the turn limit is a safety net.",
          "options" => [
            %{"label" => "+10 turns this run", "description" => "for the run"},
            %{"label" => "stop"}
          ],
          "multiple" => false
        }),
        memory
      )

    assert filled.type == :budget_ask_started

    assert filled.data == %{
             call_id: "budget-1",
             detail: "turns 40/40 (100%)",
             dimension: :turns,
             question: "turns 40/40 (100%): the turn limit is a safety net.",
             options: [
               %{label: "+10 turns this run", description: "for the run"},
               %{label: "stop", description: nil}
             ]
           }

    assert translate(durable("question_answered", %{"call_id" => "budget-1", "text" => "allow"})) ==
             []

    [answered] =
      translate(
        durable("budget_ask_answered", %{
          "call_id" => "budget-1",
          "decision" => "allow",
          "grant" => %{"turns" => 40}
        })
      )

    assert answered.type == :budget_ask_answered
    assert answered.data == %{call_id: "budget-1", decision: "allow"}

    # An ordinary question with an ordinary id still comes through.
    assert [%{type: :question_asked}] =
             translate(
               durable("question_asked", %{
                 "call_id" => "q7",
                 "question" => "Which?",
                 "options" => [],
                 "multiple" => false
               })
             )

    [note] =
      translate(
        durable("user_input", %{"source" => "harness", "text" => "Your previous reply was cut off"})
      )

    assert note.type == :remote_note
    assert note.data.text == "harness: Your previous reply was cut off"

    [cut] = translate(durable("truncated", %{"reason" => "max_tokens", "note" => "…"}))
    assert cut.data.text == "the reply was cut at the output cap; asking again"

    [empty] = translate(durable("truncated", %{"reason" => "empty", "final" => true}))
    assert empty.data.text == "the reply had no text and no tool call; giving up"

    [calls] = translate(durable("truncated", %{"reason" => "max_tokens", "calls" => 2}))
    assert calls.data.text =~ "2 tool call(s) answered with an error"
  end

  # The failure guard's question (troupe-remote Decision 687) is drawn as the question it
  # rides on, and its own two events are known: an unknown type is a note in the window
  # and a log line in headless output. Its answer ends it even where no answer is written,
  # which is what a session with nobody to ask does.
  test "the failure guard asks through its question, and its answer ends it" do
    detail = "read_file has failed 10 times in a row"

    wire = [
      durable("tool_failures_ask_started", %{
        "call_id" => "failures-1",
        "tool" => "read_file",
        "failures" => 10,
        "detail" => detail
      }),
      durable("question_asked", %{
        "call_id" => "failures-1",
        "agent_path" => ["root"],
        "question" => detail <> " — stop this turn?",
        "options" => [%{"label" => "stop"}, %{"label" => "continue"}],
        "multiple" => false
      })
    ]

    {asked, memory} =
      Enum.flat_map_reduce(wire, Translate.remember(Translate.memory(), "root"), fn event, acc ->
        Translate.durable("s-1", event, acc)
      end)

    assert [%{type: :question_asked, data: %{call_id: "failures-1", options: options}}] = asked
    assert Enum.map(options, & &1.label) == ["stop", "continue"]

    {answered, memory} =
      Translate.durable(
        "s-1",
        durable("tool_failures_ask_answered", %{"call_id" => "failures-1", "decision" => "stop"}),
        memory
      )

    assert [%{type: :tool_failures_ask_answered, data: %{call_id: "failures-1"}}] = answered
    assert memory.unknown == MapSet.new()

    spawned = %Troupe.Event{
      session_id: "s-1",
      agent_path: "root",
      type: :branch_spawned,
      data: %{name: "build", isolation: :remote},
      ts: 1
    }

    [window] = "s-1" |> Model.rebuild("/w", [spawned | asked]) |> Model.windows()
    assert [%{kind: :question, call_id: "failures-1"}] = window.pending

    # Answered, with no turn in this log, the session's own window is idle and unlisted.
    window = "s-1" |> Model.rebuild("/w", [spawned | asked] ++ answered) |> Model.session_window()
    assert window.pending == []
  end

  test "a budget warning names its dimension and carries the sentence" do
    data = %{"dimension" => "input", "used" => 4_900_000, "limit" => 6_000_000, "fraction" => 0.817}

    [warning] =
      translate(durable("budget_warning", Map.put(data, "detail", "input tokens 4.9M/6.0M (82%)")))

    assert warning.type == :budget_warning
    assert warning.agent_path == "root"
    assert warning.data.dimension == :input
    assert warning.data.detail == "input tokens 4.9M/6.0M (82%)"
    assert warning.data.fraction == 0.817

    [odd] = translate(durable("budget_warning", %{data | "dimension" => "moon"}))
    assert odd.data.dimension == :other
    assert odd.data.detail == "moon"
  end

  # troupe issue #644: an organisation's output ceiling shortened the thinking, said once.
  test "a config note is a line of the root's transcript, in the harness's words" do
    message =
      "Your organisation caps a model call's output at 1,000 tokens (https://plane.example.com), " <>
        "so reasoning is off for this session: reasoning_effort high asks for 16,384 tokens of " <>
        "thinking, and less than 1,024 is left beside the answer."

    data = %{
      "key" => "max_tokens",
      "message" => message,
      "source" => "https://plane.example.com",
      "limit" => 1000,
      "model" => "claude-opus-5-5",
      "effort" => "high",
      "thinking" => 0
    }

    [note] = translate(durable("config_note", data))
    assert note.type == :remote_note
    assert note.agent_path == "root"
    assert note.data.text == message
    assert {:system, message} in folded([note]).transcript
  end

  # Root issue #55: a save on the plane reached the running session, and its turn read the
  # new version: the harness's sentence, as a line in the transcript.
  test "the organisation's memory changing is the harness's sentence, as a line" do
    message =
      "The organisation's memory changed: the team design's memory is now version 6 (it was 5). " <>
        "Read from this turn on."

    data = %{
      "changes" => [%{"scope" => "team", "name" => "design", "from" => 5, "to" => 6}],
      "message" => message
    }

    [note] = translate(durable("memory_changed", data))
    assert note.type == :remote_note
    assert note.data.text == message
    assert {:system, message} in folded([note]).transcript
  end

  # Root issue #62: a comment on an artifact this session published, from the plane, as a
  # line saying who wrote it, on which and what.
  test "a comment on the session's artifact is a line with who, which and what" do
    data = %{
      "artifact" => %{"id" => "art-1", "title" => "Plan"},
      "comment" => %{
        "id" => "c-1",
        "author" => %{"subject" => "cy@example.test", "display_name" => "Cy"},
        "body" => "Can you add last quarter?"
      }
    }

    [note] = translate(durable("artifact_commented", data))
    assert note.type == :remote_note
    assert note.data.text == "Cy commented on “Plan”: Can you add last quarter?"
  end

  # troupe issue #668: a person's own tools offered to the session, as
  # `Troupe.Session.ClientTools` writes it. It was matched by a type nobody writes, so it
  # was drawn as the raw event and logged as one this client did not know.
  test "a session tainted by somebody's own tools is one sentence naming them and the tools" do
    data = %{
      "kind" => "personal_connector",
      "tools" => ["client.notes.read", "client.notes.search"],
      "actor" => "ada@example.test"
    }

    sentence =
      "ada@example.test offered tools that run on their own machine: " <>
        "client.notes.read, client.notes.search"

    Logger.put_module_level(Translate, :info)
    on_exit(fn -> Logger.delete_module_level(Translate) end)

    {{[note], memory}, log} =
      ExUnit.CaptureLog.with_log(fn ->
        Translate.durable(
          "s-1",
          durable("session_tainted", data),
          Translate.remember(Translate.memory(), "root")
        )
      end)

    assert note.type == :remote_note
    assert note.agent_path == "root"
    assert note.data.text == sentence
    assert {:system, sentence} in folded([note]).transcript
    assert memory.unknown == MapSet.new()
    refute log =~ "unknown event type session_tainted"

    [nobody] = translate(durable("session_tainted", Map.drop(data, ["actor", "tools"])))
    assert nobody.data.text == "somebody offered tools that run on their own machine"
  end

  # A plane whose subject claim is opaque names the person by an identifier; the event's
  # `display_name` is what a person reads, and the subject is the fallback.
  test "a session tainted by somebody's own tools names them by their name where it has one" do
    data = %{
      "kind" => "personal_connector",
      "tools" => ["client.notes.search"],
      "actor" => "00u1a2b3c4",
      "display_name" => "Ada Lovelace"
    }

    [named] = translate(durable("session_tainted", data))

    assert named.data.text ==
             "Ada Lovelace offered tools that run on their own machine: client.notes.search"

    [blank] = translate(durable("session_tainted", Map.put(data, "display_name", "")))
    assert blank.data.text =~ "00u1a2b3c4 offered tools"
  end

  # Written beside `session_tainted` each time a person's tools are offered, and
  # taken away when their connection goes; drawn raw and logged as unknown until now.
  test "tools registered and unregistered are sentences saying whose and which" do
    registered = %{
      "tools" => ["client.notes.read", "client.notes.search"],
      "connection" => "#PID<0.1.0>",
      "consent" => %{"granted" => true}
    }

    Logger.put_module_level(Translate, :info)
    on_exit(fn -> Logger.delete_module_level(Translate) end)

    {{[note], memory}, log} =
      ExUnit.CaptureLog.with_log(fn ->
        Translate.durable(
          "s-1",
          durable("tools_registered", registered),
          Translate.remember(Translate.memory(), "root")
        )
      end)

    sentence =
      "Martin offered the session client.notes.read, client.notes.search; it can call them now"

    assert note.type == :remote_note
    assert note.data.text == sentence
    assert {:system, sentence} in folded([note]).transcript
    assert memory.unknown == MapSet.new()
    refute log =~ "unknown event type"

    [gone] =
      translate(
        durable("tools_unregistered", %{
          "tools" => ["client.notes.read"],
          "connection" => "#PID<0.1.0>",
          "reason" => "disconnected"
        })
      )

    assert gone.data.text ==
             "Martin's tool client.notes.read is no longer offered to the session, " <>
               "because their client left"
  end

  # #592: whose tools went, how many and why, so a teammate watching sees it.
  test "tools unregistered say whose, how many and why in one line" do
    data = %{
      "tools" => ["client.notes.read", "client.notes.search"],
      "connection" => "#PID<0.1.0>",
      "reason" => "disconnected",
      "actor" => "ada@example.test"
    }

    event =
      "tools_unregistered"
      |> durable(data)
      |> Map.put("actor", %{
        "kind" => "user",
        "subject" => "ada@example.test",
        "display_name" => "Ada"
      })

    [gone] = translate(event)

    assert gone.type == :remote_note

    assert gone.data.text ==
             "Ada's 2 tools are no longer offered to the session, because their client left: " <>
               "client.notes.read, client.notes.search"

    assert {:system, gone.data.text} in folded([gone]).transcript

    took_back = %{data | "tools" => ["client.notes.read"], "reason" => "unregistered"}

    [by_subject] =
      translate(durable("tools_unregistered", took_back, %{"actor" => %{"kind" => "system"}}))

    assert by_subject.data.text ==
             "ada@example.test's tool client.notes.read is no longer offered to the session, " <>
               "because they took their tools back"
  end

  test "the session's goal is set and cleared as events of its own, not as notes" do
    [set] = translate(durable("goal_set", %{"text" => "ship it", "command_id" => "c-1"}))
    assert set.type == :goal_set
    assert set.agent_path == "root"
    assert set.data == %{text: "ship it"}
    assert set.seq == 7

    assert [%{type: :goal_cleared, agent_path: "root"}] =
             translate(durable("goal_cleared", %{"command_id" => "c-2"}))
  end

  test "a loop's events are events of their own, and its iterations' input is the loop's, not a person's" do
    [started] =
      translate(
        durable("loop_started", %{
          "loop_id" => "loop-1",
          "max_iterations" => 5,
          "max_failures" => 3,
          "goal" => "ship it"
        })
      )

    assert started.type == :loop_started
    assert started.data == %{loop_id: "loop-1", max_iterations: 5}

    assert [%{type: :loop_iteration, data: %{iteration: 2}}] =
             translate(
               durable("loop_iteration_started", %{
                 "loop_id" => "loop-1",
                 "iteration" => 2,
                 "command_id" => "loop-1.2"
               })
             )

    assert [%{type: :loop_iteration_finished, data: %{outcome: "failed", detail: "boom"}}] =
             translate(
               durable("loop_iteration_finished", %{
                 "loop_id" => "loop-1",
                 "iteration" => 2,
                 "outcome" => "failed",
                 "detail" => "boom"
               })
             )

    assert [%{type: :loop_stopped, data: %{reason: "goal_complete", iterations: 2, summary: "ok"}}] =
             translate(
               durable("loop_stopped", %{
                 "loop_id" => "loop-1",
                 "reason" => "goal_complete",
                 "iterations" => 2,
                 "summary" => "ok"
               })
             )

    assert [%{type: :input, data: %{source: :loop}}] =
             translate(durable("user_input", %{"source" => "loop", "text" => "Loop iteration 2"}))
  end

  test "a person's command is a block of its own, and the note the agent was given of it is not drawn" do
    memory = Translate.remember(Translate.memory(:remote, "code"), "root")

    {[started], memory} =
      Translate.ephemeral(
        "s-1",
        %{
          "ephemeral" => true,
          "type" => "shell_started",
          "agent" => ["root"],
          "data" => %{"run_id" => "sh-1", "command" => "git status", "agent" => true}
        },
        memory
      )

    assert {started.type, started.transient?} == {:shell_started, true}
    assert started.data == %{run_id: "sh-1", command: "git status", agent: true, where: "code"}

    {[output], memory} =
      Translate.ephemeral(
        "s-1",
        %{
          "ephemeral" => true,
          "type" => "shell_output",
          "agent" => ["root"],
          "data" => %{"run_id" => "sh-1", "text" => "On branch main\n"}
        },
        memory
      )

    ended =
      durable("user_shell", %{
        "run_id" => "sh-1",
        "command" => "git status",
        "output" => "On branch main\nnothing to commit\n",
        "ended" => "exited",
        "exit_status" => 1,
        "agent" => true
      })

    {[shell], memory} = Translate.durable("s-1", ended, memory)
    assert shell.type == :user_shell
    assert shell.data.status == :exited
    assert shell.data.exit_status == 1
    assert shell.data.where == "code"

    note = durable("user_input", %{"source" => "shell", "text" => "The person ran this command"})
    assert {[], _memory} = Translate.durable("s-1", note, memory)

    # Streamed, then settled: one block, with the tail the harness kept.
    assert [{:shell, block}] = folded([started, output, shell]).transcript
    assert block.command == "git status"
    assert block.status == :exited
    assert block.lines == ["On branch main", "nothing to commit"]
    assert Model.shell_status(block) == "exit 1"

    # A replay has only the end, and draws the same block.
    assert [{:shell, ^block}] = folded([shell]).transcript

    killed =
      durable("user_shell", %{
        "run_id" => "sh-2",
        "command" => "sleep 9",
        "output" => "",
        "ended" => "killed",
        "agent" => false
      })

    [%{data: data}] = translate(killed)
    assert {data.status, data.agent, data.where} == {:killed, false, nil}
  end

  # Decision 826: the files a start found and did not read, as a person reads them, not as
  # the event's field names.
  # A wake past what the agent could not read (root #1053): one line, with when the
  # skipped event was written.
  test "log_repaired says an event was skipped, and when it was written" do
    at = "2026-11-18T09:15:00.123Z"
    [note] = translate(durable("log_repaired", %{"event" => 7, "at" => at, "by" => "ada"}))
    assert note.type == :remote_note
    assert note.data.text == "An event from 2026-11-18 09:15 UTC could not be read and was skipped"

    [bare] = translate(durable("log_repaired", %{"event" => 7, "by" => "ada"}))
    assert bare.data.text == "An event could not be read and was skipped"
  end

  test "files_skipped says what was not read, how many, and why" do
    bundle =
      "the session's bundle has an agent named build, and on the platform the bundle's beats a " <>
        "repository's unless the profile allows the repository's"

    shipped =
      "plan is an agent Troupe ships, and on the platform Troupe's own beats a repository's " <>
        "unless the profile allows the repository's"

    files = [
      %{
        "kind" => "agent",
        "name" => "build",
        "path" => "/w/.troupe/agents/build.md",
        "reason" => bundle
      },
      %{
        "kind" => "agent",
        "name" => "plan",
        "path" => "/w/.troupe/agents/plan.md",
        "reason" => shipped
      }
    ]

    [note] = translate(durable("files_skipped", %{"files" => files}))
    assert note.type == :remote_note

    assert note.data.text ==
             "2 agents not read here:\n" <>
               "agent build (/w/.troupe/agents/build.md): #{bundle}\n" <>
               "agent plan (/w/.troupe/agents/plan.md): #{shipped}"

    assert [{:system, _}] = folded([note]).transcript

    # A worktree's: one reason for every file the main checkout has not committed, said once.
    uncommitted =
      "not committed in /main, the checkout this worktree belongs to, and a worktree reads " <>
        "only what the checkout has committed: commit it to use it here"

    files = [
      %{
        "kind" => "agent",
        "name" => "draft",
        "path" => "/main/.troupe/agents/draft.md",
        "reason" => uncommitted
      },
      %{
        "kind" => "skill",
        "name" => "tidy",
        "path" => "/main/.troupe/skills/tidy/SKILL.md",
        "reason" => uncommitted
      }
    ]

    [note] = translate(durable("files_skipped", %{"files" => files}))

    assert note.data.text ==
             "1 agent and 1 skill not read here:\n" <>
               "agent draft (/main/.troupe/agents/draft.md), skill tidy (/main/.troupe/skills/tidy/SKILL.md): " <>
               uncommitted

    # An empty list is the files gone, or read now.
    [note] = translate(durable("files_skipped", %{"files" => []}))
    assert note.data.text == "no agent or skill file is skipped now"
  end

  # The root window after `events`: its transcript, and the inputs it has drawn and not yet
  # seen taken.
  defp folded(events) do
    spawned = %Troupe.Event{
      session_id: "s-1",
      agent_path: "root",
      type: :branch_spawned,
      data: %{name: "build", isolation: :remote},
      ts: 1
    }

    # The session's own window, listed or not (TUI Decision 155).
    window = "s-1" |> Model.rebuild("/w", [spawned | events]) |> Model.session_window()
    %{transcript: window.agents["root"].transcript, drawn_inputs: window.drawn_inputs}
  end

  test "a batch asked and answered carries its parts and the answers by id" do
    [asked] =
      translate(
        durable("question_asked", %{
          "call_id" => "q2",
          "agent_path" => ["root"],
          "question" => "2 questions:",
          "options" => [],
          "multiple" => false,
          "questions" => [
            %{
              "id" => "a",
              "question" => "A?",
              "options" => [%{"label" => "x", "description" => nil}],
              "multiple" => true
            },
            %{"id" => "b", "question" => "B?", "options" => [], "required" => false}
          ]
        })
      )

    assert asked.data.questions == [
             %{
               id: "a",
               question: "A?",
               options: [%{label: "x", description: nil}],
               multiple: true,
               required: true
             },
             %{id: "b", question: "B?", options: [], multiple: false, required: false}
           ]

    [answered] =
      translate(
        durable("question_answered", %{
          "call_id" => "q2",
          "text" => "a: x",
          "answers" => %{"a" => "x"}
        })
      )

    assert answered.data == %{call_id: "q2", text: "a: x", answers: %{"a" => "x"}}
  end
end
