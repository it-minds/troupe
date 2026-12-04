defmodule Troupe.Worker.StaleWritesTest do
  @moduledoc """
  The agent's `write_file` refuses a file a person changed since the agent read it, on a pod
  as on a laptop (#1349), unless the worker profile says `refuseStaleWrites: false`: the plane
  reads it at every activation and sends it as `refuse_stale_writes`, and a plane that says
  nothing leaves the check on.

  Driven the way a pod is: `session.activate` from the plane, the person's change an
  `fs.upload` through the dispatcher the pod's socket uses, and two turns of a scripted model.
  """

  use Troupe.Worker.SessionCase, async: false

  alias Troupe.Gateway.Dispatch
  alias Troupe.Worker.Plane.Commands

  @moduletag timeout: 60_000

  @steps [
    {:tools, [{"read_file", %{"path" => "plan.md"}}]},
    {:text, "Read it."},
    {:tools, [{"write_file", %{"path" => "plan.md", "content" => "the agent's\n"}}]},
    {:text, "Wrote it."}
  ]

  setup context do
    context = requires_tier(context)
    Application.put_env(:troupe_worker, :session_defaults, activation(context, steps: @steps))
    on_exit(fn -> Application.delete_env(:troupe_worker, :session_defaults) end)
    on_exit(fn -> quieten(context.session_id) end)
    context
  end

  test "a plane that says nothing leaves the check on: the person's change stands", context do
    assert {:ok, %{"activated" => true}} = Commands.handle("session.activate", push(context))

    assert written_over(context) == "the person's\n"
  end

  test "refuseStaleWrites false has the agent write over it", context do
    push = Map.put(push(context), "refuse_stale_writes", false)
    assert {:ok, %{"activated" => true}} = Commands.handle("session.activate", push)

    assert written_over(context) == "the agent's\n"
  end

  # The person puts the file there, the agent reads it, the person changes it, and the agent
  # writes: what the file holds after.
  defp written_over(context) do
    sid = context.session_id
    {:ok, _} = call("fs.upload", %{"session_id" => sid, "path" => "plan.md", "content" => "first\n"})
    :ok = run_turn(sid, "read plan.md")
    {:ok, _} = call("fs.upload", %{"session_id" => sid, "path" => "plan.md", "content" => "the person's\n"})
    :ok = run_turn(sid, "write plan.md")

    {:ok, %{"content" => content}} = call("fs.read", %{"session_id" => sid, "path" => "plan.md"})
    content
  end

  defp push(context) do
    %{
      "session_id" => context.session_id,
      "team" => context.team,
      "epoch" => 1,
      "profile" => "dev",
      "channel" => "stable"
    }
  end

  defp call(method, params) do
    Dispatch.call(method, params, %Dispatch.Context{
      principal: %{"subject" => "ada@example.test"},
      scopes: [:observe, :control],
      connection: self()
    })
  end

  defp quieten(session_id) do
    Troupe.cancel(session_id)
    Troupe.stop_session(session_id)
  catch
    :exit, _ -> :ok
  end
end
