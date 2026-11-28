defmodule Troupe.Agent.CompactionTest do
  use Troupe.SessionCase, async: true

  alias Troupe.Agent.Spend
  alias Troupe.Bench.Prefix
  alias Troupe.LLM.{Message, Text, ToolResult, ToolUse}
  alias Troupe.Session.{Blobs, Summary, Usage}

  @overflow {:error, {:http_status, 400, "prompt is too long: 250000 tokens > 200000 maximum"}}

  test "crossing the context threshold summarises older turns and keeps working", context do
    # A tiny window so the fake's reported usage crosses the threshold immediately.
    %{session: session, fake: fake} =
      start_session(context,
        config_overrides: [context_window: 120, compact_at: 0.5],
        steps: [
          {:tools, [{"todo_read", %{}}]},
          {:tools, [{"todo_read", %{}}]},
          {:tools, [{"todo_read", %{}}]},
          {:text, "here is a summary of everything that happened earlier"},
          {:text, "carrying on"}
        ]
      )

    Troupe.subscribe(session.id)
    Troupe.send_input(session.id, "do several things")
    await_state(session.id, [:idle], 10_000)

    # Which scripted answer the summariser consumes depends on how many turns ran
    # before the threshold was crossed, so the assertion is on the shape: a summary
    # was produced, and it came from the summariser call.
    assert [compacted | _] = events_of_type(session.id, "compacted")
    assert is_binary(compacted.data["summary"])
    assert compacted.data["summary"] != ""

    conversation = Troupe.snapshot(session.id).conversation

    # The summary replaced the older turns rather than being appended to them.
    assert length(conversation) < 8
    assert Enum.any?(conversation, &(Message.text(&1) =~ "Summary of earlier work"))

    # The summariser call carries the summariser system prompt, not the agent's.
    summariser =
      fake
      |> Fake.requests()
      |> Enum.find(&(&1.system =~ "compress a coding session"))

    assert summariser, "expected a summariser request"
    assert summariser.tools == []
  end

  test "nothing old enough to summarise does not loop", context do
    %{session: session} =
      start_session(context,
        config_overrides: [context_window: 10, compact_at: 0.1],
        steps: [{:text, "short answer"}, {:text, "another"}]
      )

    Troupe.subscribe(session.id)
    Troupe.send_input(session.id, "hi")
    await_state(session.id, [:idle], 10_000)

    # With a two-message conversation there is nothing to drop, so the agent must
    # settle rather than compact repeatedly.
    assert events_of_type(session.id, "compacted") == []
    assert Troupe.snapshot(session.id).state == :idle
  end

  # Decision 771. The threshold is never crossed here; a prompt the provider refuses as too
  # long is what compacts, so the test says when. Two short turns come first, so what the
  # compaction keeps holds the read and its answer, behind it.
  describe "a large tool result a compaction left behind" do
    setup context do
      lines = Enum.map_join(1..400, "\n", &"line #{&1} #{String.duplicate("x", 60)}")
      write_file(context, "big.txt", lines)
      :ok
    end

    test "goes to the model as a one-line stub naming read_output, which returns it whole",
         context do
      %{session: session, fake: fake} = start_session(context, steps: read_then_overflow())
      Troupe.subscribe(session.id)
      Enum.each(["first", "second", "read big.txt", "carry on"], &turn(session.id, &1))

      read = read_result(fake)
      assert byte_size(read.content) > Blobs.inline_limit()

      assert [%{data: %{"reason" => "context_overflow"}}] =
               events_of_type(session.id, "compacted")

      # The request after the compaction carries the stub, and nothing of the body.
      after_compaction = fake |> Fake.requests() |> List.last()
      stub = result_in(after_compaction, read.tool_use_id)
      id = Blobs.digest(read.content)

      refute stub.content =~ "\n"
      assert stub.content =~ "read_file"
      assert stub.content =~ ~s|read_output(id: "#{id}"|
      refute Enum.any?(texts(after_compaction), &(&1 =~ "line 400 "))

      # `read_output` returns what the model saw before, whole.
      Fake.push(fake, [
        {:tools, [{"read_output", %{"id" => id, "limit" => 1_000}}]},
        {:text, "seen it again"}
      ])

      turn(session.id, "show it again")

      paged = fake |> Fake.requests() |> List.last()
      assert [%ToolResult{content: whole} = again] = List.last(paged.messages).content
      assert whole == read.content
      assert result_in(paged, read.tool_use_id).content == stub.content

      # A result in the part since the compaction is sent whole on every later call, the
      # model's answer to it notwithstanding.
      turn(session.id, "anything else")
      later = fake |> Fake.requests() |> List.last()
      assert result_in(later, again.tool_use_id).content == read.content
    end

    test "a result the model has not answered yet is sent whole", context do
      steps = [
        {:text, "one"},
        {:text, "two"},
        {:text, "three"},
        {:tools, [{"read_file", %{"path" => "big.txt"}}]},
        @overflow,
        {:text, "summary of the first turn"},
        {:text, "read it"}
      ]

      %{session: session, fake: fake} = start_session(context, steps: steps)
      Troupe.subscribe(session.id)
      Enum.each(["one", "two", "three", "read big.txt"], &turn(session.id, &1))

      assert [_] = events_of_type(session.id, "compacted")
      [_, _, _, _, overflowed, _summariser, resent] = Fake.requests(fake)

      # The read was the last thing in the conversation when it was compacted, so the
      # request sent again after it carries the result exactly as the refused one did.
      assert [%ToolResult{} = read] = List.last(overflowed.messages).content
      assert byte_size(read.content) > Blobs.inline_limit()
      assert result_in(resent, read.tool_use_id).content == read.content
    end

    # A second compaction whose summariser fails changes nothing (Decision 774): the
    # conversation stays whole, and so does the boundary the first one set, which ends
    # before the read the model has not answered.
    test "a summary that fails leaves the conversation and its boundary as they were",
         context do
      steps =
        read_then_overflow() ++
          [
            {:tools, [{"read_file", %{"path" => "big.txt"}}]},
            @overflow,
            {:error, {:http_status, 500, "the summariser is down"}},
            {:text, "read it again"}
          ]

      %{session: session, fake: fake} = start_session(context, steps: steps)
      Troupe.subscribe(session.id)

      Enum.each(
        ["first", "second", "read big.txt", "carry on", "read it again"],
        &turn(session.id, &1)
      )

      assert [_] = events_of_type(session.id, "compacted")
      [overflowed, _summariser, resent] = fake |> Fake.requests() |> Enum.take(-3)

      assert [%ToolResult{} = read] = List.last(overflowed.messages).content
      assert byte_size(read.content) > Blobs.inline_limit()
      assert result_in(resent, read.tool_use_id).content == read.content
    end

    test "a restarted agent sends the same stub, and the log still holds the whole result",
         context do
      %{session: session, fake: fake} = start_session(context, steps: read_then_overflow())
      Troupe.subscribe(session.id)
      Enum.each(["first", "second", "read big.txt", "carry on"], &turn(session.id, &1))

      read = read_result(fake)
      before_restart = fake |> Fake.requests() |> List.last()
      conversation = Troupe.snapshot(session.id).conversation

      restart(session.id)

      # The fold of the log is the conversation the agent had, and the boundary with it.
      assert Troupe.snapshot(session.id).conversation == conversation
      turn(session.id, "after a restart")

      after_restart = fake |> Fake.requests() |> List.last()

      assert Enum.take(after_restart.messages, length(before_restart.messages)) ==
               before_restart.messages

      assert result_in(after_restart, read.tool_use_id).content =~ "read_output(id: "

      # The stub is in what was sent, not in what was kept: the log has the result whole,
      # as a blob in `tool_results` and again in the conversation `compacted` kept
      # (Decision 774), which the restart above resolved back.
      blob = Blobs.digest(read.content)
      assert %{"blob" => ^blob} = logged_result(session.id, "tool_results", read.tool_use_id)
      assert %{"blob" => ^blob} = logged_result(session.id, "compacted", read.tool_use_id)
    end
  end

  # Decision 774. Against a model that refuses, as Anthropic's and OpenAI's APIs do, a
  # request with a tool result whose call is not in front of it.
  describe "a compaction in a turn of many tool calls" do
    test "keeps every tool result with its call, so a strict provider takes the request",
         context do
      steps =
        List.duplicate({:tools, [{"todo_read", %{}}]}, 4) ++
          [@overflow, {:text, "summary of the reads"}, {:text, "done"}]

      %{session: session, fake: fake} = start_session(context, steps: steps, strict_pairs: true)
      Troupe.subscribe(session.id)
      turn(session.id, "read the list four times")

      assert [%{data: %{"reason" => "context_overflow"}}] =
               events_of_type(session.id, "compacted")

      assert summaries_asked(fake) == 1
      assert events_of_type(session.id, "llm_error") == []
      assert Message.text(List.last(Troupe.snapshot(session.id).conversation)) == "done"
    end

    # The turn compacts after a result whenever the prompt is over the threshold and there
    # is something old enough, where the cut lands on results; the summariser takes some of
    # the steps. The call after each compaction is under the threshold, as a compaction
    # that helps leaves it, and the one after that over it again. A summary request
    # refused would only be logged, so the count of them is what says none was.
    test "compacts again and again without a refusal", context do
      read = {:text_and_tools, "reading", [{"todo_read", %{}}]}
      small = {:input_tokens, 10, read}

      steps = List.duplicate(read, 4) ++ List.flatten(List.duplicate([read, small, read], 3))

      %{session: session, fake: fake} =
        start_session(context,
          config_overrides: [context_window: 120, compact_at: 0.5],
          steps: steps,
          strict_pairs: true
        )

      Troupe.subscribe(session.id)
      turn(session.id, "keep reading the list")
      turn(session.id, "and once more")

      compacted = events_of_type(session.id, "compacted")
      assert length(compacted) >= 3
      assert summaries_asked(fake) == length(compacted)
      assert events_of_type(session.id, "llm_error") == []
    end

    test "a summary that fails leaves memory and replay the same", context do
      steps =
        List.duplicate({:tools, [{"todo_read", %{}}]}, 4) ++
          [@overflow, {:error, {:http_status, 500, "the summariser is down"}}, {:text, "done"}]

      %{session: session} = start_session(context, steps: steps)
      Troupe.subscribe(session.id)
      turn(session.id, "read the list four times")

      assert events_of_type(session.id, "compacted") == []

      # Written all the same (issue #1050), and refused before a word, it is no call: no
      # `stopped`.
      assert [%{data: failed}] = events_of_type(session.id, "compaction_failed")
      assert %{"reason" => "context_overflow", "error" => error} = failed
      assert error =~ "the summariser is down"
      refute Map.has_key?(failed, "stopped")

      in_memory = Troupe.snapshot(session.id).conversation

      # The input, four calls and their results, and the answer: nothing was summarised.
      assert length(in_memory) == 10

      restart(session.id)
      assert Troupe.snapshot(session.id).conversation == in_memory
    end
  end

  describe "the summariser's call" do
    # #404. Anthropic's API refuses a request whose messages hold tool calls or results
    # when it defines no tools, and the summariser's defines none.
    test "summarises tool calls for a model that refuses tool blocks without tools", context do
      write_file(context, "notes.txt", "the parser reads a tab as two spaces\n")

      steps =
        [{:tools, [{"read_file", %{"path" => "notes.txt"}}]}] ++
          List.duplicate({:tools, [{"todo_read", %{}}]}, 3) ++
          [@overflow, {:text, "summary of the reads"}, {:text, "done"}]

      %{session: session, fake: fake} =
        start_session(context, steps: steps, strict_pairs: true, strict_tools: true)

      Troupe.subscribe(session.id)
      turn(session.id, "read the notes, then the list three times")

      assert [%{data: %{"reason" => "context_overflow"}}] =
               events_of_type(session.id, "compacted")

      assert summaries_asked(fake) == 1
      assert Message.text(List.last(Troupe.snapshot(session.id).conversation)) == "done"

      # What the call did reaches the summariser as text: the tool, its arguments and what
      # it returned.
      summariser = fake |> Fake.requests() |> Enum.find(&(&1.system =~ "compress a coding"))
      blocks = Enum.flat_map(summariser.messages, & &1.content)

      assert summariser.tools == []
      refute Enum.any?(blocks, &(match?(%ToolUse{}, &1) or match?(%ToolResult{}, &1)))

      read = Enum.map_join(summariser.messages, "\n", &Message.text/1)
      assert read =~ ~s(read_file {"path":"notes.txt"})
      assert read =~ "the parser reads a tab as two spaces"
    end

    # Issue #1050: `compacted` said nothing of it, so `Troupe.Bench.Prefix` missed the call.
    test "one refused for its thinking and sent again says so, and the prefix count reads it",
         context do
      steps =
        List.duplicate({:tools, [{"todo_read", %{}}]}, 4) ++
          [@overflow, {:thinking_resent, "pattern=tail_kept", {:text, "the summary"}}, {:text, "done"}]

      %{session: session} = start_session(context, steps: steps)
      Troupe.subscribe(session.id)
      turn(session.id, "read the list four times")

      assert [compacted] = events_of_type(session.id, "compacted")
      assert compacted.data["thinking_resent"] == true
      assert compacted.data["prefix_mismatch"] == "pattern=tail_kept"
      assert Prefix.count(Troupe.replay_from(session.id, 0))["thinking_resent"] == 1
    end

    # As an agent's own call is given up on after `llm_timeout_ms`; the summary then
    # fails as a refused one does, and changes nothing (Decision 774).
    test "one that never answers is given up on after llm_timeout_ms", context do
      steps =
        List.duplicate({:tools, [{"todo_read", %{}}]}, 4) ++
          [@overflow, {:delay, 60_000, {:text, "too late"}}, {:text, "done"}]

      %{session: session} =
        start_session(context, steps: steps, config_overrides: [llm_timeout_ms: 1_000])

      Troupe.subscribe(session.id)
      Troupe.send_input(session.id, "read the list four times")
      await_state(session.id, [:compacting])
      await_state(session.id, [:idle], 10_000)

      assert events_of_type(session.id, "compacted") == []
      conversation = Troupe.snapshot(session.id).conversation
      assert length(conversation) == 10
      assert Message.text(List.last(conversation)) == "done"
    end
  end

  # Issue #1050: with a context window close to what the prompt is before any conversation,
  # what a compaction left was still over the threshold, and the agent compacted again
  # before every call of the turn, a summariser's call each time, with nothing to stop it.
  describe "a window close to the prompt's own size" do
    test "compacts once, holds compacting, and says so in a sentence", context do
      steps = List.duplicate({:text_and_tools, "reading", [{"todo_read", %{}}]}, 12)

      %{session: session, fake: fake} =
        start_session(context, config_overrides: [context_window: 120, compact_at: 0.5], steps: steps)

      Troupe.subscribe(session.id)
      turn(session.id, "keep reading the list")

      # The fake's every prompt is 100 tokens, over the 60 at which this window compacts.
      assert [_one] = events_of_type(session.id, "compacted")
      assert summaries_asked(fake) == 1

      assert [%{data: note}] =
               Enum.filter(events_of_type(session.id, "config_note"), &(&1.data["key"] == "compaction"))

      assert %{"model" => "fake-model", "limit" => 60, "message" => message} = note
      assert message =~ "100 tokens"
      assert message =~ "over the 60"
      assert length(String.split(message, ". ")) == 1, "one sentence: #{message}"

      # A restart folds the hold back, and the next turn compacts no more.
      restart(session.id)
      turn(session.id, "and once more")
      assert [_one] = events_of_type(session.id, "compacted")
    end

    test "lets go once a prompt is under the threshold again", context do
      read = {:text_and_tools, "reading", [{"todo_read", %{}}]}
      # Held after the first compaction; the prompt then comes down, and one over it after
      # that compacts again.
      steps = List.duplicate(read, 4) ++ [read, read, {:input_tokens, 10, read}, read, read]

      %{session: session} =
        start_session(context, config_overrides: [context_window: 120, compact_at: 0.5], steps: steps)

      Troupe.subscribe(session.id)
      turn(session.id, "keep reading the list")

      assert length(events_of_type(session.id, "compacted")) == 2
    end
  end

  # Issue #1273: a summary the output cap cut off was applied as it was, and the session
  # went on from a summary that ended mid-thought.
  describe "a summary the output cap cut off" do
    setup do
      # The suite logs nothing below `critical`; the agent's lines are at `info`.
      Logger.put_module_level(Troupe.Agent.Server, :info)
      on_exit(fn -> Logger.delete_module_level(Troupe.Agent.Server) end)
      :ok
    end

    test "is asked again once, briefer and with a larger cap, and the whole one is applied", context do
      steps = four_turns() ++ [{:stop, :max_tokens, {:text, "the summary, cut off mid"}}, {:text, "the whole summary"}]
      %{session: session, fake: fake} = start_session(context, steps: steps)
      talk(session.id)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          compact_now(session.id)
        end)

      assert [%{data: compacted}] = events_of_type(session.id, "compacted")
      assert compacted["summary"] == "the whole summary"
      refute Map.has_key?(compacted, "truncated")

      # The cut-off call is written as a summary given up on and asked again.
      assert [%{data: cut}] = events_of_type(session.id, "compaction_failed")

      assert %{"reason" => "manual", "truncated" => true, "asked_again" => true, "error" => error} = cut
      assert error =~ "cut off at its cap of 2000 tokens"
      assert %{"usage" => %{"input_tokens" => 100}} = cut["stopped"]

      # Twice asked: the second with room, and told why it is asked again.
      assert [first, second] = summariser_requests(fake)
      assert first.max_tokens == 2_000
      assert second.max_tokens == 4_000
      assert Message.text(List.last(second.messages)) =~ "cut off at its length limit"

      [said | _] = Troupe.snapshot(session.id).conversation
      assert Message.text(said) =~ "the whole summary"
      refute Message.text(said) =~ "cut off mid"

      assert log =~ "#{session.id} root turn 5 summary answered after"
      assert log =~ "ms: max_tokens"

      assert log =~
               "#{session.id} root turn 5 summary cut off at its cap of 2000 tokens: asking again, " <>
                 "briefer, with a cap of 4000"

      # No line in the stream for a manual one: the person hears of a failure only.
      assert events_of_type(session.id, "llm_error") == []
      assert_both_counted(session.id, 6)
    end

    test "twice leaves the conversation as it was and says why", context do
      cut = {:stop, :max_tokens, {:text, "the summary, cut off mid"}}
      %{session: session, fake: fake} = start_session(context, steps: four_turns() ++ [cut, cut])
      talk(session.id)
      before = Troupe.snapshot(session.id).conversation

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          compact_now(session.id)
        end)

      assert events_of_type(session.id, "compacted") == []
      assert length(summariser_requests(fake)) == 2

      assert [%{data: first}, %{data: last}] = events_of_type(session.id, "compaction_failed")
      assert first["asked_again"] == true
      assert %{"truncated" => true, "reason" => "manual", "error" => error} = last
      refute Map.has_key?(last, "asked_again")
      assert error == "the summary was cut off at its cap of 4000 tokens twice"

      assert [%{data: %{"reason" => told}}] = events_of_type(session.id, "llm_error")

      assert told ==
               "the compaction failed: the summary was cut off at its cap of 4000 tokens twice; " <>
                 "the conversation is as it was"

      assert Troupe.snapshot(session.id).conversation == before
      assert length(before) == 8

      assert log =~
               "#{session.id} root turn 5 summary cut off again at its cap of 4000 tokens: " <>
                 "not compacted, the conversation is as it was"

      assert_both_counted(session.id, 6)

      restart(session.id)
      assert Troupe.snapshot(session.id).conversation == before
    end
  end

  defp four_turns, do: [{:text, "one"}, {:text, "two"}, {:text, "three"}, {:text, "four"}]

  defp talk(session_id) do
    Troupe.subscribe(session_id)
    Enum.each(["one", "two", "three", "four"], &turn(session_id, &1))
  end

  # `/compact`, and back to rest.
  defp compact_now(session_id) do
    assert :ok = Troupe.compact(session_id, nil, command_id: "c-compact")
    await_state(session_id, [:compacting])
    await_state(session_id, [:idle], 10_000)
  end

  # Both summariser calls are counted, each its own ledger row, and the session's summary,
  # the listing's figures and the turn's spend agree on them.
  defp assert_both_counted(session_id, calls) do
    events = Troupe.replay_from(session_id, 0)
    spent = Spend.of(events, ["root"])
    assert spent.calls == calls

    summary = Summary.snapshot(session_id)
    assert summary["tokens"] == spent.usage.input_tokens + spent.usage.output_tokens
    assert summary["cost_micros"] == spent.cost_micros

    billed =
      Enum.filter(events, &(&1.type == "compacted" or (&1.type == "compaction_failed" and is_map(&1.data["stopped"]))))

    assert length(billed) == 2
    assert Enum.all?(billed, &(Usage.record(session_id, &1).input_tokens == 100))
  end

  defp summariser_requests(fake),
    do: fake |> Fake.requests() |> Enum.filter(&(&1.system =~ "compress a coding session"))

  defp summaries_asked(fake) do
    fake |> Fake.requests() |> Enum.count(&(&1.system =~ "compress a coding session"))
  end

  defp restart(session_id) do
    agent = Registry.agent_pid(session_id, ["root"])
    ref = Process.monitor(agent)
    Process.exit(agent, :kill)
    assert_receive {:DOWN, ^ref, :process, ^agent, :killed}, 2_000

    # The restarted agent says so and then publishes :idle from `init`, before any input.
    await_event(session_id, :agent_restarted)
    await_state(session_id, [:idle])
  end

  defp read_then_overflow do
    [
      {:text, "first answer"},
      {:text, "second answer"},
      {:tools, [{"read_file", %{"path" => "big.txt"}}]},
      {:text, "read it"},
      @overflow,
      {:text, "summary of the first turn"},
      {:text, "carried on"}
    ]
  end

  defp turn(session_id, text) do
    Troupe.send_input(session_id, text)
    await_state(session_id, [:idle], 10_000)
  end

  # The read's result as the model first saw it: the last message of the request after it.
  defp read_result(fake) do
    fake
    |> Fake.requests()
    |> Enum.find_value(fn request ->
      case List.last(request.messages) do
        %Message{content: [%ToolResult{} = result]} -> result
        _ -> nil
      end
    end)
  end

  # A tool result's content as an event of `type` logged it.
  defp logged_result(session_id, type, tool_use_id) do
    session_id
    |> events_of_type(type)
    |> Enum.flat_map(&(&1.data["results"] || &1.data["conversation"]))
    |> Enum.flat_map(& &1["content"])
    |> Enum.find(&(&1["tool_use_id"] == tool_use_id))
    |> Map.fetch!("content")
  end

  defp result_in(request, tool_use_id) do
    Enum.find_value(request.messages, fn %Message{content: blocks} ->
      Enum.find(blocks, &match?(%ToolResult{tool_use_id: ^tool_use_id}, &1))
    end)
  end

  # Every text a request carries, tool results included.
  defp texts(request) do
    request.messages
    |> Enum.flat_map(& &1.content)
    |> Enum.flat_map(fn
      %ToolResult{content: text} -> [text]
      %Text{text: text} -> [text]
      _other -> []
    end)
  end
end
