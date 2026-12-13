defmodule Troupe.Gateway.FilesTest do
  @moduledoc """
  What a client sees when the working tree changes.

  The done item is a latency and an agreement: a file created by `shell` reaches every
  subscriber as `fs_changed` within a second, and `fs.read` returns the same hash. Both
  are measured here against a real shell command, because the case that matters is the
  one no tool call announces — `shell` runs arbitrary commands and cannot say in advance
  what they will touch.
  """

  use ExUnit.Case, async: false

  alias Troupe.Gateway.Dispatch
  alias Troupe.Protocol.Digest
  alias Troupe.Protocol.Event
  alias Troupe.Watch.FileSystemBackend

  @moduletag timeout: 60_000

  # Two of these claims are the native watcher's: an event inside a second, and a
  # deletion reported at all. A machine without `inotifywait` gets the polling backend,
  # which scans once a second and reports no deletions, so there those two are skipped
  # and say why. CI installs inotify-tools, so they run there, and a runner that lost it
  # fails them rather than skipping.
  @on_ci System.get_env("CI") == "true"
  @native_watcher FileSystemBackend.available?(System.tmp_dir!()) or @on_ci
  @native_only if(@native_watcher, do: [], else: [skip: "needs the native watcher (inotifywait)"])

  setup_all do
    unless @native_watcher do
      IO.puts(:stderr, """

      SKIPPED: 2 tests of #{inspect(__MODULE__)}: no inotifywait, so fs_changed comes from the
      polling backend. Install inotify-tools to run them.
      """)
    end

    :ok
  end

  setup do
    unique = System.unique_integer([:positive])
    base = Path.join(System.tmp_dir!(), "troupe-fs-#{unique}")
    workspace = Path.join(base, "workspace")
    state_dir = Path.join(base, "state")
    File.mkdir_p!(workspace)
    File.mkdir_p!(state_dir)
    on_exit(fn -> File.rm_rf!(base) end)

    fake = start_supervised!({Troupe.LLM.Fake, steps: [], default: {:text, "done"}})

    {:ok, session} =
      Troupe.start_session(
        workspace: workspace,
        fake: fake,
        config_overrides: [
          provider: "fake",
          model: "fake-model",
          auto_approve: true,
          state_dir: state_dir,
          fs_events: true,
          fs_debounce_ms: 50
        ]
      )

    on_exit(fn -> Troupe.stop_session(session.id) end)

    %{session: session, workspace: workspace, state_dir: state_dir}
  end

  @tag @native_only
  test "a file written by shell reaches subscribers as fs_changed within a second", context do
    Troupe.subscribe(context.session.id)
    started = System.monotonic_time(:millisecond)

    {_output, 0} =
      System.cmd("/bin/sh", ["-c", "echo 'written by a shell command' > from-shell.txt"],
        cd: context.workspace,
        stderr_to_stdout: true
      )

    event = await_fs_changed(context.session.id, "from-shell.txt")
    elapsed = System.monotonic_time(:millisecond) - started

    assert elapsed < 1_000, "fs_changed took #{elapsed}ms, the done item allows 1000"
    assert event.data["size"] == byte_size("written by a shell command\n")
    assert event.data["hash"] =~ "sha256:"

    # Durable, so a client that was not attached at the time still learns about it.
    assert event.seq
    assert Enum.any?(Troupe.replay_from(context.session.id, 0), &(&1.type == "fs_changed"))
  end

  test "fs.read returns the same hash the event carried", context do
    Troupe.subscribe(context.session.id)

    {_output, 0} =
      System.cmd("/bin/sh", ["-c", "printf 'exactly these bytes' > agreed.txt"],
        cd: context.workspace,
        stderr_to_stdout: true
      )

    event = await_fs_changed(context.session.id, "agreed.txt")

    assert {:ok, result} =
             Dispatch.call("fs.read", %{"session_id" => context.session.id, "path" => "agreed.txt"}, context(:observe))

    assert result["content"] == "exactly these bytes"
    assert result["hash"] == event.data["hash"]
    assert result["size"] == event.data["size"]
  end

  test "fs.list shows the tree, and paths outside it are forbidden", context do
    File.mkdir_p!(Path.join(context.workspace, "lib"))
    File.write!(Path.join(context.workspace, "lib/a.ex"), "defmodule A do end")
    File.write!(Path.join(context.workspace, "README.md"), "# hello")

    assert {:ok, result} =
             Dispatch.call("fs.list", %{"session_id" => context.session.id}, context(:observe))

    names = Enum.map(result["entries"], & &1["name"])
    assert "README.md" in names
    assert "lib" in names
    assert Enum.find(result["entries"], &(&1["name"] == "lib"))["kind"] == "directory"

    # Each entry says when it last changed, in UTC, as the file system has it.
    readme = Enum.find(result["entries"], &(&1["name"] == "README.md"))
    {:ok, %File.Stat{mtime: mtime}} = File.stat(Path.join(context.workspace, "README.md"), time: :posix)
    assert {:ok, at, 0} = DateTime.from_iso8601(readme["modified"])
    assert DateTime.to_unix(at) == mtime
    assert String.ends_with?(readme["modified"], "Z")
    lib = Enum.find(result["entries"], &(&1["name"] == "lib"))
    assert {:ok, _at, 0} = DateTime.from_iso8601(lib["modified"])

    assert {:error, error} =
             Dispatch.call("fs.list", %{"session_id" => context.session.id, "path" => "/etc"}, context(:observe))

    assert error.message == "forbidden"
  end

  test "fs.upload needs control, and records who put the file there", context do
    Troupe.subscribe(context.session.id)

    assert {:error, forbidden} =
             Dispatch.call(
               "fs.upload",
               %{"session_id" => context.session.id, "path" => "uploaded.txt", "content" => "from a client"},
               context(:observe)
             )

    assert forbidden.message == "forbidden"
    assert forbidden.data.required_scope == "control"

    assert {:ok, result} =
             Dispatch.call(
               "fs.upload",
               %{"session_id" => context.session.id, "path" => "uploaded.txt", "content" => "from a client"},
               context(:control)
             )

    assert result["bytes"] == byte_size("from a client")
    assert File.read!(Path.join(context.workspace, "uploaded.txt")) == "from a client"

    event = await_fs_changed(context.session.id, "uploaded.txt")
    assert event.actor.subject == "someone@example.test"
  end

  # #1349: two writers read the same file; the first to write wins, and the second, carrying
  # the hash it read, is refused with what the first wrote, so it can merge and send again.
  test "the second of two writers that read one file is refused with the first's content", context do
    File.write!(Path.join(context.workspace, "shared.md"), "as both read it\n")

    read = fn ->
      {:ok, file} = Dispatch.call("fs.read", %{"session_id" => context.session.id, "path" => "shared.md"}, context(:observe))
      file["hash"]
    end

    {first, second} = {read.(), read.()}
    assert first == second

    upload = fn content, hash ->
      Dispatch.call(
        "fs.upload",
        %{"session_id" => context.session.id, "path" => "shared.md", "content" => content, "expected_hash" => hash},
        context(:control)
      )
    end

    assert {:ok, written} = upload.("the first writer's\n", first)
    assert written["hash"] == Digest.tagged("the first writer's\n")

    assert {:error, conflict} = upload.("the second writer's\n", second)
    assert conflict.message == "conflict"
    assert conflict.data.content == "the first writer's\n"
    assert conflict.data.hash == written["hash"]
    assert conflict.data.size == byte_size("the first writer's\n")
    assert conflict.data.reason =~ "shared.md changed since it was read"
    assert File.read!(Path.join(context.workspace, "shared.md")) == "the first writer's\n"

    # Merged and sent again with the hash the refusal gave, it is written.
    assert {:ok, _} = upload.("both writers'\n", conflict.data.hash)
    assert File.read!(Path.join(context.workspace, "shared.md")) == "both writers'\n"
  end

  test "an upload whose file is gone since it was read is refused, and one past text says its hash only", context do
    path = Path.join(context.workspace, "moving.bin")
    File.write!(path, "first")
    hash = Digest.tagged("first")
    File.rm!(path)

    params = %{"session_id" => context.session.id, "path" => "moving.bin", "content" => "x", "expected_hash" => hash}

    assert {:error, gone} = Dispatch.call("fs.upload", params, context(:control))
    assert gone.message == "conflict"
    assert %{hash: nil, size: nil} = gone.data
    refute Map.has_key?(gone.data, :content)
    refute File.exists?(path)

    File.write!(path, <<0xFF, 0xFE, 0x00>>)

    assert {:error, binary} = Dispatch.call("fs.upload", params, context(:control))
    assert binary.data.hash == Digest.tagged(<<0xFF, 0xFE, 0x00>>)
    assert binary.data.size == 3
    refute Map.has_key?(binary.data, :content)
  end

  test "an upload sent again with its idempotency_key is written once", context do
    params = %{
      "session_id" => context.session.id,
      "path" => "once.md",
      "content" => "sent twice",
      "idempotency_key" => "k-1"
    }

    assert {:ok, first} = Dispatch.call("fs.upload", params, context(:control))

    # Changed since by someone else: the retry must not put the upload back over it.
    File.write!(Path.join(context.workspace, "once.md"), "changed since")

    assert {:ok, ^first} = Dispatch.call("fs.upload", params, context(:control))
    assert File.read!(Path.join(context.workspace, "once.md")) == "changed since"

    assert {:error, reused} =
             Dispatch.call("fs.upload", %{params | "content" => "something else"}, context(:control))

    assert reused.message == "invalid_params"
    assert reused.data.field == "idempotency_key"
    assert File.read!(Path.join(context.workspace, "once.md")) == "changed since"
  end

  # #1594: a file that is not text has no spelling as a JSON string; it travels as `bytes`,
  # base64, decoded once and written, hashed and recorded as the file, never as its base64.
  test "fs.upload with bytes writes the decoded file, and hashes and records what it wrote", context do
    Troupe.subscribe(context.session.id)
    file = <<0x50, 0x4B, 0x03, 0x04, 0xFF, 0xFE, 0x00, 0x0A>>

    assert {:ok, result} =
             Dispatch.call(
               "fs.upload",
               %{"session_id" => context.session.id, "path" => "export.zip", "bytes" => Base.encode64(file)},
               context(:control)
             )

    assert result == %{"path" => "export.zip", "bytes" => 8, "hash" => Digest.tagged(file)}
    assert File.read!(Path.join(context.workspace, "export.zip")) == file

    event = await_fs_changed(context.session.id, "export.zip")
    assert event.data["size"] == 8
    assert event.data["hash"] == Digest.tagged(file)
    assert event.actor.subject == "someone@example.test"
  end

  test "fs.upload refuses content and bytes together, neither, and bytes that are not base64, naming bytes", context do
    upload = fn body ->
      Dispatch.call("fs.upload", Map.merge(%{"session_id" => context.session.id, "path" => "x.bin"}, body), context(:control))
    end

    assert {:error, both} = upload.(%{"content" => "text", "bytes" => Base.encode64("text")})
    assert both.message == "invalid_params"
    assert both.data.field == "bytes"
    assert both.data.reason =~ "content and bytes together"

    assert {:error, neither} = upload.(%{})
    assert neither.message == "invalid_params"
    assert neither.data.field == "bytes"
    assert neither.data.reason =~ "neither was sent"

    assert {:error, garbled} = upload.(%{"bytes" => "not base64!"})
    assert garbled.message == "invalid_params"
    assert garbled.data == %{field: "bytes", reason: "bytes is not base64"}

    refute File.exists?(Path.join(context.workspace, "x.bin"))
  end

  # The key's "same upload" compares what is written: the same file as text and as base64 is
  # one upload, and other bytes under the key are another.
  test "an idempotency_key over bytes compares the decoded file", context do
    file = <<0xFF, 0xFE, 0x01>>
    params = %{"session_id" => context.session.id, "path" => "once.bin", "idempotency_key" => "k-bytes"}

    assert {:ok, first} = Dispatch.call("fs.upload", Map.put(params, "bytes", Base.encode64(file)), context(:control))
    File.write!(Path.join(context.workspace, "once.bin"), "changed since")

    assert {:ok, ^first} = Dispatch.call("fs.upload", Map.put(params, "bytes", Base.encode64(file)), context(:control))
    assert File.read!(Path.join(context.workspace, "once.bin")) == "changed since"

    assert {:error, reused} =
             Dispatch.call("fs.upload", Map.put(params, "bytes", Base.encode64(<<0xFF, 0xFE, 0x02>>)), context(:control))

    assert reused.data.field == "idempotency_key"

    text = %{"session_id" => context.session.id, "path" => "once.md", "idempotency_key" => "k-text"}
    assert {:ok, written} = Dispatch.call("fs.upload", Map.put(text, "content", "the same"), context(:control))
    assert {:ok, ^written} = Dispatch.call("fs.upload", Map.put(text, "bytes", Base.encode64("the same")), context(:control))
  end

  # #620: a path with a prefix that is no mount here is refused with the ones there are,
  # rather than taken as a relative path and written as a directory named `plans:`.
  test "fs.upload to an unknown mount prefix is refused, naming the known ones", context do
    assert {:error, error} =
             Dispatch.call(
               "fs.upload",
               %{
                 "session_id" => context.session.id,
                 "path" => "plans:/plan.md",
                 "content" => "x"
               },
               context(:control)
             )

    assert error.message == "forbidden"
    assert error.data.reason =~ "plans: is not a mount"
    assert error.data.reason =~ "session:/"
    assert error.data.reason =~ "scratch:/"
    refute File.exists?(Path.join(context.workspace, "plans:"))
  end

  @tag @native_only
  test "a file removed reaches subscribers with a null hash", context do
    File.write!(Path.join(context.workspace, "doomed.txt"), "here for now")
    Troupe.subscribe(context.session.id)
    _created = await_fs_changed(context.session.id, "doomed.txt")

    File.rm!(Path.join(context.workspace, "doomed.txt"))

    removed = await_fs_changed(context.session.id, "doomed.txt")
    assert removed.data["hash"] == nil
    assert removed.data["size"] == 0
  end

  defp context(scope) do
    scopes =
      case scope do
        :observe -> [:observe]
        :control -> [:observe, :control]
        :admin -> [:observe, :control, :admin]
      end

    %Dispatch.Context{
      principal: %{"subject" => "someone@example.test", "display_name" => "Someone", "kind" => "user"},
      scopes: scopes,
      connection: self(),
      next_subscription_id: "sub-1"
    }
  end

  defp await_fs_changed(session_id, path, timeout \\ 5_000) do
    receive do
      {:troupe_event, ^session_id, %Event{type: "fs_changed", data: %{"path" => ^path}} = event} -> event
      {:troupe_event, ^session_id, _other} -> await_fs_changed(session_id, path, timeout)
    after
      timeout -> flunk("no fs_changed for #{path} within #{timeout}ms")
    end
  end
end
