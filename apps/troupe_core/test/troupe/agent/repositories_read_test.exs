defmodule Troupe.Agent.RepositoriesReadTest do
  @moduledoc """
  Issue #1538: the repositories a session holds, asked of a root agent that is preparing a
  turn. A root preparing a turn answers no call until it is done, and a pod's first turn
  can take longer to prepare than the read waits; the read is then answered from the log,
  as for a session whose tree is not up, rather than exiting in whoever asked.

  `async: false`: the step that makes the preparation slow, the check of the session's
  memory, is installed for the whole VM.
  """

  use Troupe.SessionCase, async: false

  alias Troupe.Session.PlaneMemory

  setup do
    on_exit(fn -> Application.delete_env(:troupe_core, :plane_memory_check) end)
  end

  test "a root still preparing past the read's limit is answered from the log", context do
    %{session: session} = start_session(context, steps: [{:text, "one"}])
    sid = session.id
    :ok = Troupe.subscribe(sid)

    widgets = %{"repository" => "example-org/widgets", "path" => ".", "ref" => "main"}

    :ok =
      Troupe.set_repositories(sid, %{
        "action" => "attached",
        "repository" => "example-org/widgets",
        "path" => ".",
        "repositories" => [widgets]
      })

    await_event(sid, :session_repository_changed)

    # The turn's preparation waits here until the test lets it go: past the read's limit.
    test = self()

    :ok =
      PlaneMemory.install_check(fn _session_id, _held ->
        send(test, {:preparing, self()})

        receive do
          :go -> {:ok, :current}
        after
          30_000 -> {:ok, :current}
        end
      end)

    Troupe.send_input(sid, "hello")
    assert_receive {:preparing, preparing}, 5_000

    assert Troupe.repositories(sid) == [widgets]

    send(preparing, :go)
    await_event(sid, :turn_ended)

    # And asked of the root again once it is at rest.
    assert Troupe.repositories(sid) == [widgets]
  end
end
