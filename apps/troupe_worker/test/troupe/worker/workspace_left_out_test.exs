defmodule Troupe.Worker.WorkspaceLeftOutTest do
  @moduledoc """
  A session whose workspace holds npm's links wakes, and one told what its workspace came
  back without (#1453).

  The archive is made by the session going to sleep, as on a pod; the wake is a second
  activation. A link whose target leaves the workspace is left out of the tree, and the
  session's log says so once, as a `config_note` under its root: the next archive does not
  hold the link, so the wake after says nothing.
  """

  use Troupe.Worker.SessionCase, async: false

  @moduletag timeout: 120_000

  test "a dormant session with links inside and outside its workspace wakes, and is told once",
       context do
    context = requires_tier(context)
    assert {:ok, _} = activate(context)

    root = context.workspace
    File.mkdir_p!(Path.join(root, "node_modules/esbuild/bin"))
    File.mkdir_p!(Path.join(root, "node_modules/.bin"))
    File.write!(Path.join(root, "node_modules/esbuild/bin/esbuild"), "#!/bin/sh\n")
    :ok = File.ln_s("../esbuild/bin/esbuild", Path.join(root, "node_modules/.bin/esbuild"))
    :ok = File.ln_s("../../elsewhere", Path.join(root, "away"))
    assert {:ok, _} = Sessions.dormant(context.session_id)

    assert {:ok, _} = activate(context, epoch: 2)

    assert File.read_link(Path.join(root, "node_modules/.bin/esbuild")) ==
             {:ok, "../esbuild/bin/esbuild"}

    assert File.lstat(Path.join(root, "away")) == {:error, :enoent}

    assert [note] = notes(context)

    assert note.data["message"] ==
             "The workspace came back without 1 symlink: away. " <>
               "A symlink is put back only where it points inside the workspace."

    assert {:ok, _} = Sessions.dormant(context.session_id)
    assert {:ok, _} = activate(context, epoch: 3)
    assert [^note] = notes(context)
  end

  defp notes(context) do
    context.session_id
    |> Troupe.events()
    |> Enum.filter(&(&1.type == "config_note" and &1.data["key"] == "workspace"))
  end
end
