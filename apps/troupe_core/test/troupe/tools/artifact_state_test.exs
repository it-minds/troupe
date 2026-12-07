defmodule Troupe.Tools.ArtifactStateTest do
  @moduledoc """
  `artifact_state` (#1489): reads an artifact's shared state with no `document`, saves it
  over `version` with one, answers the plane's row to the model as outside text, and says a
  stale version with the state as it is now. Offered only where the host installed a way to
  reach the plane and the session reaches one now: not on a laptop signed in to none.

  `async: false`: it installs where the state is asked (`Troupe.Artifacts`), which is the
  application's environment.
  """

  use ExUnit.Case, async: false

  alias Troupe.Tools.ArtifactState

  setup do
    tools = Application.get_env(:troupe_core, :extra_tools)

    on_exit(fn ->
      Troupe.Artifacts.uninstall()

      if tools,
        do: Application.put_env(:troupe_core, :extra_tools, tools),
        else: Application.delete_env(:troupe_core, :extra_tools)
    end)

    :ok
  end

  defp ctx,
    do: %Troupe.Tool.Ctx{
      session_id: "s-1",
      agent_path: ["root"],
      workspace: nil,
      call_id: "c-1",
      agent_pid: self()
    }

  defp row(document, version),
    do: %{
      "artifact" => "art-1",
      "document" => document,
      "version" => version,
      "updated_by" => %{"subject" => "bo@example.test", "display_name" => "Bo"},
      "updated_at" => "2026-12-07T10:00:00Z"
    }

  # The host as the plane answers it: one document, compare-and-set, every ask sent here too.
  defp install!(document, version) do
    test = self()
    held = :counters.new(1, [])
    :counters.put(held, 1, version)

    :ok =
      Troupe.Artifacts.install_state(fn ask, ctx ->
        send(test, {:asked, ask, ctx.session_id})
        now = :counters.get(held, 1)

        cond do
          not Map.has_key?(ask, "document") ->
            {:ok, row(document, now)}

          ask["version"] == now ->
            :ok = :counters.add(held, 1, 1)
            {:ok, row(ask["document"], now + 1)}

          true ->
            {:error, {:version_mismatch, row(document, now)}}
        end
      end)
  end

  test "is offered only where the host installed a way to reach the state and the session reaches a plane" do
    Troupe.Artifacts.uninstall()
    refute ArtifactState.available?("s-1")

    install!(nil, 0)
    assert ArtifactState in Application.get_env(:troupe_core, :extra_tools)
    assert ArtifactState.outside_text?()

    # A laptop's daemon signed in to no plane: nothing to read, so the tool is not offered.
    :ok =
      Troupe.Artifacts.install(fn _params, _ctx -> {:error, :unused} end,
        ready: fn _id -> false end
      )

    refute ArtifactState.available?("s-1")

    # Signed in, or a pod, which says nothing of being ready.
    :ok =
      Troupe.Artifacts.install(fn _params, _ctx -> {:error, :unused} end,
        ready: fn _id -> true end
      )

    assert ArtifactState.available?("s-1")
    :ok = Troupe.Artifacts.install(fn _params, _ctx -> {:error, :unused} end)
    assert ArtifactState.available?("s-1")
  end

  test "reads with no document, answering the row as JSON" do
    install!(%{"done" => [1]}, 3)

    assert {:ok, text} = ArtifactState.run(%{"artifact" => "art-1"}, ctx())
    assert_received {:asked, %{"artifact" => "art-1"} = ask, "s-1"}
    refute Map.has_key?(ask, "document")
    assert %{"document" => %{"done" => [1]}, "version" => 3} = Jason.decode!(text)
  end

  test "saves with a document over the version it read" do
    install!(%{"done" => [1]}, 3)

    args = %{"artifact" => "art-1", "document" => %{"done" => [1, 2]}, "version" => 3}
    assert {:ok, text} = ArtifactState.run(args, ctx())

    assert_received {:asked,
                     %{"artifact" => "art-1", "document" => %{"done" => [1, 2]}, "version" => 3},
                     "s-1"}

    assert %{"document" => %{"done" => [1, 2]}, "version" => 4} = Jason.decode!(text)
  end

  test "a stale version is refused with the state as it is now, to apply the change to" do
    install!(%{"done" => [1, 5]}, 4)

    args = %{"artifact" => "art-1", "document" => %{"done" => []}, "version" => 2}
    assert {:error, reason} = ArtifactState.run(args, ctx())
    assert reason =~ "not saved: somebody saved this artifact's state since version 2"
    assert reason =~ "save again with version 4"
    assert reason =~ ~s("done": [)
  end

  test "a save without a version, or with no artifact, is refused before anything is asked" do
    install!(nil, 0)

    assert {:error, {:invalid_args, why}} =
             ArtifactState.run(%{"artifact" => "art-1", "document" => %{}}, ctx())

    assert why =~ "names version"
    assert {:error, _missing} = ArtifactState.run(%{}, ctx())
    refute_received {:asked, _, _}
  end

  test "signed out, it says there is no plane to reach" do
    :ok = Troupe.Artifacts.install_state(fn _ask, _ctx -> {:error, :signed_out} end)
    assert {:error, reason} = ArtifactState.run(%{"artifact" => "art-1"}, ctx())
    assert reason =~ "not signed in to a Troupe plane"
  end
end
