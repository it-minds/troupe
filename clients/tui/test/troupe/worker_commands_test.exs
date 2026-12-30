defmodule Troupe.WorkerCommandsTest do
  @moduledoc """
  The commands `Troupe.Remote.Worker` sends, each driven through `Troupe.Client` against
  the daemon this VM embeds: its real `Troupe.Gateway.Dispatch`, the same one a worker pod
  runs (issue #99). A parameter spelt otherwise than `PROTOCOL.md` spells it is
  `invalid_params` there, so it fails here. The `FakeRemote` accepted whatever it was
  sent, which is how `profile.switch`, `todo.edit` and `fs.upload` went out with the wrong
  names and nothing noticed.
  """

  use ExUnit.Case, async: false

  import Troupe.TestHelpers
  import Troupe.TUIHelpers

  alias Troupe.Client
  alias Troupe.Remote.Worker

  test "profile.switch names the profile, and the switch arrives as an event" do
    {sid, _, _} = start_session!(script: [])

    assert :ok = Client.switch_profile(sid, "root", "plan")

    assert_receive {:troupe_event,
                    %{type: :remote_note, data: %{text: "profile switched" <> _ = switched}}},
                   5_000

    assert switched =~ "plan"
  end

  test "session.effort.set names the effort and the temperature, and the change arrives as an event" do
    {sid, _, _} = start_session!(script: [])

    assert :ok = Client.set_effort(sid, %{effort: "low", temperature: nil})
    changed = await_event("root", :effort_changed)
    assert changed.data == %{effort: "low", temperature: nil}
    assert {:ok, %{"effort" => %{"chosen" => "low"}}} = Client.effort(sid)
  end

  test "todo.edit adds an item by its content and cancels one by its id" do
    {sid, _, _} = start_session!(script: [{:text, "noted"}, {:text, "noted again"}])

    assert :ok = Client.edit_todo(sid, "root", {:add, "write the tests"})
    added = await_event("root", :todo_updated)
    assert [%{text: "write the tests", status: :pending, id: id}] = added.data.items
    # An edit is input: the agent takes a turn on it, and the next edit wakes it again.
    await_done()

    assert :ok = Client.edit_todo(sid, "root", {:cancel, id})
    cancelled = await_event("root", :todo_updated)
    assert [%{id: ^id, status: :cancelled}] = cancelled.data.items
    await_done()
  end

  test "fs.upload sends the file's text, and it lands in the session's workspace" do
    {sid, _, ws} = start_session!(script: [])

    assert :ok = Client.fs_upload(sid, "session:/notes.md", "from this machine")
    assert File.read!(Path.join(ws, "notes.md")) == "from this machine"
  end

  # #1349: an upload carries the hash of what this terminal last read or wrote of the file,
  # so one over somebody else's change since is refused, in words, until it is read again.
  test "fs.upload over a file changed since this terminal read it is refused, and goes after a read" do
    {sid, _, ws} = start_session!(script: [])
    eventually(fn -> Client.capability(sid).up? end)

    assert :ok = Client.fs_upload(sid, "session:/notes.md", "mine")
    File.write!(Path.join(ws, "notes.md"), "the agent's")

    assert {:error, reason} = Client.fs_upload(sid, "session:/notes.md", "mine again")
    assert reason =~ "session:/notes.md changed in the session since this terminal last read it"
    assert File.read!(Path.join(ws, "notes.md")) == "the agent's"

    assert {:ok, "the agent's"} = Client.fs_read(sid, "notes.md")
    assert :ok = Client.fs_upload(sid, "session:/notes.md", "both")
    assert File.read!(Path.join(ws, "notes.md")) == "both"
  end

  # #1594: a file that is not text has no spelling as a JSON string; to a server that names
  # `fs_upload_bytes`, as this daemon does, it goes as the base64 of its bytes and lands whole.
  test "fs.upload sends a file that is not text as its bytes, and it lands whole" do
    {sid, _, ws} = start_session!(script: [])
    eventually(fn -> Client.capability(sid).up? end)

    assert :ok = Client.fs_upload(sid, "session:/image.bin", <<0xFF, 0xD8, 0xFF>>)
    assert File.read!(Path.join(ws, "image.bin")) == <<0xFF, 0xD8, 0xFF>>

    assert :ok = Client.fs_upload(sid, "session:/after.txt", "still connected")
    assert File.read!(Path.join(ws, "after.txt")) == "still connected"
  end

  # Base64 is a third larger than the file, so a file that is not text fits in three quarters
  # of the message's room; one past that is refused with the file's limit, not the message's,
  # and never sent.
  test "fs.upload refuses a file that is not text past three quarters of the daemon's message, with the file's limit" do
    {sid, _, ws} = start_session!(script: [])
    eventually(fn -> Client.capability(sid).up? end)

    big = :binary.copy(<<0xFF>>, 13 * 1024 * 1024)
    assert {:error, reason} = Client.fs_upload(sid, "session:/big.bin", big)
    assert reason =~ "13.0 MiB on disk"
    assert reason =~ "the daemon takes a file that is not text of at most 12.0 MiB in one upload"
    assert reason =~ "nothing was sent"
    refute File.exists?(Path.join(ws, "big.bin"))

    assert Client.capability(sid).up?
    assert :ok = Client.fs_upload(sid, "session:/after.txt", "still connected")
    assert File.read!(Path.join(ws, "after.txt")) == "still connected"
  end

  # A file larger than the daemon's socket takes in one message went out whole, the
  # daemon closed the connection at its frame ceiling, and the upload said "the daemon is
  # not reachable". `initialize` says how large a message may be, and nothing larger is sent.
  test "fs.upload refuses a file over the daemon's 16 MiB a message, and the connection stays up" do
    {sid, _, ws} = start_session!(script: [])

    big = String.duplicate("a", 17 * 1024 * 1024)
    assert {:error, reason} = Client.fs_upload(sid, "session:/big.txt", big)
    assert reason =~ "17.0 MiB"
    assert reason =~ "the daemon takes at most 16.0 MiB in one message"
    assert reason =~ "nothing was sent"
    refute File.exists?(Path.join(ws, "big.txt"))

    assert Client.capability(sid).up?
    assert :ok = Client.fs_upload(sid, "session:/after.txt", "still connected")
    assert File.read!(Path.join(ws, "after.txt")) == "still connected"
  end

  # `/upload` asks a file's size before it reads it, so one the daemon would refuse
  # is never read whole. The answer is the size against the limit `initialize` gave.
  test "a file's size is weighed against what the daemon takes before it is read" do
    {sid, _, _} = start_session!(script: [])
    eventually(fn -> Client.capability(sid).up? end)

    assert Client.upload_fits(sid, 1_024) == :ok
    assert {:error, reason} = Client.upload_fits(sid, 20 * 1024 * 1024)
    assert reason =~ "20.0 MiB"
    assert reason =~ "the daemon takes at most 16.0 MiB in one message"
    assert reason =~ "nothing was sent"
  end

  test "fs.list says which entries are directories, the way the files panel needs" do
    ws = tmp_workspace(%{"lib/a.ex" => "defmodule A, do: nil\n", "README.md" => "# hi\n"})
    {sid, _, _} = start_session!(workspace: ws, script: [])

    assert {:ok, entries} = Client.fs_list(sid, "session:/")
    assert %{dir?: true} = Enum.find(entries, &(&1.name == "lib"))
    assert %{dir?: false} = Enum.find(entries, &(&1.name == "README.md"))
  end

  describe "from the TUI" do
    # Typed into the window, whose agent's list it is (README: `/todo add <text>`).
    test "/todo add puts the item on the agent's task list" do
      {sid, _, _} = start_session!(script: [{:text, "noted"}])
      {pid, session} = start_tui(sid)
      {:ok, "build-1"} = Client.dispatch(sid, "build", "")
      eventually(fn -> user_state(pid).model.windows["build-1"] != nil end)
      press(pid, "1")

      type(pid, "/todo add write the tests")
      press(pid, "enter")

      added = await_event("build-1", :todo_updated)
      assert [%{text: "write the tests"}] = added.data.items
      # The side panel's line for it, not the transcript's note saying it was added.
      eventually(fn -> screen_text(pid, session) =~ "[ ] write the tests" end)
      await_state("build-1", :done, 10_000)
    end

    # An item's id is the model's, or a hash of its text, and is never on screen: the side
    # panel numbers the window's list, and `/todo cancel` takes that number.
    test "/todo cancel takes the number the side panel shows beside the task" do
      {sid, _, _} = start_session!(script: [{:text, "noted"}, {:text, "noted"}, {:text, "noted"}])
      {pid, session} = start_tui(sid)
      {:ok, "build-1"} = Client.dispatch(sid, "build", "")
      eventually(fn -> user_state(pid).model.windows["build-1"] != nil end)
      press(pid, "1")

      for task <- ["write the tests", "ship it"] do
        type(pid, "/todo add " <> task)
        press(pid, "enter")
        await_event("build-1", :todo_updated)
        await_state("build-1", :done, 10_000)
      end

      eventually(fn -> screen_text(pid, session) =~ "2. [ ] ship it" end)

      type(pid, "/todo cancel 2")
      press(pid, "enter")

      cancelled = await_event("build-1", :todo_updated)

      assert [%{text: "write the tests", status: :pending}, %{text: "ship it", status: :cancelled}] =
               cancelled.data.items

      eventually(fn -> screen_text(pid, session) =~ "2. [-] ship it" end)
      assert screen_text(pid, session) =~ "1. [ ] write the tests"
      await_state("build-1", :done, 10_000)
    end

    # `todo.edit` has always taken `complete`; the window had no way to send it.
    test "/todo complete takes the number too, and ticks the task off" do
      {sid, _, _} = start_session!(script: [{:text, "noted"}, {:text, "noted"}, {:text, "noted"}])
      {pid, session} = start_tui(sid)
      {:ok, "build-1"} = Client.dispatch(sid, "build", "")
      eventually(fn -> user_state(pid).model.windows["build-1"] != nil end)
      press(pid, "1")

      for task <- ["write the tests", "ship it"] do
        type(pid, "/todo add " <> task)
        press(pid, "enter")
        await_event("build-1", :todo_updated)
        await_state("build-1", :done, 10_000)
      end

      eventually(fn -> screen_text(pid, session) =~ "1. [ ] write the tests" end)

      type(pid, "/todo complete 1")
      press(pid, "enter")

      completed = await_event("build-1", :todo_updated)

      assert [%{text: "write the tests", status: :completed}, %{text: "ship it", status: :pending}] =
               completed.data.items

      eventually(fn -> screen_text(pid, session) =~ "1. [x] write the tests" end)
      await_state("build-1", :done, 10_000)
    end

    test "/upload puts a file from this machine into the session's workspace" do
      {sid, _, ws} = start_session!(script: [])
      eventually(fn -> Client.capability(sid).up? end)

      path = Path.join(tmp_workspace(), "notes.md")
      File.write!(path, "from this machine")

      {pid, session} = start_tui(sid)
      type(pid, "/upload " <> path)
      press(pid, "enter")

      eventually(fn -> screen_text(pid, session) =~ "uploaded" end)
      assert File.read!(Path.join(ws, "notes.md")) == "from this machine"
    end

    test "/upload over a file the session changed since says so, and writes nothing" do
      {sid, _, ws} = start_session!(script: [])
      eventually(fn -> Client.capability(sid).up? end)

      path = Path.join(tmp_workspace(), "notes.md")
      File.write!(path, "from this machine")

      {pid, session} = start_tui(sid)
      type(pid, "/upload " <> path)
      press(pid, "enter")
      eventually(fn -> screen_text(pid, session) =~ "uploaded" end)

      File.write!(Path.join(ws, "notes.md"), "the agent's")
      type(pid, "/upload " <> path)
      press(pid, "enter")

      eventually(fn ->
        screen_text(pid, session) =~ "changed in the session since this terminal"
      end)

      assert screen_text(pid, session) =~ "not uploaded"
      assert File.read!(Path.join(ws, "notes.md")) == "the agent's"
    end

    # As the audit ran it: a 20 MB `/upload` said "the daemon is not reachable".
    test "/upload of a file larger than the daemon takes says so, and the window stays connected" do
      {sid, _, ws} = start_session!(script: [])
      eventually(fn -> Client.capability(sid).up? end)

      path = Path.join(tmp_workspace(), "big.txt")
      File.write!(path, String.duplicate("a", 20 * 1024 * 1024))

      {pid, session} = start_tui(sid)
      type(pid, "/upload " <> path)
      press(pid, "enter")

      eventually(fn -> screen_text(pid, session) =~ "nothing was sent" end)
      assert screen_text(pid, session) =~ "big.txt"
      refute screen_text(pid, session) =~ "not reachable"
      refute File.exists?(Path.join(ws, "big.txt"))
      assert Client.capability(sid).up?
    end

    # The same file, which this user may not read. The size is asked first, so the
    # answer is that it is too large, not that it could not be read: nothing read it.
    test "/upload refuses a file larger than the daemon takes before reading it" do
      {sid, _, ws} = start_session!(script: [])
      eventually(fn -> Client.capability(sid).up? end)

      path = Path.join(tmp_workspace(), "big.txt")
      File.write!(path, String.duplicate("a", 20 * 1024 * 1024))
      File.chmod!(path, 0o200)
      on_exit(fn -> File.chmod(path, 0o600) end)

      # A user every file is readable to (root, or Windows) cannot show it this way.
      if match?({:error, _}, File.read(path)) do
        {pid, session} = start_tui(sid)
        type(pid, "/upload " <> path)
        press(pid, "enter")

        eventually(fn -> screen_text(pid, session) =~ "nothing was sent" end)
        refute screen_text(pid, session) =~ "permission denied"
        refute File.exists?(Path.join(ws, "big.txt"))
      end
    end
  end

  # What a payload too large for an event becomes. The blob is put where the daemon keeps
  # them, as a large tool output would have been, and read back by range.
  test "blob.get asks for a byte range and reads the bytes the daemon sends" do
    {sid, _, _} = start_session!(script: [])
    session = Troupe.get_session(sid)
    digest = Troupe.Session.Blobs.store(sid, session.workspace, session.state_dir, "0123456789")

    assert {:ok, %{"data" => data, "size" => 10}} = Worker.blob(sid, digest, 2, 3)
    assert Base.decode64!(data) == "234"
  end
end
