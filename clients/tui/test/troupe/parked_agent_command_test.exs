defmodule Troupe.ParkedAgentCommandTest do
  @moduledoc """
  `/agent` on a pod session parked because its pod would not run it as its agent (issue
  #1296): the plane's `session.agent.set` moves it to an agent its profile offers now, and
  the session is woken as that agent, as the desktop app's buttons do. HQ's row and the
  agents screen say the agent is gone.
  """

  use ExUnit.Case, async: false

  import Troupe.RemoteHelpers
  import Troupe.TestHelpers
  import Troupe.TUIHelpers

  alias Troupe.Client.Parked
  alias Troupe.FakeRemote

  @moduletag :remote

  # The profile offers build and review now; the session ran as plan, which it no longer does.
  defp profiles do
    [
      %{
        "name" => "code",
        "description" => "writes code",
        "health" => "ok",
        "capacity" => %{"free" => 3, "total" => 4},
        "agents" => ["build", "review"]
      }
    ]
  end

  defp parked(id, fields \\ []) do
    FakeRemote.session(
      Keyword.merge(
        [
          id: id,
          owner: "alice",
          state: "read_only",
          failed_reason: "agent_not_here",
          agent: "plan",
          title: "the ledger move",
          events: []
        ],
        fields
      )
    )
  end

  defp on_a_pod(sessions, id) do
    {remote, url} = start_remote!(sessions: sessions, profiles: profiles())
    origin = connect!(remote, url)
    sid = attach!(origin, id)
    {pid, session} = start_tui(sid)
    eventually(fn -> user_state(pid).commands != [] end)
    {remote, sid, pid, session}
  end

  defp run(pid, line) do
    paste(pid, line)
    press(pid, "enter")
  end

  defp await_notice(pid, pattern) do
    eventually(fn -> Enum.find(user_state(pid).model.notices, &(&1 =~ pattern)) end)
  end

  defp calls(remote, method), do: for({^method, params} <- FakeRemote.calls(remote), do: params)

  test "/agent alone says which agent is gone and lists the ones to move it to" do
    {_remote, _sid, pid, _screen} = on_a_pod([parked("s-parked")], "s-parked")

    run(pid, "/agent")

    assert await_notice(pid, "its agent") ==
             "its agent plan is no longer offered; move it to: build, review"
  end

  test "/agent NAME moves it, wakes it as that agent and says so in one line" do
    {remote, _sid, pid, _screen} = on_a_pod([parked("s-parked")], "s-parked")

    run(pid, "/agent build")

    assert await_notice(pid, "moved to") == Parked.moved("build")
    assert [%{"session_id" => "s-parked", "agent" => "build"}] = calls(remote, "session.agent.set")

    # Woken after the move, never before: the plane refuses to open a parked session.
    methods =
      for {method, params} <- FakeRemote.calls(remote),
          method == "session.agent.set" or
            (method == "session.open" and params["mode"] == "activate"),
          do: method

    assert methods == ["session.agent.set", "session.open"]
  end

  test "an agent the profile does not offer is refused in the plane's words, and nothing wakes" do
    {remote, _sid, pid, _screen} = on_a_pod([parked("s-parked")], "s-parked")

    run(pid, "/agent ghost")

    said = await_notice(pid, "ghost")
    assert said =~ "ghost is not an agent code offers"
    assert said =~ "build, review"

    refute Enum.any?(
             FakeRemote.calls(remote),
             &match?({"session.open", %{"mode" => "activate"}}, &1)
           )
  end

  test "somebody who does not own it is told that only its owner moves it" do
    {remote, _sid, pid, _screen} =
      on_a_pod([parked("s-bobs", owner: "bob")], "s-bobs")

    run(pid, "/agent build")

    await_notice(pid, "only the session's owner can move it to another agent")

    refute Enum.any?(
             FakeRemote.calls(remote),
             &match?({"session.open", %{"mode" => "activate"}}, &1)
           )
  end

  test "a session that is not parked for its agent says there is nothing to move" do
    sessions = [FakeRemote.session(id: "s-fine", owner: "alice", events: [])]
    {remote, _sid, pid, _screen} = on_a_pod(sessions, "s-fine")

    run(pid, "/agent build")

    assert await_notice(pid, "not parked") == Parked.not_parked()
    assert calls(remote, "session.agent.set") == []
  end

  test "HQ's row for it says it is parked because its agent is gone" do
    {remote, url} =
      start_remote!(sessions: [parked("s-parked")], profiles: profiles())

    login!(remote, url)
    ws = tmp_workspace()
    {sid, _, _} = start_session!(workspace: ws, script: [])

    {pid, screen} = start_tui(sid, page: :hq, plane: url)
    eventually(fn -> screen_text(pid, screen) =~ "the ledger move" end)

    assert screen_text(pid, screen) =~ "parked: its agent is gone"
  end

  test "the agents screen says its agent is gone" do
    {_remote, _sid, pid, screen} = on_a_pod([parked("s-parked")], "s-parked")

    run(pid, "/agents")
    eventually(fn -> user_state(pid).focus == :switcher end)

    assert eventually(fn -> screen_text(pid, screen) =~ "its agent plan is gone" end)
  end
end
