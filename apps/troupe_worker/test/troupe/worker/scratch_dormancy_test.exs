defmodule Troupe.Worker.ScratchDormancyTest do
  @moduledoc """
  A document shown beside the chat survives a sleep (issue #1543).

  Dormancy erases the directory beside the log, scratchpad and all, and a wake or a read
  from storage brings back the log alone. The documents come back from the log's calls,
  so after a wake on the same pod, on another one, and on a read that wakes nothing, the
  list, `fs.read` and `patch` agree on the last version.
  """

  use Troupe.Worker.SessionCase, async: false

  alias Troupe.Gateway.Dispatch
  alias Troupe.Scratch
  alias Troupe.Worker.Session.Reader

  @moduletag timeout: 180_000

  @plan Enum.map_join(1..12, "", &"#{&1}. Step #{&1} of the migration.\n")
  @revised String.replace(@plan, "3. Step 3 of", "3. Step 3, in batches, of")

  test "wakes on the same pod with the document readable and revisable", context do
    context = requires_tier(context)
    shown_patched_dormant(context)

    assert {:ok, _} =
             activate(context,
               epoch: 2,
               steps: [patch("plan.md", nil, "13. Count the rows."), {:text, "revised"}]
             )

    agree(context, @revised, 2)

    run_turn(context.session_id, "add the count")
    refute failed_patch?(context.session_id)
    agree(context, @revised <> "13. Count the rows.", 3)
  end

  test "wakes on another pod with the document readable and revisable", context do
    context = requires_tier(context)
    shown_patched_dormant(context)

    elsewhere = Path.join(context.base, "pod-two")

    assert {:ok, _} =
             activate(context,
               workspace: Path.join(elsewhere, "workspace"),
               state_dir: Path.join(elsewhere, "state"),
               epoch: 2,
               steps: [patch("plan.md", "1. Step 1 of", "1. First step of"), {:text, "revised"}]
             )

    agree(context, @revised, 2)

    run_turn(context.session_id, "reword the first step")
    refute failed_patch?(context.session_id)
    agree(context, String.replace(@revised, "1. Step 1 of", "1. First step of"), 3)
  end

  test "a read from storage lists and reads the document, waking nothing", context do
    context = requires_tier(context)
    shown_patched_dormant(context)

    assert {:ok, %{source: :storage}} =
             Reader.open(context.session_id,
               team: context.team,
               epoch: 1,
               store: context.store,
               state_dir: context.state_dir,
               workspace: context.workspace
             )

    agree(context, @revised, 2)
    assert Sessions.whereis(context.session_id) == nil
  end

  # -- helpers ----------------------------------------------------------------

  # A document shown, revised, and the session put to sleep: the scratchpad's directory
  # goes with the log.
  defp shown_patched_dormant(context) do
    assert {:ok, _} =
             activate(context,
               steps: [
                 show("plan.md", "Migration plan", @plan),
                 patch("plan.md", "3. Step 3 of", "3. Step 3, in batches, of"),
                 {:text, "plan.md is revised."}
               ]
             )

    run_turn(context.session_id, "write the plan, then revise it")
    dir = Scratch.dir(context.session_id)
    assert File.read!(Path.join(dir, "plan.md")) == @revised

    assert {:ok, _} = Sessions.dormant(context.session_id)
    refute File.exists?(dir)
  end

  # The list, `fs.read` as a client reads it and the file the agent reads all say the
  # same last version.
  defp agree(context, content, version) do
    hash = Scratch.hash(content)

    assert [%{name: "plan.md", version: ^version, hash: ^hash} = document] =
             Scratch.list(context.session_id)

    refute Map.has_key?(document, :lost)

    assert {:ok, %{"content" => ^content, "hash" => ^hash}} =
             Dispatch.call(
               "fs.read",
               %{"session_id" => context.session_id, "path" => "scratch:/plan.md"},
               %Dispatch.Context{
                 principal: %{"subject" => "someone@example.test"},
                 scopes: [:observe],
                 connection: self()
               }
             )

    assert {:ok, path} = Scratch.readable(context.session_id, "scratch:/plan.md")
    assert File.read!(path) == content
  end

  defp failed_patch?(session_id) do
    session_id
    |> Troupe.replay_from(0)
    |> Enum.any?(&(&1.type == "tool_call_completed" and &1.data["name"] == "patch" and not &1.data["ok"]))
  end

  defp show(name, title, content),
    do: {:tools, [{"show", %{"name" => name, "title" => title, "content" => content}}]}

  defp patch(name, old, new) do
    args = %{"name" => name, "new_string" => new}
    {:tools, [{"patch", if(old, do: Map.put(args, "old_string", old), else: args)}]}
  end
end
