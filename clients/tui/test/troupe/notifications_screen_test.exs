defmodule Troupe.NotificationsScreenTest do
  @moduledoc """
  `/notifications`: what the person chose to be told of and where, read from
  `me.notifications` as `FakeRemote` answers it, read-only: the line that says where it is
  changed, the matrix of events by channels with the person's own webhook by the name they
  gave it, each channel in words with `gone` where it is, a block per channel where the
  columns do not fit, a plane from before it said to be one, and Esc closing. Drawn on the
  headless renderer.
  """

  use ExUnit.Case, async: false

  import Troupe.RemoteHelpers
  import Troupe.TestHelpers
  import Troupe.TUIHelpers

  @events ~w(waiting turn_ended loop_stopped run_ended run_failed)

  @answer %{
    "instances" => ["app", "push", "eng-chat", "slack-dm.0a1b2c3d"],
    "kinds" => ["app", "push", "eng-chat", "slack-dm.0a1b2c3d"],
    "events" =>
      for event <- @events do
        %{
          "event" => event,
          "channels" => %{
            "app" => event != "turn_ended",
            "push" => true,
            "eng-chat" => false,
            "slack-dm.0a1b2c3d" => event == "waiting"
          }
        }
      end,
    "webhooks" => [
      %{"name" => "eng-chat", "scope" => "team", "team" => "core", "state" => "gone"},
      %{
        "name" => "slack-dm.0a1b2c3d",
        "scope" => "person",
        "team" => nil,
        "state" => "ok",
        "label" => "slack-dm",
        "host" => "hooks.slack.com"
      }
    ],
    "own_most" => 3
  }

  defp on_screen(opts \\ [], width \\ 120) do
    {remote, url} = start_remote!([transport: :http] ++ opts)
    login!(remote, url)
    {sid, _, _} = start_session!(script: [])
    start_tui(sid, height: 50, width: width)
  end

  defp open(pid) do
    type(pid, "/notifications")
    press(pid, "enter")
    eventually(fn -> user_state(pid).focus == :notifications end)
  end

  test "shows the matrix read-only, with where to change it and each channel in words" do
    {pid, session} = on_screen(notifications: @answer)
    open(pid)

    text = screen_text(pid, session)
    assert text =~ "notifications — read from your platform"
    assert text =~ "Notifications page of the Troupe desktop app"
    assert text =~ ~r/app\s+browsers\s+eng-chat\s+slack-dm/
    assert text =~ ~r/Waiting for you\s+on\s+on\s+off\s+on/
    assert text =~ ~r/A turn finished or failed\s+off\s+on\s+off\s+off/
    assert text =~ "slack-dm  yours, posting to hooks.slack.com"
    assert text =~ "eng-chat  the team core's chat channel · gone"
    # The person's own is never named by its row's suffix.
    refute text =~ "0a1b2c3d"
    assert text =~ "read-only"

    # No key changes a choice; Esc closes.
    press(pid, " ")
    press(pid, "enter")
    assert user_state(pid).focus == :notifications
    press(pid, "esc")
    eventually(fn -> user_state(pid).focus == :command end)
  end

  test "puts each channel in a block of its own where the columns do not fit" do
    {pid, session} = on_screen([notifications: @answer], 48)
    open(pid)

    text = screen_text(pid, session)
    assert text =~ ~r/slack-dm\s*║/
    assert text =~ ~r/^║  Waiting for you\s+on\s+║/m
    assert text =~ ~r/^║    gone: nothing is posted/m
  end

  test "shows the app and the browsers alone, and nothing of chat, from a plane with chat channels off (#1455)" do
    off = %{
      "instances" => ["app", "push"],
      "kinds" => ["app", "push"],
      "events" =>
        for(
          event <- @events,
          do: %{"event" => event, "channels" => %{"app" => true, "push" => true}}
        )
    }

    {pid, session} = on_screen(notifications: off)
    open(pid)

    text = screen_text(pid, session)
    assert text =~ ~r/app\s+browsers\s*║/
    assert text =~ ~r/Waiting for you\s+on\s+on\s*║/
    refute text =~ ~r/chat|webhook|posting to/i
  end

  test "says a plane from before it keeps nothing to show" do
    {pid, session} = on_screen()
    open(pid)
    assert screen_text(pid, session) =~ "from before me.notifications"
  end
end
