defmodule Troupe.QuestionClientTest do
  @moduledoc """
  `ask_user` from the client's side (Decision 106): the question arrives as the menu the
  model draws, the answer goes back as `question.answer`, and the agent goes on with it.
  """

  use ExUnit.Case, async: false

  import Troupe.TestHelpers
  import Troupe.TUIHelpers

  alias Troupe.Client

  @script [
    {:tools,
     [
       {"ask_user",
        %{
          "question" => "Which colour?",
          "options" => ["red", %{"label" => "blue", "description" => "the calm one"}]
        }}
     ]},
    {:text, "Blue it is."},
    {:finish, "picked blue"}
  ]

  test "the question arrives with its options, and the answer is the tool's result" do
    {sid, _, _ws} = start_session!(script: @script)
    say!(sid, "pick a colour")

    asked = await_event("root", :question_asked)
    assert asked.data.question == "Which colour?"
    assert asked.data.multiple == false

    assert asked.data.options == [
             %{label: "red", description: nil},
             %{label: "blue", description: "the calm one"}
           ]

    :ok = Client.answer(sid, asked.data.call_id, "blue")
    answered = await_event("root", :question_answered)
    assert answered.data.call_id == asked.data.call_id
    assert answered.data.text == "blue"

    completed = await_event("root", :tool_call_completed)
    assert completed.data.ok
    assert completed.data.content =~ "blue"
    await_done()
  end

  test "the TUI draws the menu and a digit answers it" do
    {sid, _, _ws} = start_session!(script: @script)
    {pid, session} = start_tui(sid)

    # The session's own agent asks it, as a headless run's does; a line typed on the
    # command line would start a branch instead (TUI Decision 155).
    say!(sid, "pick a colour")

    await_event("root", :question_asked)
    eventually(fn -> Map.has_key?(user_state(pid).model.windows, "root") end)
    press(pid, "1")
    assert user_state(pid).focus == {:window, "root"}
    eventually(fn -> screen_text(pid, session) =~ "Which colour?" end)
    eventually(fn -> screen_text(pid, session) =~ "blue" end)

    # The second option, by its number.
    press(pid, "2")
    answered = await_event("root", :question_answered)
    assert answered.data.text == "blue"
    await_done()
    eventually(fn -> screen_text(pid, session) =~ "Blue it is." end)
  end

  @batch [
    {:tools,
     [
       {"ask_user",
        %{
          "questions" => [
            %{"id" => "colour", "question" => "Which colour?", "options" => ["red", "blue"]},
            %{
              "id" => "extras",
              "question" => "Which extras?",
              "options" => ["tests", "docs"],
              "multiple" => true
            },
            %{"id" => "why", "question" => "Anything else?"}
          ]
        }}
     ]},
    {:text, "Noted."},
    {:finish, "asked"}
  ]

  test "several questions are answered from the window with keys" do
    {sid, _, _ws} = start_session!(script: @batch)
    {pid, session} = start_tui(sid)

    say!(sid, "ask me")
    asked = await_event("root", :question_asked)

    assert [%{id: "colour"}, %{id: "extras", multiple: true}, %{id: "why", options: []}] =
             asked.data.questions

    eventually(fn -> Map.has_key?(user_state(pid).model.windows, "root") end)
    press(pid, "1")
    eventually(fn -> screen_text(pid, session) =~ "▸ 1. Which colour?" end)
    text = screen_text(pid, session)
    assert text =~ "2. Which extras? — needs an answer"
    assert text =~ "3. Anything else? — needs an answer"

    # A required question with nothing stays where it is.
    press(pid, "enter")
    eventually(fn -> screen_text(pid, session) =~ "question 1 needs an answer" end)

    # A digit takes a single choice and moves on; in a multiple one digits tick.
    press(pid, "2")
    eventually(fn -> screen_text(pid, session) =~ "▸ 2. Which extras?" end)
    assert screen_text(pid, session) =~ "1. Which colour? — blue"
    press(pid, "1")
    press(pid, "2")
    eventually(fn -> screen_text(pid, session) =~ "[x] docs" end)
    press(pid, "enter")

    # Typed words and Enter move on to the Send row.
    eventually(fn -> screen_text(pid, session) =~ "▸ 3. Anything else?" end)
    type(pid, "it is calm")
    press(pid, "enter")
    eventually(fn -> screen_text(pid, session) =~ "▸ Send" end)

    # Tab goes round the questions with the box empty, and opens no agent switcher.
    press(pid, "tab")
    eventually(fn -> screen_text(pid, session) =~ "▸ 1. Which colour?" end)
    refute user_state(pid).focus == :switcher
    press(pid, "back_tab", ["shift"])
    eventually(fn -> screen_text(pid, session) =~ "▸ Send" end)

    press(pid, "enter")
    answered = await_event("root", :question_answered)

    assert answered.data.answers == %{
             "colour" => "blue",
             "extras" => "tests, docs",
             "why" => "it is calm"
           }

    await_done()
    eventually(fn -> screen_text(pid, session) =~ "Noted." end)
  end
end
