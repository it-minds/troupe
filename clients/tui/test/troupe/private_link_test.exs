defmodule Troupe.PrivateLinkTest do
  @moduledoc """
  Issue #365: the daemon registers and seals a private session with a plane token, which it
  cannot get itself, so a TUI signed in to a plane hands it the one it holds when it
  attaches to the daemon (`identity.link` with `plane_token`), again when the token is
  renewed, and again when the daemon has restarted, which leaves it with none.

  Against `FakeRemote` on the live plane's POST transport, whose `/rpc` honours only the
  tokens its `/auth/exchange` minted, so a private session registered there was registered
  with a token the TUI handed over; and the daemon this VM embeds, which is the
  `Troupe.Gateway.Daemon` the `troupe-daemon` binary runs.
  """

  use ExUnit.Case, async: false

  import Troupe.RemoteHelpers
  import Troupe.TestHelpers

  alias Troupe.Client.Daemon.Link
  alias Troupe.FakeRemote
  alias Troupe.Remote.RPC

  test "a signed-in TUI attaching to the daemon links it with its token, and a private session it starts is registered" do
    {remote, url} = start_remote!(transport: :http)
    login!(remote, url)
    reattach()

    identity = eventually(fn -> linked(url) end)
    assert identity["subject"] == "alice"
    assert identity["display_name"] == "Alice"
    refute inspect(identity) =~ "plane-"
    assert daemon_token() in FakeRemote.plane_tokens(remote)

    ws = tmp_workspace()

    {sid, _, _} =
      start_session!(workspace: ws, params: %{private: true}, script: [{:text, "ok"}])

    assert Map.has_key?(FakeRemote.registered(remote), sid)
  end

  # The installer's `troupe login` is the daemon's sign-in too, before
  # any session has opened; a daemon somebody else linked is left as it is.
  test "troupe login links the daemon on this machine with the token, where one is running" do
    {remote, url} = start_remote!(transport: :http)
    # The daemon this VM embeds, as a machine with a daemon running has one; linked to
    # nobody, whatever an earlier test's renewal left on it.
    {:ok, _} = Link.call("identity.unlink", %{command_id: RPC.command_id()})

    lines = login!(remote, url)

    assert Enum.any?(lines, &String.contains?(&1, "the daemon on this machine is linked to Alice"))
    identity = linked(url)
    assert identity["subject"] == "alice"
    assert daemon_token() in FakeRemote.plane_tokens(remote)
  end

  test "troupe login leaves a daemon linked to somebody else as it is" do
    {remote, url} = start_remote!(transport: :http)
    {:ok, _} = Link.call("identity.unlink", %{command_id: RPC.command_id()})

    {:ok, _} =
      Link.call("identity.link", %{
        command_id: RPC.command_id(),
        subject: "bob",
        display_name: "Bob",
        plane_url: url
      })

    lines = login!(remote, url)

    assert Enum.any?(lines, &String.contains?(&1, "linked to somebody else"))
    assert {:ok, %{"subject" => "bob"}} = Link.call("identity.get", %{})
    assert FakeRemote.plane_tokens(remote) |> MapSet.size() == 1
    refute daemon_token() in FakeRemote.plane_tokens(remote)
  end

  test "a renewed token is handed over before the one the daemon holds runs out" do
    # A plane token good for two seconds past the minute before its end that the TUI
    # renews it in.
    {remote, url} = start_remote!(transport: :http, plane_token_ttl: 62)
    login!(remote, url)
    reattach()

    eventually(fn -> linked(url) end)
    first = daemon_token()
    assert first in FakeRemote.plane_tokens(remote)

    renewed = eventually(fn -> (daemon_token() != first and daemon_token()) || nil end, 15_000)
    assert renewed in FakeRemote.plane_tokens(remote)
  end

  test "a daemon that restarted is linked again, and holds a token again" do
    {remote, url} = start_remote!(transport: :http)
    login!(remote, url)
    reattach()
    eventually(fn -> linked(url) end)
    assert daemon_token()

    # The daemon goes and comes back: the same `troupe-daemon` with no token in memory.
    %{embedded: daemon} = :sys.get_state(Link)
    :ok = DynamicSupervisor.terminate_child(Troupe.Client.Daemons, daemon)
    eventually(fn -> not Link.up?() end)

    handed_over(fn -> assert {:ok, _identity} = Link.call("identity.get", %{}) end)
    assert daemon_token() in FakeRemote.plane_tokens(remote)
  end

  test "a daemon linked to somebody else is left as it is" do
    {remote, url} = start_remote!(transport: :http)
    {:ok, _} = Link.call("identity.unlink", %{command_id: "unlink-first"})

    {:ok, _} =
      Link.call("identity.link", %{
        command_id: "link-bob",
        subject: "bob",
        display_name: "Bob",
        plane_url: url
      })

    login!(remote, url)
    reattach()
    Process.sleep(500)

    assert {:ok, %{"subject" => "bob"}} = Link.call("identity.get", %{})
    refute daemon_token()
  end

  # A second person on the same login takes the daemon over from the terminal.
  describe "/unlink" do
    test "takes the daemon from the person it was linked to, and links whoever is signed in here" do
      {remote, url} = start_remote!(transport: :http)
      {:ok, _} = Link.call("identity.unlink", %{command_id: RPC.command_id()})

      {:ok, _} =
        Link.call("identity.link", %{
          command_id: RPC.command_id(),
          subject: "bob",
          display_name: "Bob",
          plane_url: url,
          plane_token: "bobs-token"
        })

      login!(remote, url)
      reattach()
      Process.sleep(500)
      assert {:ok, %{"subject" => "bob"}} = Link.call("identity.get", %{})

      assert {:ok, %{"subject" => "bob", "display_name" => "Bob"}} = Troupe.Client.unlink()

      identity = eventually(fn -> linked(url) end)
      assert identity["subject"] == "alice"
      token = eventually(fn -> daemon_token() end)
      assert token != "bobs-token"
      assert token in FakeRemote.plane_tokens(remote)
    end

    test "leaves the daemon unlinked when it was linked to whoever is signed in here" do
      {remote, url} = start_remote!(transport: :http)
      login!(remote, url)
      reattach()
      eventually(fn -> linked(url) end)

      assert {:ok, %{"subject" => "alice"}} = Troupe.Client.unlink()
      Process.sleep(500)

      assert {:ok, %{"linked" => false}} = Link.call("identity.get", %{})
      refute daemon_token()
    end
  end

  # Issue #381: signing out takes the token back. The daemon lets go of it where it is
  # linked to the person signing out at that plane, keeps the label, and registers and seals
  # nothing until somebody signs in again.
  describe "troupe logout" do
    test "takes the token back from the daemon, which registers nothing until the next sign-in" do
      {remote, url} = start_remote!(transport: :http)
      login!(remote, url)
      reattach()
      eventually(fn -> linked(url) end)
      assert daemon_token()

      assert logout(url) == 0

      # The daemon lets go of the token after it has answered; wait for it, as the link is waited for.
      eventually(fn -> daemon_token() == nil end, 15_000)
      assert Enum.any?(said(), &(&1 =~ "the daemon on this machine no longer holds"))
      assert linked(url)["subject"] == "alice"

      ws = tmp_workspace()

      {sid, _, _} =
        start_session!(workspace: ws, params: %{private: true}, script: [{:text, "ok"}])

      refute Map.has_key?(FakeRemote.registered(remote), sid)

      login!(remote, url)
      reattach()
      token = eventually(fn -> daemon_token() end)
      assert token in FakeRemote.plane_tokens(remote)
    end

    test "a hand-over in flight when the logout runs does not leave the daemon the token" do
      {remote, url} = start_remote!(transport: :http)
      login!(remote, url)
      reattach()
      eventually(fn -> linked(url) end)
      assert daemon_token()

      # A hand-over has read the sign-in and the person's token and is about to ask the
      # daemon who it is. It is held there, its call waiting in the link's mailbox, while
      # the logout runs: first parked at the token store, which the logout needs only
      # after the hand-over has got past it.
      link = Process.whereis(Link)
      tokens = Process.whereis(Troupe.Remote.Tokens)
      :sys.suspend(tokens)

      try do
        send(link, {:take_over, nil})
        eventually(fn -> waiting?(tokens) end)

        :sys.suspend(link)
        :sys.resume(tokens)
        eventually(fn -> waiting?(link) end)

        assert logout(url) == 0
      after
        :sys.resume(tokens)
        handed_over(fn -> :sys.resume(link) end)
      end

      eventually(fn -> daemon_token() == nil end, 15_000)
    end

    test "--all takes it back too" do
      {remote, url} = start_remote!(transport: :http)
      login!(remote, url)
      reattach()
      eventually(fn -> linked(url) end)
      assert daemon_token()

      assert logout(nil, all: true) == 0
      eventually(fn -> daemon_token() == nil end, 15_000)
    end

    test "leaves a daemon linked to somebody else holding their token" do
      {remote, url} = start_remote!(transport: :http)
      # Command ids of their own: the daemon answers a replayed one and does nothing.
      {:ok, _} = Link.call("identity.unlink", %{command_id: RPC.command_id()})

      {:ok, _} =
        Link.call("identity.link", %{
          command_id: RPC.command_id(),
          subject: "bob",
          display_name: "Bob",
          plane_url: url,
          plane_token: "bobs-token"
        })

      login!(remote, url)
      reattach()
      Process.sleep(500)
      assert daemon_token() == "bobs-token"

      assert logout(url) == 0
      refute Enum.any?(said(), &(&1 =~ "daemon"))
      assert daemon_token() == "bobs-token"
    end

    test "says nothing about a daemon when none is running, and starts none" do
      {remote, url} = start_remote!(transport: :http)
      login!(remote, url)
      {:ok, _endpoint} = Link.ensure()
      %{embedded: daemon} = :sys.get_state(Link)
      :ok = DynamicSupervisor.terminate_child(Troupe.Client.Daemons, daemon)
      eventually(fn -> not Troupe.Protocol.Daemon.running?() end)

      assert logout(url) == 0
      assert [line] = said()
      assert line =~ "signed out of #{url}"
      refute Troupe.Protocol.Daemon.running?()
    end
  end

  defp waiting?(pid) do
    {:message_queue_len, waiting} = Process.info(pid, :message_queue_len)
    waiting > 0
  end

  defp logout(url, opts \\ []) do
    me = self()
    Troupe.CLI.Remote.logout(url, [say: &send(me, {:said, &1})] ++ opts)
  end

  # The TUI's connection to the daemon drops and is made again at the next call, as one
  # that starts after `troupe login` makes it the first time. Earlier tests in this VM
  # left it connected before anybody signed in.
  defp reattach do
    handed_over(fn ->
      case :sys.get_state(Link) do
        %{client: client} when is_pid(client) -> Troupe.Protocol.Client.close(client)
        _ -> :ok
      end

      {:ok, _} = Link.call("identity.get", %{})
    end)
  end

  # Runs `connect`, which has `Link` make a new connection to the daemon, and waits until
  # `Link` has heard how handing the token over on it went. It hands it over from a task of
  # its own, after the call that made the connection has answered, so a test goes on from
  # a daemon that has been handed what it will be: otherwise a `troupe logout` next takes
  # the token back before the hand-over gives it to the daemon again.
  defp handed_over(connect) do
    link = Process.whereis(Link)
    :erlang.trace(link, true, [:receive])

    try do
      connect.()
      assert_receive {:trace, ^link, :receive, {:handed, _result}}, 15_000
    after
      :erlang.trace(link, false, [:receive])
    end

    # Handled, and not only received.
    _ = :sys.get_state(Link)
    flush_trace(link)
  end

  defp flush_trace(link) do
    receive do
      {:trace, ^link, _what, _message} -> flush_trace(link)
    after
      0 -> :ok
    end
  end

  defp linked(url) do
    case Link.call("identity.get", %{}) do
      {:ok, %{"linked" => true, "plane_url" => ^url} = identity} -> identity
      _ -> nil
    end
  end

  # The token the embedded daemon holds. It is in the daemon's memory and in no answer, so
  # this is the one place a test can see it: the state of the process that keeps it.
  defp daemon_token do
    case Process.whereis(Troupe.Gateway.Plane) do
      nil -> nil
      pid -> :sys.get_state(pid).token
    end
  end
end
