defmodule Troupe.Tools.FileToolsTest do
  use ExUnit.Case, async: true

  alias Troupe.Tool.Ctx
  alias Troupe.Tools
  alias Troupe.Tools.{EditFile, Glob, Grep, ListFiles, ReadFile, WriteFile}
  alias Troupe.Workspace

  setup do
    root = Path.join(System.tmp_dir!(), "troupe-files-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    {:ok, workspace} = Workspace.new(root)

    ctx = %Ctx{
      session_id: "test",
      agent_path: ["root"],
      workspace: workspace,
      call_id: "call_1",
      agent_pid: self(),
      config: %Troupe.Config{}
    }

    %{root: root, ctx: ctx, workspace: workspace}
  end

  describe "edit_file" do
    test "replaces a unique string", %{root: root, ctx: ctx} do
      File.write!(Path.join(root, "a.txt"), "one\ntwo\nthree\n")

      assert {:ok, message} =
               EditFile.run(
                 %{"path" => "a.txt", "old_string" => "two", "new_string" => "TWO"},
                 ctx
               )

      assert message =~ "Edited a.txt"
      assert File.read!(Path.join(root, "a.txt")) == "one\nTWO\nthree\n"
    end

    test "fails on zero matches and changes nothing", %{root: root, ctx: ctx} do
      File.write!(Path.join(root, "a.txt"), "one\ntwo\n")

      assert {:error, {:no_match, "nope"}} =
               EditFile.run(
                 %{"path" => "a.txt", "old_string" => "nope", "new_string" => "x"},
                 ctx
               )

      assert File.read!(Path.join(root, "a.txt")) == "one\ntwo\n"
    end

    test "fails on multiple matches and changes nothing", %{root: root, ctx: ctx} do
      File.write!(Path.join(root, "a.txt"), "dup\ndup\n")

      assert {:error, {:multiple_matches, 2, "dup"}} =
               EditFile.run(%{"path" => "a.txt", "old_string" => "dup", "new_string" => "x"}, ctx)

      assert File.read!(Path.join(root, "a.txt")) == "dup\ndup\n"
    end

    test "keeps CRLF line endings", %{root: root, ctx: ctx} do
      path = Path.join(root, "crlf.txt")
      File.write!(path, "alpha\r\nbeta\r\ngamma\r\n")

      # The model sends LF, as models do; the file must not be converted.
      assert {:ok, _} =
               EditFile.run(
                 %{"path" => "crlf.txt", "old_string" => "beta", "new_string" => "BETA\ndelta"},
                 ctx
               )

      contents = File.read!(path)
      assert contents == "alpha\r\nBETA\r\ndelta\r\ngamma\r\n"
      refute contents =~ ~r/(?<!\r)\n/
    end

    test "matches a multi-line needle sent with LF against a CRLF file", %{root: root, ctx: ctx} do
      path = Path.join(root, "crlf.txt")
      File.write!(path, "def a do\r\n  :ok\r\nend\r\n")

      assert {:ok, _} =
               EditFile.run(
                 %{
                   "path" => "crlf.txt",
                   "old_string" => "def a do\n  :ok\nend",
                   "new_string" => "def a do\n  :done\nend"
                 },
                 ctx
               )

      assert File.read!(path) == "def a do\r\n  :done\r\nend\r\n"
    end

    test "keeps LF line endings on an LF file", %{root: root, ctx: ctx} do
      path = Path.join(root, "lf.txt")
      File.write!(path, "alpha\nbeta\n")

      assert {:ok, _} =
               EditFile.run(
                 %{"path" => "lf.txt", "old_string" => "beta", "new_string" => "BETA"},
                 ctx
               )

      assert File.read!(path) == "alpha\nBETA\n"
    end

    test "rejects a path outside the workspace before reading", %{ctx: ctx} do
      assert {:error, {:outside_workspace, _}} =
               EditFile.run(
                 %{"path" => "../escape.txt", "old_string" => "a", "new_string" => "b"},
                 ctx
               )
    end
  end

  describe "read_file" do
    test "numbers lines and honours a range", %{root: root, ctx: ctx} do
      File.write!(Path.join(root, "n.txt"), Enum.map_join(1..20, "\n", &"line #{&1}"))

      assert {:ok, all} = ReadFile.run(%{"path" => "n.txt"}, ctx)
      assert all =~ "1\tline 1"
      assert all =~ "20\tline 20"

      assert {:ok, ranged} = ReadFile.run(%{"path" => "n.txt", "offset" => 5, "limit" => 3}, ctx)
      assert ranged =~ "(lines 5-7 of 20)"
      assert ranged =~ "5\tline 5"
      refute ranged =~ "8\tline 8"
    end

    test "caps very large output and says so", %{root: root, ctx: ctx} do
      File.write!(
        Path.join(root, "big.txt"),
        (String.duplicate("x", 200) <> "\n") |> String.duplicate(500)
      )

      ctx = %{ctx | config: %Troupe.Config{tool_output_limit: 2_000}}

      assert {:ok, output} = ReadFile.run(%{"path" => "big.txt"}, ctx)
      assert output =~ "truncated"
      assert byte_size(output) < 3_000
    end

    test "a missing file is a readable error", %{ctx: ctx} do
      assert {:error, {:enoent, _}} = ReadFile.run(%{"path" => "nope.txt"}, ctx)
    end

    # #1594: a zip handed to the session is read by the agent as one line naming its size,
    # not as its bytes drawn as characters, line by line.
    test "a file that is not text is named with its size, not rendered", %{root: root, ctx: ctx} do
      File.write!(Path.join(root, "export.zip"), <<0x50, 0x4B, 0x03, 0x04, 0xFF, 0xFE, 0x00, 0x0A, 0xC3>>)

      assert {:ok, "export.zip is not text: 9 bytes; use the shell to work on it"} =
               ReadFile.run(%{"path" => "export.zip", "offset" => 1, "limit" => 2}, ctx)

      File.write!(Path.join(root, "one.bin"), <<0xFF>>)
      assert {:ok, "one.bin is not text: 1 byte; use the shell to work on it"} = ReadFile.run(%{"path" => "one.bin"}, ctx)
    end
  end

  describe "write_file" do
    test "creates parent directories", %{root: root, ctx: ctx} do
      assert {:ok, _} = WriteFile.run(%{"path" => "a/b/c.txt", "content" => "hello"}, ctx)
      assert File.read!(Path.join(root, "a/b/c.txt")) == "hello"
    end

    test "announces the write to the watcher before touching disk", %{ctx: ctx} do
      ctx = %{ctx | watcher: self()}
      assert {:ok, _} = WriteFile.run(%{"path" => "w.txt", "content" => "body"}, ctx)

      expected = Troupe.Watch.content_hash("body")
      assert_received {:expect_write, _path, ^expected}
    end
  end

  # #1349: a file the agent read and somebody changed since is not written over; the tool
  # says what it holds now, which then counts as read.
  describe "a write after somebody else's change" do
    setup %{root: root, ctx: ctx} do
      File.write!(Path.join(root, "plan.md"), "one\ntwo\n")
      assert {:ok, _} = ReadFile.run(%{"path" => "plan.md"}, ctx)
      File.write!(Path.join(root, "plan.md"), "one\ntwo\nthe person's line\n")
      :ok
    end

    test "edit_file is refused with the file as it is now, and goes through from it", %{root: root, ctx: ctx} do
      ctx = %{ctx | watcher: self()}
      edit = %{"path" => "plan.md", "old_string" => "two", "new_string" => "TWO"}

      assert {:error, refused} = EditFile.run(edit, ctx)
      assert refused =~ "plan.md changed since you last read it, so nothing was written"
      assert refused =~ "one\ntwo\nthe person's line\n"
      assert File.read!(Path.join(root, "plan.md")) == "one\ntwo\nthe person's line\n"
      refute_received {:expect_write, _path, _hash}

      assert {:ok, _} = EditFile.run(edit, ctx)
      assert File.read!(Path.join(root, "plan.md")) == "one\nTWO\nthe person's line\n"
    end

    test "write_file is refused too, and the agent's own write is what it read next", %{root: root, ctx: ctx} do
      assert {:error, refused} = WriteFile.run(%{"path" => "plan.md", "content" => "mine"}, ctx)
      assert refused =~ "changed since you last read it"
      assert File.read!(Path.join(root, "plan.md")) == "one\ntwo\nthe person's line\n"

      assert {:ok, _} = WriteFile.run(%{"path" => "plan.md", "content" => "mine"}, ctx)
      assert {:ok, _} = EditFile.run(%{"path" => "plan.md", "old_string" => "mine", "new_string" => "ours"}, ctx)
      assert File.read!(Path.join(root, "plan.md")) == "ours"
    end

    test "a file too large to show is refused by its size and hash, to be read again", %{ctx: ctx} do
      ctx = %{ctx | config: %Troupe.Config{tool_output_limit: 8}}

      assert {:error, refused} = WriteFile.run(%{"path" => "plan.md", "content" => "mine"}, ctx)
      assert refused =~ "It is 26 bytes now (sha256:"
      assert refused =~ "Read it again with read_file before you write."
      refute refused =~ "the person's line"

      # Not shown, so not read: refused again until it is.
      assert {:error, _again} = WriteFile.run(%{"path" => "plan.md", "content" => "mine"}, ctx)
      assert {:ok, _} = ReadFile.run(%{"path" => "plan.md"}, ctx)
      assert {:ok, _} = WriteFile.run(%{"path" => "plan.md", "content" => "mine"}, ctx)
    end

    test "a file removed since is refused once, then made anew", %{root: root, ctx: ctx} do
      File.rm!(Path.join(root, "plan.md"))

      assert {:error, refused} = WriteFile.run(%{"path" => "plan.md", "content" => "anew"}, ctx)
      assert refused =~ "plan.md was removed since you last read it"
      refute File.exists?(Path.join(root, "plan.md"))

      assert {:ok, _} = WriteFile.run(%{"path" => "plan.md", "content" => "anew"}, ctx)
      assert File.read!(Path.join(root, "plan.md")) == "anew"
    end

    test "refuse_stale_writes: false writes over it as before", %{root: root, ctx: ctx} do
      ctx = %{ctx | config: %Troupe.Config{refuse_stale_writes: false}}

      assert {:ok, _} = WriteFile.run(%{"path" => "plan.md", "content" => "mine"}, ctx)
      assert File.read!(Path.join(root, "plan.md")) == "mine"
    end

    test "another agent's read is its own", %{root: root, ctx: ctx} do
      other = %{ctx | agent_path: ["root", "helper"]}

      assert {:ok, _} = WriteFile.run(%{"path" => "plan.md", "content" => "the helper's"}, other)
      assert File.read!(Path.join(root, "plan.md")) == "the helper's"
    end
  end

  describe "list_files" do
    test "globs and skips ignored paths", %{root: root, ctx: ctx} do
      File.write!(Path.join(root, ".gitignore"), "_build/\n*.beam\n")
      File.mkdir_p!(Path.join(root, "lib"))
      File.mkdir_p!(Path.join(root, "_build"))
      File.write!(Path.join(root, "lib/a.ex"), "")
      File.write!(Path.join(root, "lib/b.beam"), "")
      File.write!(Path.join(root, "_build/c.ex"), "")

      assert {:ok, output} = ListFiles.run(%{"pattern" => "**/*"}, ctx)
      assert output =~ "lib/a.ex"
      refute output =~ "b.beam"
      refute output =~ "_build"
    end

    # The workspace path starts the glob, and only the pattern after it may be read as
    # one: a checkout at `app[1]` must not be searched as `app1`.
    test "a workspace path with glob characters in it is searched literally", %{
      root: root,
      ctx: ctx
    } do
      odd = Path.join(root, "app[1]{a,b}")
      File.mkdir_p!(Path.join(odd, "lib"))
      File.write!(Path.join(odd, "lib/a.ex"), "def hello, do: :world\n")
      ctx = %{ctx | workspace: Workspace.new!(odd)}

      assert {:ok, "lib/a.ex"} = ListFiles.run(%{"pattern" => "**/*.ex"}, ctx)
      assert {:ok, "lib/a.ex"} = Glob.run(%{"pattern" => "**/*.ex"}, ctx)

      assert Tools.execute(Troupe.Tools.Grep, %{"pattern" => "def hello"}, ctx).content =~
               "lib/a.ex:1:"
    end
  end

  describe "grep" do
    test "finds matches with the built-in scanner", %{root: root, ctx: ctx} do
      File.mkdir_p!(Path.join(root, "lib"))
      File.write!(Path.join(root, "lib/a.ex"), "defmodule A do\n  def hello, do: :world\nend\n")
      File.write!(Path.join(root, "lib/b.ex"), "defmodule B do\nend\n")

      # Exercise the fallback explicitly: the ripgrep path is what CI machines take,
      # and the built-in one is what a clean single-binary install takes.
      assert {:ok, output} =
               Tools.execute(Troupe.Tools.Grep, %{"pattern" => "def hello"}, ctx)
               |> then(&{:ok, &1.content})

      assert output =~ "lib/a.ex:2:"
      refute output =~ "lib/b.ex"
    end

    test "an invalid regex is a readable error, not a crash", %{ctx: ctx} do
      result = Tools.execute(Troupe.Tools.Grep, %{"pattern" => "("}, ctx)
      refute result.ok?
    end

    # Decision 776: a model told "No matches." for a search of the very file that holds
    # them answers wrongly with confidence, as the first standard bench's large_log did.
    test "a path naming one file searches that file, with ripgrep and without", %{
      root: root,
      ctx: ctx
    } do
      File.mkdir_p!(Path.join(root, "logs"))

      File.write!(
        Path.join(root, "logs/service.log"),
        "INFO ok\nERROR code=E1042 timed out\nWARN code=E1042 slow\nERROR code=E2001 rejected\n"
      )

      args = %{"path" => "logs/service.log", "pattern" => "ERROR.*E1042"}

      for rg <- Enum.uniq([nil, System.find_executable("rg")]) do
        assert {:ok, output} = Grep.search(args, ctx, rg)

        assert output ==
                 "1 matching line in 1 file:\nlogs/service.log:2:ERROR code=E1042 timed out",
               inspect(rg)
      end
    end

    # Decision 777: asked how many of a log's lines matched, a model shown 53 of them
    # counted 60, three runs in three.
    test "the answer starts with how many lines matched in how many files", %{
      root: root,
      ctx: ctx
    } do
      File.mkdir_p!(Path.join(root, "lib"))
      File.write!(Path.join(root, "lib/a.ex"), "needle\nhay\nneedle\n")
      File.write!(Path.join(root, "lib/b.ex"), "needle\n")
      File.write!(Path.join(root, "many.log"), String.duplicate("needle\n", 250))

      for rg <- Enum.uniq([nil, System.find_executable("rg")]) do
        assert {:ok,
                "3 matching lines in 2 files:\nlib/a.ex:1:needle\nlib/a.ex:3:needle\nlib/b.ex:1:needle"} =
                 Grep.search(%{"pattern" => "needle", "path" => "lib"}, ctx, rg)

        assert {:ok, many} = Grep.search(%{"pattern" => "needle", "path" => "many.log"}, ctx, rg)
        [first | shown] = String.split(many, "\n")
        assert length(shown) == 200

        # The built-in scan counts every match and shows the first 200; ripgrep stops a
        # file at 200, so it says there may be more.
        assert first in [
                 "250 matching lines in 1 file; the first 200 follow:",
                 "200 matching lines in 1 file, and more in a file that reached 200:"
               ]

        if rg == nil, do: assert(first == "250 matching lines in 1 file; the first 200 follow:")
      end
    end

    test "a glob that matches no file says which glob it was", %{root: root, ctx: ctx} do
      File.mkdir_p!(Path.join(root, "lib"))
      File.write!(Path.join(root, "lib/cart.exs"), "def line_total(x), do: x\n")

      for rg <- Enum.uniq([nil, System.find_executable("rg")]) do
        assert {:ok, "No matches in files matching **/*.ex."} =
                 Grep.search(
                   %{"pattern" => "line_total", "glob" => "**/*.ex"},
                   ctx,
                   rg
                 )

        assert {:ok, "1 matching line in 1 file:\nlib/cart.exs:1:def line_total(x), do: x"} =
                 Grep.search(
                   %{"pattern" => "line_total", "glob" => "**/*.exs"},
                   ctx,
                   rg
                 )
      end
    end
  end
end
