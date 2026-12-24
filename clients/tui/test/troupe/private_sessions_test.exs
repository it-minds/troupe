defmodule Troupe.PrivateSessionsTest do
  @moduledoc """
  The session picker lists a private session as private,
  with how its sealing stands as the daemon's `session.list` says it, one waiting to be
  erased as such, and `c` takes one another device sealed last over on this machine; a
  plane's row waiting to be erased is that state, not none.

  Against `FakeRemote` on the live plane's POST transport, which keeps a private session's
  row and takes a claim fenced on its epoch, and the daemon this VM embeds. That plane signs
  no assertion, so a session claimed here is not sealing yet: what is under test is that
  the row the plane holds is this machine's after `c`, and what the picker says of it.
  """

  use ExUnit.Case, async: false

  import Troupe.RemoteHelpers
  import Troupe.TestHelpers
  import Troupe.TUIHelpers

  alias Troupe.Client
  alias Troupe.Client.Daemon.Link
  alias Troupe.FakeRemote
  alias Troupe.Remote.{Capability, Worker}
  alias Troupe.UI.TUI.View

  test "the picker says a private session is held by another device, and c claims it here" do
    {remote, url, sid, ws} = private_session!()

    # Another device of hers carried it on; the daemon hears it at its next link.
    FakeRemote.hold(remote, sid, %{"device" => "ada-laptop", "epoch" => 2})
    reattach()
    eventually(fn -> listed(ws, sid).sync == "elsewhere" end)
    assert %{kind: "private", device: "ada-laptop"} = listed(ws, sid)

    {pid, session} = start_tui(sid)
    type(pid, "/resume")
    press(pid, "enter")
    eventually(fn -> user_state(pid).focus == :sessions end)
    eventually(fn -> screen_text(pid, session) =~ "[private · on ada-laptop]" end)
    assert screen_text(pid, session) =~ "c claims it here"
    # The detail pane wraps the sentence at its width.
    assert screen_text(pid, session) =~ "on ada-laptop — ada-laptop sealed it last; claim it"
    assert screen_text(pid, session) =~ "c claims it for this computer"

    press(pid, "c")
    eventually(fn -> FakeRemote.registered(remote)[sid]["epoch"] == 3 end)
    refute FakeRemote.registered(remote)[sid]["device"] == "ada-laptop"
    eventually(fn -> screen_text(pid, session) =~ "claimed #{sid}" end)
    refute screen_text(pid, session) =~ "on ada-laptop"
    assert url
  end

  # root #1052: a claim the daemon refuses as diverged offers the restore, and `c` again
  # asks for it; here the plane serves no sealed copy, so the restore is refused in turn and
  # this computer's copy is left as it was.
  test "a diverged claim offers to restore the plane's copy, and c again asks for it" do
    {remote, _url, sid, ws} = private_session!()
    # The daemon's own log, not `Client.events/1`: that is the screen's journal, which fills
    # over the session's socket after the create has answered.
    before = Troupe.replay_from(sid, 0)
    assert before != []

    # Another device sealed past what this copy holds: the row names an event not here.
    FakeRemote.hold(remote, sid, %{
      "device" => "ada-laptop",
      "epoch" => 2,
      "last_seq" => 999,
      "head_hash" => "sha256:elsewhere"
    })

    reattach()
    eventually(fn -> listed(ws, sid).sync == "elsewhere" end)

    {pid, session} = start_tui(sid)
    type(pid, "/resume")
    press(pid, "enter")
    eventually(fn -> screen_text(pid, session) =~ "c claims it here" end)

    press(pid, "c")
    eventually(fn -> screen_text(pid, session) =~ "could not claim #{sid}" end)
    assert screen_text(pid, session) =~ "c again restores the plane's copy"
    assert user_state(pid).sessions.restore == sid

    press(pid, "c")
    eventually(fn -> screen_text(pid, session) =~ "could not restore #{sid}" end)
    refute Map.has_key?(user_state(pid).sessions, :restore)
    assert FakeRemote.registered(remote)[sid]["device"] == "ada-laptop"
    assert Troupe.replay_from(sid, 0) == before
  end

  test "the picker says one waiting to be erased, and c has nothing to claim" do
    {remote, _url, sid, ws} = private_session!()

    FakeRemote.hold(remote, sid, %{"state" => "erasure_pending"})
    reattach()
    eventually(fn -> listed(ws, sid).sync == "erasure_pending" end)

    {pid, session} = start_tui(sid)
    type(pid, "/resume")
    press(pid, "enter")
    eventually(fn -> screen_text(pid, session) =~ "[private · waiting to be erased]" end)
    assert screen_text(pid, session) =~ "erased; its key is not destroyed yet"

    press(pid, "c")
    eventually(fn -> screen_text(pid, session) =~ "nothing to claim" end)
    assert FakeRemote.registered(remote)[sid]["state"] == "erasure_pending"
  end

  test "a plane's private row waiting to be erased is that state, and takes no input" do
    pending =
      FakeRemote.session(
        id: "p-erasing",
        kind: "private",
        state: "erasure_pending",
        device: "ada-laptop",
        title: "old plans"
      )

    {remote, url} = start_remote!(transport: :http, sessions: [pending])
    login!(remote, url)
    {:ok, origin} = Client.connect_plane(url)
    eventually(fn -> Client.fleet_status(origin).up? end)

    assert {:ok, [row]} = Client.sessions(origin, %{})
    assert %{state: :erasure_pending, kind: "private", sync: "erasure_pending"} = row
    assert View.kept(row) == "private · waiting to be erased"

    # What the worker reads it as, and what that allows.
    assert Worker.session_state("erasure_pending") == :erasure_pending

    assert %{can_input?: false, reason: "this session is waiting to be erased"} =
             Capability.of(:erasure_pending, ["observe", "control"], true)
  end

  # A private session the daemon made while this TUI was signed in, and registered with the
  # plane; its key cannot be had here, so it is not sealing.
  defp private_session! do
    {remote, url} = start_remote!(transport: :http)
    login!(remote, url)
    reattach()
    eventually(fn -> linked(url) end)

    ws = tmp_workspace()

    {sid, _, _} =
      start_session!(workspace: ws, params: %{private: true}, script: [{:text, "ok"}])

    eventually(fn -> Map.has_key?(FakeRemote.registered(remote), sid) end)
    {remote, url, sid, ws}
  end

  defp listed(ws, sid) do
    {:ok, rows} = Client.sessions({:local, ws})
    Enum.find(rows, &(&1.id == sid))
  end

  # The TUI's connection to the daemon drops and is made again at the next call, which
  # links the daemon with the token again, and that link is when it asks the plane.
  defp reattach do
    case :sys.get_state(Link) do
      %{client: client} when is_pid(client) -> Troupe.Protocol.Client.close(client)
      _ -> :ok
    end

    {:ok, _} = Link.call("identity.get", %{})
  end

  defp linked(url) do
    case Link.call("identity.get", %{}) do
      {:ok, %{"linked" => true, "plane_url" => ^url} = identity} -> identity
      _ -> nil
    end
  end
end
