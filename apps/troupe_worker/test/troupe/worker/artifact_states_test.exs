defmodule Troupe.Worker.ArtifactStatesTest do
  @moduledoc """
  The shared state of a session's artifacts at its wake (#1489): what the plane sends with
  the activation as `artifact_states` is laid into the workspace as
  `.troupe/artifacts/<id>/state.json`, one file per artifact, written again at the next wake
  from what the plane holds then, and the file of an artifact no longer sent is removed. It
  is the plane's copy: what the agent writes there stays in the workspace and goes nowhere.
  """

  use Troupe.Worker.SessionCase, async: false

  import ExUnit.CaptureLog

  alias Troupe.Worker.Session.ArtifactStates

  @moduletag timeout: 180_000

  defp state(id, document, version),
    do: %{
      "artifact" => id,
      "title" => "Checklist",
      "document" => document,
      "version" => version,
      "updated_by" => %{"subject" => "bo@example.test", "display_name" => "Bo"},
      "updated_at" => "2026-12-07T10:00:00Z"
    }

  defp wake(context, states) do
    opts = activation(context) ++ [artifact_states: states]
    result = Sessions.activate(context.session_id, opts)
    ExUnit.Callbacks.on_exit(fn -> Troupe.stop_session(context.session_id) end)
    result
  end

  defp read(context, id),
    do: context.workspace |> ArtifactStates.path(id) |> File.read!() |> Jason.decode!()

  test "a wake lays each artifact's state into the workspace, and the next wake lays the plane's again",
       context do
    context = requires_tier(context)

    assert {:ok, _} =
             wake(context, [state("art-one", %{"done" => [1]}, 1), state("art-two", [], 3)])

    assert read(context, "art-one") == state("art-one", %{"done" => [1]}, 1)
    assert read(context, "art-two")["version"] == 3
    assert File.exists?(Path.join(context.workspace, ".troupe/artifacts/art-one/state.json"))

    # The agent's own edit of the file is not the state: the next wake writes the plane's.
    File.write!(ArtifactStates.path(context.workspace, "art-one"), ~s({"document": "mine"}))

    assert {:ok, _} = Sessions.dormant(context.session_id)
    assert {:ok, _} = wake(context, [state("art-one", %{"done" => [1, 2]}, 2)])

    assert read(context, "art-one") == state("art-one", %{"done" => [1, 2]}, 2)
    refute File.exists?(ArtifactStates.path(context.workspace, "art-two"))
  end

  test "an id that would leave its directory is not laid down", context do
    root = Path.join(context.base, "ws-ids")
    File.mkdir_p!(root)

    assert :ok =
             ArtifactStates.lay_down(root, [
               state("../../escape", %{}, 1),
               state("art-ok", %{}, 1),
               %{"x" => 1}
             ])

    assert File.exists?(ArtifactStates.path(root, "art-ok"))

    assert Path.wildcard(Path.join(root, "**/state.json"), match_dot: true) == [
             ArtifactStates.path(root, "art-ok")
           ]

    refute File.exists?(Path.join(context.base, "escape"))

    assert :ok = ArtifactStates.lay_down(root, nil)
    refute File.exists?(ArtifactStates.path(root, "art-ok"))
  end

  test "a state that cannot be encoded is logged and left, the rest written", context do
    root = Path.join(context.base, "ws-unencodable")
    File.mkdir_p!(root)

    log =
      capture_log(fn ->
        assert :ok =
                 ArtifactStates.lay_down(root, [
                   state("art-bad", %{"private" => self()}, 1),
                   state("art-ok", %{}, 1)
                 ])
      end)

    assert log =~ "artifact art-bad's state not laid down"
    refute log =~ "private"
    refute File.exists?(ArtifactStates.path(root, "art-bad"))
    assert File.exists?(ArtifactStates.path(root, "art-ok"))
  end
end
