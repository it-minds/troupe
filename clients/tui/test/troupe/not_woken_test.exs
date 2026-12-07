defmodule Troupe.NotWokenTest do
  @moduledoc """
  A pod session its pods could not wake (root #1459): the session screen's status area says
  what failed, how many times and when the platform tries next, as the desktop app says it
  under the session's head; `/retry` asks the plane to try now (`session.retry`), the
  desktop's Try again, and the session wakes. One parked read-only for it says so.
  """

  use ExUnit.Case, async: false

  import Troupe.RemoteHelpers
  import Troupe.TestHelpers
  import Troupe.TUIHelpers

  alias Troupe.Client.NotWoken
  alias Troupe.FakeRemote

  @moduletag :remote

  defp stuck(id, state, fields) do
    next = DateTime.utc_now() |> DateTime.add(125, :second) |> DateTime.to_iso8601()

    FakeRemote.session(
      Keyword.merge(
        [
          id: id,
          owner: "alice",
          state: state,
          title: "the ledger move",
          events: [],
          activation_error: %{
            "class" => "object_missing",
            "message" => "its workspace archive is missing from storage",
            "attempts" => 3,
            "last_at" => DateTime.to_iso8601(DateTime.utc_now()),
            "next_at" => if(state == "read_only", do: nil, else: next)
          }
        ],
        fields
      )
    )
  end

  defp on_a_pod(sessions, id) do
    {remote, url} = start_remote!(sessions: sessions)
    origin = connect!(remote, url)
    sid = attach!(origin, id)
    {pid, screen} = start_tui(sid)
    eventually(fn -> user_state(pid).commands != [] end)
    {remote, sid, pid, screen}
  end

  defp run(pid, line) do
    paste(pid, line)
    press(pid, "enter")
  end

  defp await_notice(pid, pattern) do
    eventually(fn -> Enum.find(user_state(pid).model.notices, &(&1 =~ pattern)) end)
  end

  test "the status area says what failed, how often and when it is tried next" do
    {_remote, _sid, pid, screen} = on_a_pod([stuck("s-stuck", "pending", [])], "s-stuck")

    said =
      "Could not wake: its workspace archive is missing from storage. Tried 3 times, next in 3 min."

    assert eventually(fn -> screen_text(pid, screen) =~ said end)
    assert screen_text(pid, screen) =~ "/retry tries it now"
    refute screen_text(pid, screen) =~ "waiting for a free place"
  end

  test "/retry asks the plane to try now, and the session wakes" do
    {remote, _sid, pid, screen} = on_a_pod([stuck("s-stuck", "pending", [])], "s-stuck")

    run(pid, "/retry")

    assert await_notice(pid, "tried again") == NotWoken.retried(:ok)

    assert [%{"session_id" => "s-stuck"}] =
             for({"session.retry", params} <- FakeRemote.calls(remote), do: params)

    assert eventually(fn -> not (screen_text(pid, screen) =~ "Could not wake") end)
  end

  test "one parked read-only for it says so, and /retry is refused in the plane's words" do
    {_remote, _sid, pid, screen} = on_a_pod([stuck("s-parked", "read_only", [])], "s-parked")

    said =
      "Could not wake: its workspace archive is missing from storage. Tried 3 times, and it is read-only now."

    assert eventually(fn -> screen_text(pid, screen) =~ said end)

    run(pid, "/retry")
    assert await_notice(pid, "read-only") == "this session is read-only, and nothing wakes it"
  end
end
