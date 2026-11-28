defmodule Troupe.Worker.TurnCostStatusTest do
  @moduledoc """
  What a session has cost, on the plane's row while it works (issue #1050).

  The pod reported status when the root's lifecycle changed, and the cost rode along as
  the projection had it then. A subagent's calls move the cost while the root stands still
  on its `delegate` call, so the row said what the session cost before them until the
  root moved again. The cost now goes out as calls are folded, at most once a few seconds
  apart. Needs the session tier (OpenBao and MinIO), as every `SessionCase` suite does.
  """

  use Troupe.Worker.SessionCase, async: false

  alias Troupe.LLM.Fake
  alias Troupe.Session.Summary

  @moduletag timeout: 120_000

  @brief %{
    "goal" => "wait a while",
    "context" => "none",
    "constraints" => "none",
    "deliverable" => "say when done",
    "do_not" => "none"
  }

  test "a report just after a turn says what the turn cost", context do
    context = requires_tier(context)
    sid = context.session_id

    assert {:ok, _} = activate(context, fake: scripted([{:text, "hello"}]), report: reporter_to(self()))
    :ok = run_turn(sid, "hi")

    cost = Summary.snapshot(sid)["cost_micros"]
    assert cost > 0, "the fake's call is priced"
    assert %{"status" => "idle", "cost_micros" => ^cost} = await_status(&(&1["cost_micros"] == cost))
  end

  test "a subagent's calls reach the row while the root waits on its delegation", context do
    context = requires_tier(context)
    sid = context.session_id

    # The root delegates; the subagent answers after the root's last lifecycle report has
    # gone, and then runs a command long enough for the root to stand still on its
    # `delegate` well past the cost's report interval.
    fake =
      scripted([
        {:tools, [{"delegate", %{"agent" => "general"} |> Map.merge(@brief)}]},
        {:delay, 1_500, {:tools, [{"shell", %{"command" => "sleep 9"}}]}},
        {:text, "waited"},
        {:text, "done"}
      ])

    assert {:ok, _} = activate(context, fake: fake, report: reporter_to(self()))
    Troupe.send_input(sid, "delegate the wait")

    # The subagent's first call is in the log, and the root is acting on its delegation.
    eventually(fn -> Fake.call_count(fake) >= 2 and child_answered?(sid) end, 15_000)
    cost = Summary.snapshot(sid)["cost_micros"]

    report = await_status(&(&1["cost_micros"] == cost), 8_000)
    assert report["status"] == "acting", "said while the root still waits: #{inspect(report)}"
  end

  # -- helpers ----------------------------------------------------------------

  defp child_answered?(sid) do
    sid
    |> Troupe.replay_from(0)
    |> Enum.any?(&(&1.type == "llm_response" and &1.agent != ["root"]))
  end

  defp scripted(steps) do
    start_supervised!(
      Supervisor.child_spec({Fake, steps: steps, default: {:text, "done"}},
        id: {Fake, System.unique_integer([:positive])}
      )
    )
  end

  defp await_status(predicate, timeout \\ 15_000) do
    receive do
      {:sealed, %{"type" => "session.status"} = report} ->
        if predicate.(report), do: report, else: await_status(predicate, timeout)

      {:sealed, _other} ->
        await_status(predicate, timeout)
    after
      timeout -> flunk("no matching session.status within #{timeout}ms")
    end
  end
end
