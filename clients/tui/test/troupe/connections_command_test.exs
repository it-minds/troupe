defmodule Troupe.ConnectionsCommandTest do
  @moduledoc """
  `/connections`: the servers that act as the person, read from `me.connections.list` as
  `FakeRemote` answers it: whether and since when each is connected, which triggers use it,
  removing one on a second `x`, a plane from before it said to be one, and the
  `connections:` line of a trigger's document.
  """

  use ExUnit.Case, async: false

  import Troupe.RemoteHelpers
  import Troupe.TestHelpers
  import Troupe.TUIHelpers

  alias Troupe.Client.OwnTriggers

  @rows [
    %{
      "profile" => "dev",
      "server" => "mail",
      "slot" => "mail",
      "connected" => true,
      "updated_at" => "2027-01-01T10:00:00Z",
      "host" => "mail.example.com",
      "triggers" => [%{"team" => "core", "name" => "triage"}]
    },
    %{"profile" => "dev", "server" => "chat", "slot" => "chat", "connected" => false}
  ]

  defp on_screen(opts) do
    {remote, url} = start_remote!([transport: :http] ++ opts)
    login!(remote, url)
    {sid, _, _} = start_session!(script: [])
    start_tui(sid, height: 40, width: 120)
  end

  defp open(pid) do
    type(pid, "/connections")
    press(pid, "enter")
    eventually(fn -> user_state(pid).focus == :connections end)
  end

  test "lists what acts as the person and removes one on a second x" do
    {pid, session} = on_screen(person_connections: @rows)
    open(pid)

    text = screen_text(pid, session)
    assert text =~ "connections — read from your platform"
    assert text =~ ~r/mail\s+mail\.example\.com/
    assert text =~ "connected since 2027-01-01 · on dev · used by core/triage"
    assert text =~ "not connected · on dev · no trigger of yours uses it"

    # The chosen one first by name is chat, which has nothing to remove.
    press(pid, "x")
    assert screen_text(pid, session) =~ "nothing to remove"

    press(pid, "down")
    press(pid, "x")

    assert screen_text(pid, session) =~
             "x again removes your mail connection; core/triage will run without it"

    press(pid, "x")
    eventually(fn -> screen_text(pid, session) =~ "removed your mail connection" end)
    refute screen_text(pid, session) =~ "connected since"

    press(pid, "esc")
    eventually(fn -> user_state(pid).focus == :command end)
  end

  test "says so where the plane is from before connections" do
    {pid, session} = on_screen([])
    open(pid)
    assert screen_text(pid, session) =~ "this plane does not list your connections yet"
  end

  test "a trigger's document carries the connections it names, and saving sends them" do
    trigger = %{
      "team" => "core",
      "name" => "triage",
      "kind" => "own",
      "profile" => "dev",
      "cron" => "0 7 * * 1-5",
      "prompt" => "Sort the mail.",
      "connections" => [%{"server" => "mail", "host" => "mail.example.com", "approved" => false}]
    }

    servers = [%{"server" => "mail", "host" => "mail.example.com", "connected" => true}]
    profiles = [%{"name" => "dev", "teams" => ["core"], "agents" => []}]
    document = OwnTriggers.document(trigger, profiles, [], servers)

    assert document =~ "connections: mail\n"
    assert document =~ "Saving this file is your yes"
    assert {:ok, %{"connections" => ["mail"]}} = OwnTriggers.read(document, trigger)

    withdrawn = String.replace(document, "connections: mail", "connections:")
    assert {:ok, %{"connections" => []}} = OwnTriggers.read(withdrawn, trigger)

    # A plane that lists none makes no line, and the put says nothing of them.
    plain = OwnTriggers.document(Map.delete(trigger, "connections"), profiles, [])
    refute plain =~ "connections:"
    assert {:ok, params} = OwnTriggers.read(plain, trigger)
    refute Map.has_key?(params, "connections")

    assert OwnTriggers.line(trigger) =~ "acts as you at mail (needs your yes: /trigger edit)"
  end
end
