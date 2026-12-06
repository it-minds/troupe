defmodule Troupe.Worker.WorkspaceSymlinksTest do
  @moduledoc """
  A workspace that could be archived can be restored (#1453).

  npm writes `node_modules/.bin/esbuild -> ../esbuild/bin/esbuild`. `:erl_tar.create`
  archives such a link without a word, and `:erl_tar.extract` refuses it as
  `:unsafe_symlink`, judging `..` from the root it unpacks into rather than from the
  link's directory: the archive was made and could never be unpacked, and the session
  holding it could not wake. These pin that every link whose target resolves inside the
  root comes back as it was written, that one which leaves the root is left out and
  named, and that the rest of the tree comes back as before.
  """

  use ExUnit.Case, async: false

  alias Troupe.Worker.Session.Workspace

  # Under the system's temporary directory, as a pod's workspace is on its own volume: a
  # checkout on a file system that does not keep modes would hide a mode the restore lost.
  setup do
    tmp = Path.join(System.tmp_dir!(), "troupe-ws-links-#{System.unique_integer([:positive])}")
    root = Path.join(tmp, "workspace")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(tmp) end)
    {:ok, tmp_dir: tmp, root: root, outside: Path.join(tmp, "outside")}
  end

  test "links inside the root come back as written, `..` or absolute; links outside are left out and named",
       %{root: root, outside: outside} do
    write(root, "c/file.txt", "inside", 0o640)
    write(root, "node_modules/esbuild/bin/esbuild", "#!/bin/sh\n", 0o755)
    File.mkdir_p!(Path.join(root, "a"))
    File.mkdir_p!(Path.join(root, "empty"))
    File.mkdir_p!(Path.join(root, "node_modules/.bin"))
    File.write!(outside, "not the workspace's")

    link(root, "a/b", "../c")
    link(root, "node_modules/.bin/esbuild", "../esbuild/bin/esbuild")
    link(root, "d", "../../outside")
    link(root, "inside_abs", Path.join(root, "c/file.txt"))
    link(root, "outside_abs", outside)

    {:ok, compressed, _plain} = Workspace.archive(root)
    :ok = Workspace.erase(root)

    assert {:ok, left_out} = Workspace.restore(compressed, root)
    assert Enum.sort(left_out) == ["d", "outside_abs"]

    assert File.read_link(Path.join(root, "a/b")) == {:ok, "../c"}

    assert File.read_link(Path.join(root, "node_modules/.bin/esbuild")) ==
             {:ok, "../esbuild/bin/esbuild"}

    assert File.read_link(Path.join(root, "inside_abs")) == {:ok, Path.join(root, "c/file.txt")}
    assert File.read!(Path.join(root, "a/b/file.txt")) == "inside"

    assert File.lstat(Path.join(root, "d")) == {:error, :enoent}
    assert File.lstat(Path.join(root, "outside_abs")) == {:error, :enoent}

    assert File.read!(Path.join(root, "node_modules/esbuild/bin/esbuild")) == "#!/bin/sh\n"
    assert mode(root, "node_modules/esbuild/bin/esbuild") == 0o755
    assert mode(root, "c/file.txt") == 0o640
    assert File.ls!(Path.join(root, "empty")) == []
  end

  test "restored into another root, a link to the old root's absolute path points outside the new one",
       %{root: root, tmp_dir: tmp} do
    write(root, "c/file.txt", "inside", 0o644)
    link(root, "inside_abs", Path.join(root, "c/file.txt"))
    link(root, "relative", "c/file.txt")

    {:ok, compressed, _plain} = Workspace.archive(root)
    elsewhere = Path.join(tmp, "elsewhere")

    assert {:ok, ["inside_abs"]} = Workspace.restore(compressed, elsewhere)
    assert File.read_link(Path.join(elsewhere, "relative")) == {:ok, "c/file.txt"}
    assert File.lstat(Path.join(elsewhere, "inside_abs")) == {:error, :enoent}
  end

  test "a link with a name and a target too long for a tar header comes back as written",
       %{root: root, tmp_dir: tmp} do
    deep = Path.join(List.duplicate(String.duplicate("d", 40), 4))
    far = Path.join(List.duplicate(String.duplicate("t", 40), 3))
    target = "../" <> far
    write(root, Path.join(Path.dirname(deep), far), "far", 0o644)
    File.mkdir_p!(Path.join(root, deep))
    link(root, Path.join(deep, String.duplicate("l", 120)), target)

    {:ok, compressed, _plain} = Workspace.archive(root)
    restored = Path.join(tmp, "restored")

    assert {:ok, []} = Workspace.restore(compressed, restored)
    long = Path.join([restored, deep, String.duplicate("l", 120)])
    assert File.read_link(long) == {:ok, target}
    assert File.read!(long) == "far"
  end

  test "a link the archive puts below another link is left out, never made through it",
       %{root: root, tmp_dir: tmp} do
    # Not an archive `archive/1` writes, which never holds an entry below a link; one made
    # by hand, so a link that would land wherever another one points is refused.
    staged = Path.join(tmp, "staged")
    File.mkdir_p!(Path.join(staged, "sub"))
    link(staged, "l", "sub")
    link(staged, "x", "y")

    tar = Path.join(tmp, "by-hand.tar")
    {:ok, handle} = :erl_tar.open(String.to_charlist(tar), [:write])
    :ok = :erl_tar.add(handle, ~c"#{Path.join(staged, "sub")}", ~c"sub", [])
    :ok = :erl_tar.add(handle, ~c"#{Path.join(staged, "l")}", ~c"l", [])
    :ok = :erl_tar.add(handle, ~c"#{Path.join(staged, "x")}", ~c"l/x", [])
    :ok = :erl_tar.close(handle)

    assert {:ok, ["l/x"]} = Workspace.restore(:ezstd.compress(File.read!(tar)), root)
    assert File.read_link(Path.join(root, "l")) == {:ok, "sub"}
    assert File.ls!(Path.join(root, "sub")) == []
  end

  test "a workspace with no links restores as before", %{root: root, tmp_dir: tmp} do
    write(root, "notes.md", "plain", 0o600)
    File.mkdir_p!(Path.join(root, "empty"))

    {:ok, compressed, _plain} = Workspace.archive(root)
    restored = Path.join(tmp, "restored")

    assert {:ok, []} = Workspace.restore(compressed, restored)
    assert File.read!(Path.join(restored, "notes.md")) == "plain"
    assert mode(restored, "notes.md") == 0o600
    assert File.dir?(Path.join(restored, "empty"))
  end

  defp write(root, name, content, mode) do
    path = Path.join(root, name)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
    File.chmod!(path, mode)
  end

  defp link(root, name, target), do: :ok = File.ln_s(target, Path.join(root, name))

  defp mode(root, name) do
    %File.Stat{mode: mode} = File.stat!(Path.join(root, name))
    Bitwise.band(mode, 0o7777)
  end
end
