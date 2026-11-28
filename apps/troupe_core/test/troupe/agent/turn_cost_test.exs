defmodule Troupe.Agent.TurnCostTest do
  @moduledoc """
  What a turn cost, and what each of its model calls was made of, in the log (issue #389,
  Decision 769). One thing a person typed is many model calls, each resending the whole
  conversation; the log said what each call reported and nothing about the turn they
  made up, nor which part of the prompt was the large one.
  """

  use Troupe.SessionCase, async: true

  alias Troupe.LLM.Message
  alias Troupe.Registry

  @turn_keys ~w(calls input_tokens cache_read cache_write output_tokens cost_micros unpriced)

  defp run(context, opts) do
    %{session: session} = start_session(context, opts)
    :ok = Troupe.subscribe(session.id)
    Troupe.send_input(session.id, "go")
    session.id
  end

  test "a turn of several calls ends with how many there were and what they cost together",
       context do
    # Every answer reports 100 fresh input tokens, 1,000 read from the cache and one
    # output token; the imaginary gateway charges 100 * 3 + 1 * 15 micros a call.
    sid =
      run(context,
        steps: [
          {:text_and_tools, "one", [{"todo_read", %{}}]},
          {:text_and_tools, "two", [{"todo_read", %{}}]},
          {:text, "done"}
        ],
        cache_read: 1_000
      )

    ended = await_event(sid, :turn_ended, 10_000)

    assert ended.data["turn"] == %{
             "calls" => 3,
             "input_tokens" => 300,
             "cache_read" => 3_000,
             "cache_write" => 0,
             "output_tokens" => 3,
             "cost_micros" => 945,
             "unpriced" => 0
           }

    # The same figures the three responses carry, added up.
    responses = events_of_type(sid, :llm_response)
    assert length(responses) == 3
    assert Enum.sum(Enum.map(responses, & &1.data["gateway"]["cost_micros"])) == 945
  end

  # With the brief in the system prompt (`per_turn`); by default it goes with the turn and
  # counts in the conversation (Decisions 815 and 863), below.
  test "each call says what its prompt was made of, in bytes", context do
    write_file(context, "AGENTS.md", "Run the tests before you say you are done.\n")

    sid =
      run(context,
        steps: [{:text_and_tools, "one", [{"todo_read", %{}}]}, {:text, "done"}],
        config_overrides: [system_prompt: "per_turn"]
      )

    await_event(sid, :turn_ended, 10_000)

    [first, second] = Enum.map(events_of_type(sid, :llm_request), & &1.data["prompt_bytes"])

    for part <- ~w(system brief tools conversation tool_results total),
        do: assert(is_integer(first[part]) and first[part] >= 0, "#{part} in #{inspect(first)}")

    # The brief is part of the system prompt, and says so apart.
    assert first["brief"] > byte_size("Run the tests before you say you are done.")
    assert first["system"] > first["brief"]
    assert first["tools"] > 0

    # The person's "go" is all the conversation there is yet, as the log writes a message,
    # and nothing has run.
    assert first["conversation"] ==
             "go" |> Message.user() |> Message.to_json() |> Jason.encode!() |> byte_size()

    assert first["tool_results"] == 0
    assert first["total"] == first["system"] + first["tools"] + first["conversation"]

    # The second call resends the first, its tool call and its result.
    assert second["conversation"] > first["conversation"]
    assert second["tool_results"] in 1..(second["conversation"] - first["conversation"])
    assert second["system"] == first["system"]
    assert second["tools"] == first["tools"]
  end

  # The brief is still told apart there (issue #1050): it said 0 under a stable system
  # prompt, so the breakdown no longer showed it.
  test "by default the instruction files count in the conversation, which carries them, as the brief",
       context do
    write_file(context, "AGENTS.md", "Run the tests before you say you are done.\n")
    sid = run(context, steps: [{:text_and_tools, "one", [{"todo_read", %{}}]}, {:text, "done"}])
    await_event(sid, :turn_ended, 10_000)

    [first, second] = Enum.map(events_of_type(sid, :llm_request), & &1.data["prompt_bytes"])
    go = "go" |> Message.user() |> Message.to_json() |> Jason.encode!() |> byte_size()

    assert first["brief"] > byte_size("Run the tests before you say you are done.")
    assert first["conversation"] > go + first["brief"]
    assert first["total"] == first["system"] + first["tools"] + first["conversation"]

    # The turn's next call carries the same block, and says so.
    assert second["brief"] == first["brief"]
  end

  test "the call that writes a compaction's summary is counted, and says what it was made of",
       context do
    # A window so small that every prompt is over the threshold, and a conversation long
    # enough to summarise once the fourth answer ends the turn: the fifth is the summary.
    sid =
      run(context,
        config_overrides: [context_window: 120, compact_at: 0.5],
        steps: [
          {:tools, [{"todo_read", %{}}]},
          {:tools, [{"todo_read", %{}}]},
          {:tools, [{"todo_read", %{}}]},
          {:text, "that is everything"},
          {:text, "a summary of the work so far"}
        ]
      )

    ended = await_event(sid, :turn_ended, 10_000)
    [compacted] = events_of_type(sid, :compacted)

    # The summariser's call, in the words an ordinary one is logged in.
    assert compacted.data["usage"]["input_tokens"] == 100
    assert compacted.data["model"] == "fake-model"
    assert is_integer(compacted.data["gateway"]["cost_micros"])
    # Its own system prompt, no tools (`[]`), and what it was asked to summarise.
    assert %{"system" => system, "tools" => 2, "conversation" => said, "total" => total} =
             compacted.data["prompt_bytes"]

    assert system > 0 and said > 0
    assert total == system + 2 + said

    # Four answers came back as replies and one as the summary: five calls, all paid for.
    assert length(events_of_type(sid, :llm_response)) == 4
    assert ended.data["turn"]["calls"] == 5

    costs =
      Enum.map(events_of_type(sid, :llm_response), & &1.data["gateway"]["cost_micros"]) ++
        [compacted.data["gateway"]["cost_micros"]]

    assert ended.data["turn"]["cost_micros"] == Enum.sum(costs)

    # And the budget was charged for it.
    {_name, state} = :sys.get_state(Registry.agent_pid(sid, ["root"]))
    assert state.budget.input_tokens == 500
  end

  test "a model that has no price is counted, and the turn says how many calls were not priced",
       context do
    sid =
      run(context,
        steps: [{:text_and_tools, "one", [{"todo_read", %{}}]}, {:text, "done"}],
        cost_micros: nil
      )

    ended = await_event(sid, :turn_ended, 10_000)
    assert %{"calls" => 2, "cost_micros" => 0, "unpriced" => 2} = ended.data["turn"]
  end

  test "the next turn counts from nothing", context do
    sid =
      run(context,
        steps: [
          {:text, "first"},
          {:text_and_tools, "two", [{"todo_read", %{}}]},
          {:text, "second"}
        ]
      )

    first = await_event(sid, :turn_ended, 10_000)
    assert first.data["turn"]["calls"] == 1

    Troupe.send_input(sid, "again")
    second = await_event(sid, :turn_ended, 10_000)
    assert second.data["turn"]["calls"] == 2
  end

  test "a turn that delegates counts its subagent's calls as its own", context do
    sid =
      run(context,
        routes: %{
          "root" => [
            {:tools, [{"delegate", brief("general", "look")}]},
            {:text, "it came back"}
          ],
          "general" => [
            {:text_and_tools, "looking", [{"todo_read", %{}}]},
            {:tools, [{"finish", finished("found it")}]}
          ]
        }
      )

    ended = await_event(sid, :turn_ended, 10_000)
    assert ended.data["turn"]["calls"] == 4

    # The subagent's own end says what the delegation cost.
    [done] = Enum.filter(events_of_type(sid, :agent_done), &(&1.agent != ["root"]))
    assert done.data["turn"]["calls"] == 2
    assert ended.data["turn"]["cost_micros"] > done.data["turn"]["cost_micros"]
  end

  # What the subagent reported was added to the parent's turn live only, so a restart
  # after the delegation came back rebuilt the turn from the parent's own calls.
  test "a delegation's call says what its subagent spent, and a restart after it keeps it",
       context do
    marks = "marks.txt"

    sid =
      run(context,
        routes: %{
          "root" => [
            {:tools, [{"delegate", brief("general", "look")}]},
            {:tools, [{"count", %{"path" => marks, "mark" => "after", "delay_ms" => 400}}]},
            {:text, "done after restart"}
          ],
          "general" => [
            {:text_and_tools, "looking", [{"todo_read", %{}}]},
            {:tools, [{"finish", finished("found it")}]}
          ]
        }
      )

    await_started(sid, "after")

    [delegated] =
      Enum.filter(events_of_type(sid, :tool_call_completed), &(&1.data["name"] == "delegate"))

    assert %{"calls" => 2, "cost_micros" => cost} = delegated.data["spent"]
    assert is_integer(cost) and cost > 0

    agent = Registry.agent_pid(sid, ["root"])
    ref = Process.monitor(agent)
    Process.exit(agent, :kill)
    assert_receive {:DOWN, ^ref, :process, ^agent, :killed}, 2_000

    # The root's three calls and the subagent's two.
    ended = await_event(sid, :turn_ended, 10_000)
    assert ended.data["turn"]["calls"] == 5
  end

  test "a cancelled turn says what it cost too", context do
    sid =
      run(context,
        steps: [
          {:tools, [{"todo_read", %{}}]},
          {:tools, [{"shell", %{"command" => "sleep 30"}}]}
        ]
      )

    await_event(sid, :tool_call_started, 10_000)
    await_event(sid, :tool_call_started, 10_000)
    Troupe.cancel(sid)

    cancelled = await_event(sid, :cancelled, 10_000)
    assert cancelled.data["turn"]["calls"] == 2
    assert Map.keys(cancelled.data["turn"]) |> Enum.sort() == Enum.sort(@turn_keys)
  end

  test "an agent that finishes says what its last turn cost", context do
    sid =
      run(context,
        steps: [
          {:text_and_tools, "on it", [{"todo_read", %{}}]},
          {:tools, [{"finish", finished("all done")}]}
        ]
      )

    done = await_event(sid, :agent_done, 10_000)
    assert done.data["turn"]["calls"] == 2
  end

  test "a restart in the middle of a turn still counts the calls made before it", context do
    marks = "marks.txt"

    sid =
      run(context,
        steps: [
          {:tools, [{"count", %{"path" => marks, "mark" => "first"}}]},
          {:tools, [{"count", %{"path" => marks, "mark" => "second", "delay_ms" => 400}}]},
          {:text, "done after restart"}
        ]
      )

    await_started(sid, "second")
    agent = Registry.agent_pid(sid, ["root"])
    ref = Process.monitor(agent)
    Process.exit(agent, :kill)
    assert_receive {:DOWN, ^ref, :process, ^agent, :killed}, 2_000

    ended = await_event(sid, :turn_ended, 10_000)
    assert ended.data["turn"]["calls"] == 3
  end

  defp await_started(session_id, mark, timeout \\ 5_000) do
    receive do
      {:troupe_event, ^session_id,
       %Event{type: "tool_call_started", data: %{"args" => %{"mark" => ^mark}}}} ->
        :ok

      _other ->
        await_started(session_id, mark, timeout)
    after
      timeout -> raise "timed out waiting for the #{mark} call to start"
    end
  end
end
