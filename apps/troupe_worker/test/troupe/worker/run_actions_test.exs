defmodule Troupe.Worker.RunActionsTest do
  @moduledoc """
  What a trigger's run says it did: the calls its agents made, counted by server and tool
  and by how each ended, with its status and with its dormancy; and that a run whose
  prompt was never run says that.
  """

  use Troupe.Worker.SessionCase, async: false

  alias Troupe.LLM.Fake

  @moduletag timeout: 180_000

  @origin %{"kind" => "trigger", "trigger" => "nightly"}
  @finished %{
    "summary" => "looked",
    "ran" => "nothing",
    "passed" => "n/a",
    "unverified" => "n/a",
    "needs" => "n/a"
  }

  defp scripted(steps), do: start_supervised!({Fake, steps: steps, default: {:text, "done"}})

  defp await_responses(session_id, count) do
    eventually(
      fn ->
        Enum.count(Troupe.replay_from(session_id, 0), &(&1.type == "llm_response")) >= count
      end,
      15_000
    )
  end

  defp await_type(session_id, type) do
    eventually(fn -> Enum.any?(Troupe.replay_from(session_id, 0), &(&1.type == type)) end, 15_000)
  end

  defp reports(test), do: fn report -> send(test, {:report, report}) end

  defp dormant_payload do
    receive do
      {:report, %{"type" => "session.dormant"} = payload} -> payload
    after
      20_000 -> flunk("no session.dormant")
    end
  end

  defp looks,
    do: [
      {:tools, [{"list_files", %{}}, {"read_file", %{"path" => "absent.txt"}}]},
      {:text, "done"}
    ]

  defp counts(actions), do: Map.new(actions, &{&1["tool"], {&1["ok"], &1["failed"]}})

  test "a trigger's session reports its counts with its end, and a woken one does not count twice",
       context do
    context = requires_tier(context)
    fake = scripted(looks())

    assert {:ok, _} =
             activate(context,
               fake: fake,
               prompt: "look",
               origin: @origin,
               report: reports(self())
             )

    await_responses(context.session_id, 2)
    assert {:ok, _} = Sessions.dormant(context.session_id)

    first = dormant_payload()
    assert counts(first["actions"]) == %{"list_files" => {1, 0}, "read_file" => {0, 1}}
    refute Map.has_key?(first, "never_ran")

    assert {:ok, _} =
             activate(context, fake: fake, epoch: 2, origin: @origin, report: reports(self()))

    assert {:ok, _} = Sessions.dormant(context.session_id)
    assert dormant_payload()["actions"] == first["actions"]
  end

  test "a person's session sends none", context do
    context = requires_tier(context)
    fake = scripted(looks())

    assert {:ok, _} = activate(context, fake: fake, prompt: "look", report: reports(self()))
    await_responses(context.session_id, 2)
    assert {:ok, _} = Sessions.dormant(context.session_id)

    refute Map.has_key?(dormant_payload(), "actions")
  end

  test "a sensitive run sends counts and no finish", context do
    context = requires_tier(context)
    fake = scripted([{:tools, [{"list_files", %{}}]}, {:tools, [{"finish", @finished}]}])

    assert {:ok, _} =
             activate(context,
               fake: fake,
               prompt: "look",
               origin: @origin,
               report: reports(self()),
               sensitive_rules: %{"markedBy" => ["list_files"], "deny" => ["web_fetch"]}
             )

    await_type(context.session_id, "agent_done")
    assert {:ok, _} = Sessions.dormant(context.session_id)
    payload = dormant_payload()

    assert payload["sensitive_at"]
    assert counts(payload["actions"])["list_files"] == {1, 0}
    refute Map.has_key?(payload, "finish")
  end

  test "a session that slept on its idle timer with no turn says never_ran; a drained one does not",
       context do
    context = requires_tier(context)
    fake = scripted([{:text, "unused"}])

    assert {:ok, _} =
             activate(context,
               fake: fake,
               origin: @origin,
               report: reports(self()),
               dormant_after_ms: 500
             )

    assert dormant_payload()["never_ran"] == true

    other = requires_tier(%{context | session_id: context.session_id <> "-drained"})
    assert {:ok, _} = activate(other, fake: fake, origin: @origin, report: reports(self()))
    assert {:ok, _} = Sessions.dormant(other.session_id)
    refute Map.has_key?(dormant_payload(), "never_ran")
    assert Fake.call_count(fake) == 0
  end
end
