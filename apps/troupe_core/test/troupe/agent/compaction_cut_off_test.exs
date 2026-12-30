defmodule Troupe.Agent.CompactionCutOffTest do
  @moduledoc """
  Issue #1273: a summary the output cap cut off was applied as it was, and the session went
  on from a summary that ended mid-thought. Now it is asked again once, and one cut off
  twice is not applied. Not async: the worker log's lines are at `info`, let through for
  the agent's module, which is global, and an async module that lets them through and
  takes them away again (`Troupe.Agent.FirstByteTest`) must not run beside it.
  """

  use Troupe.SessionCase, async: false

  import ExUnit.CaptureLog

  alias Troupe.Agent.{Server, Spend}
  alias Troupe.LLM.Message
  alias Troupe.Session.{Summary, Usage}

  setup do
    # The suite logs nothing below `critical`; the agent's lines are at `info`.
    Logger.put_module_level(Server, :info)
    on_exit(fn -> Logger.delete_module_level(Server) end)
    :ok
  end

  describe "a summary the output cap cut off" do
    test "is asked again once, briefer and with a larger cap, and the whole one is applied",
         context do
      steps =
        four_turns() ++
          [
            {:stop, :max_tokens, {:text, "the summary, cut off mid"}},
            {:text, "the whole summary"}
          ]

      %{session: session, fake: fake} = start_session(context, steps: steps)
      talk(session.id)

      log =
        capture_log(fn ->
          compact_now(session.id)
        end)

      assert [%{data: compacted}] = events_of_type(session.id, "compacted")
      assert compacted["summary"] == "the whole summary"
      refute Map.has_key?(compacted, "truncated")

      # The cut-off call is written as a summary given up on and asked again.
      assert [%{data: cut}] = events_of_type(session.id, "compaction_failed")

      assert %{"reason" => "manual", "truncated" => true, "asked_again" => true, "error" => error} =
               cut

      assert error =~ "cut off at its cap of 4000 tokens"
      assert %{"usage" => %{"input_tokens" => 100}} = cut["stopped"]

      # Twice asked: the second with room, and told why it is asked again.
      assert [first, second] = summariser_requests(fake)
      assert first.max_tokens == 4_000
      assert second.max_tokens == 8_000
      assert Message.text(List.last(first.messages)) =~ "in at most 2000 words"
      assert Message.text(List.last(second.messages)) =~ "cut off at its length limit"

      [said | _] = Troupe.snapshot(session.id).conversation
      assert Message.text(said) =~ "the whole summary"
      refute Message.text(said) =~ "cut off mid"

      assert log =~ "#{session.id} root turn 5 summary answered after"
      assert log =~ "ms: max_tokens"

      assert log =~
               "#{session.id} root turn 5 summary cut off at its cap of 4000 tokens: asking again, " <>
                 "briefer, with a cap of 8000"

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
        capture_log(fn ->
          compact_now(session.id)
        end)

      assert events_of_type(session.id, "compacted") == []
      assert length(summariser_requests(fake)) == 2

      assert [%{data: first}, %{data: last}] = events_of_type(session.id, "compaction_failed")
      assert first["asked_again"] == true
      assert %{"truncated" => true, "reason" => "manual", "error" => error} = last
      refute Map.has_key?(last, "asked_again")
      assert error == "the summary was cut off at its cap of 8000 tokens twice"

      assert [%{data: %{"reason" => told}}] = events_of_type(session.id, "llm_error")

      assert told ==
               "the compaction failed: the summary was cut off at its cap of 8000 tokens twice; " <>
                 "the conversation is as it was"

      assert Troupe.snapshot(session.id).conversation == before
      assert length(before) == 8

      assert log =~
               "#{session.id} root turn 5 summary cut off again at its cap of 8000 tokens: " <>
                 "not compacted, the conversation is as it was"

      assert_both_counted(session.id, 6)

      restart(session.id)
      assert Troupe.snapshot(session.id).conversation == before
    end
  end

  describe "the first summary call's cap" do
    for {read, cap, words} <- [{80_000, 8_000, 4000}, {50_000, 5_000, 2500}, {20_000, 4_000, 2000}] do
      test "is #{cap} tokens for a conversation of #{read}, and the instruction says so", context do
        read = unquote(read)
        steps = [{:text, "one"}, {:text, "two"}, {:text, "three"}, {:input_tokens, read, {:text, "four"}}]
        %{session: session, fake: fake} = start_session(context, steps: steps ++ [{:text, "the summary"}])
        talk(session.id)
        compact_now(session.id)

        assert [request] = summariser_requests(fake)
        assert request.max_tokens == unquote(cap)
        assert Message.text(List.last(request.messages)) =~ "in at most #{unquote(words)} words"
      end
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
      Enum.filter(
        events,
        &(&1.type == "compacted" or
            (&1.type == "compaction_failed" and is_map(&1.data["stopped"])))
      )

    assert length(billed) == 2
    assert Enum.all?(billed, &(Usage.record(session_id, &1).input_tokens == 100))
  end

  defp summariser_requests(fake),
    do: fake |> Fake.requests() |> Enum.filter(&(&1.system =~ "compress a coding session"))

  defp turn(session_id, text) do
    Troupe.send_input(session_id, text)
    await_state(session_id, [:idle], 10_000)
  end

  defp restart(session_id) do
    agent = Registry.agent_pid(session_id, ["root"])
    ref = Process.monitor(agent)
    Process.exit(agent, :kill)
    assert_receive {:DOWN, ^ref, :process, ^agent, :killed}, 2_000
    await_event(session_id, :agent_restarted)
    await_state(session_id, [:idle])
  end
end
