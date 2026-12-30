defmodule Troupe.Worker.RerunStartTest do
  @moduledoc """
  A rerun's run on a pod: the plane pushes `session.activate` with the source session and
  `reason: rerun`, and the run starts on a copy of the source's files with a log of its own.
  """

  use Troupe.Worker.SessionCase, async: false

  alias Troupe.Worker.Plane.Commands

  @moduletag timeout: 120_000

  setup context do
    context = requires_tier(context)
    child = Troupe.Session.generate_id()
    run_dir = Path.join(context.base, "run")
    File.mkdir_p!(run_dir)

    on_exit(fn ->
      Troupe.stop_session(child)
      Storage.erase(context.store, child)
      Troupe.KMS.adapter().destroy(context.team, child)
    end)

    {:ok, _} = activate(context)
    File.write!(Path.join(context.workspace, "data.csv"), "week,total\n1,10\n")
    for n <- 1..3, do: run_turn(context.session_id, "turn #{n}")
    {:ok, _} = Sessions.dormant(context.session_id)
    {:ok, [_ | _] = archives} = Storage.workspace_archives(context.store, context.session_id)
    {seq, _} = List.last(archives)

    # What the pod reads and forks with, each run in a directory of its own.
    Application.put_env(:troupe_worker, :session_defaults, activation(context, workspace: run_dir))
    on_exit(fn -> Application.delete_env(:troupe_worker, :session_defaults) end)

    Map.merge(context, %{child: child, run_dir: run_dir, seq: seq})
  end

  defp push(context, source \\ nil, extra \\ %{}) do
    source = source || context.session_id

    Commands.handle(
      "session.activate",
      Map.merge(
        %{
          "session_id" => context.child,
          "team" => context.team,
          "epoch" => 1,
          "fork" => %{"parent" => source, "seq" => context.seq, "reason" => "rerun"}
        },
        extra
      )
    )
  end

  # A rerun of a sensitive session is sensitive from its first activation: the mark is in
  # the log before the root agent starts, and the prompt is still the run's to take.
  test "a run sensitive from the start runs its prompt", context do
    extra = %{
      "prompt" => "sum the weeks",
      "sensitive" => %{"at" => "2026-11-28T10:14:00Z", "by" => "ann", "how" => "person"}
    }

    assert {:ok, %{"activated" => true}} = push(context, nil, extra)

    assert eventually(
             fn -> Enum.any?(Troupe.events(context.child), &(&1.type == "turn_ended")) end,
             15_000
           )

    events = Troupe.events(context.child)
    assert Enum.any?(events, &(&1.type == "session_marked_sensitive"))
    assert [input] = Enum.filter(events, &(&1.type == "user_input"))
    assert input.data["text"] == "sum the weeks"
  end

  test "a run starts on the source's files with a log of its own", context do
    assert {:ok, %{"activated" => true}} = push(context)

    assert File.read!(Path.join(context.run_dir, "data.csv")) == "week,total\n1,10\n"

    events = Troupe.replay_from(context.child, 0)
    assert Enum.any?(events, &(&1.type == "session_created"))
    refute Enum.any?(events, &(&1.type == "user_input"))
    refute Enum.any?(events, &(&1.type == "session_forked"))
  end

  test "a run's own files win when it wakes", context do
    assert {:ok, _} = push(context)
    File.write!(Path.join(context.run_dir, "data.csv"), "week,total\n1,10\n2,20\n")
    {:ok, _} = Sessions.dormant(context.child)

    assert {:ok, archives} = Storage.workspace_archives(context.store, context.child)
    assert [{0, _}, {own, _}] = archives
    assert own < context.seq, "the source's seq is the higher one, so a copy under it would win"

    assert {:ok, _} = push(context)
    assert File.read!(Path.join(context.run_dir, "data.csv")) =~ "2,20"
  end

  test "activating it twice copies once", context do
    assert {:ok, _} = push(context)
    File.write!(Path.join(context.run_dir, "data.csv"), "changed")

    assert {:ok, _} = push(context)
    assert File.read!(Path.join(context.run_dir, "data.csv")) == "changed"
  end

  test "a source with no archive fails the activation", context do
    source = Troupe.Session.generate_id()
    on_exit(fn -> Troupe.KMS.adapter().destroy(context.team, source) end)

    assert {:error, error} = push(context, source)
    assert error.data.reason =~ "the session this run starts from has no stored files"
    assert Sessions.whereis(context.child) == nil
  end
end
