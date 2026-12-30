defmodule Troupe.Tools.AskUserTest do
  @moduledoc """
  `ask_user` hands a decision to a person (Decision 651): the question is a durable
  event, the tool waits, the answer over the wire is its result, and nobody there means
  an error the model can act on rather than a wait.
  """

  use Troupe.SessionCase, async: true

  alias Troupe.Session.Questions
  alias Troupe.Tools.AskUser

  test "the agent asks, a person answers, and the answer is what the tool returns", context do
    %{session: session} =
      start_session(context,
        steps: [
          {:tools,
           [
             {"ask_user",
              %{
                "question" => "Which colour?",
                "options" => ["red", %{"label" => "blue", "description" => "the calm one"}, ""],
                "multiple" => false
              }}
           ]},
          {:text_and_tools, "Blue it is.", [{"finish", finished("picked")}]}
        ]
      )

    sid = session.id
    :ok = Troupe.subscribe(sid)
    Troupe.send_input(sid, "pick a colour")

    assert_receive {:troupe_event, ^sid, %Event{type: "question_asked", data: asked}}, 5_000
    assert asked["question"] == "Which colour?"
    assert asked["multiple"] == false

    assert asked["options"] == [
             %{"label" => "red", "description" => nil},
             %{"label" => "blue", "description" => "the calm one"}
           ]

    assert [%{call_id: call_id}] = Questions.pending(sid)
    assert call_id == asked["call_id"]

    :ok = Troupe.answer(sid, call_id, "blue")

    assert_receive {:troupe_event, ^sid, %Event{type: "question_answered", data: answered}}, 5_000
    assert answered["call_id"] == call_id
    assert answered["text"] == "blue"

    assert_receive {:troupe_event, ^sid, %Event{type: "tool_call_completed", data: completed}}, 5_000
    assert completed["name"] == "ask_user"
    assert completed["ok"] == true
    assert (completed["result"] || completed["content"]) =~ "blue"

    assert_receive {:troupe_event, ^sid, %Event{type: "agent_done", agent: ["root"]}}, 5_000
    assert Questions.pending(sid) == []
  end

  test "an unattended session answers at once that nobody is there", context do
    %{session: session} =
      start_session(context,
        config_overrides: [approvals: :deny],
        steps: [
          {:tools, [{"ask_user", %{"question" => "Ship it?"}}]},
          {:text_and_tools, "Deciding alone.", [{"finish", finished("decided")}]}
        ]
      )

    sid = session.id
    :ok = Troupe.subscribe(sid)
    Troupe.send_input(sid, "go")

    assert_receive {:troupe_event, ^sid, %Event{type: "question_asked"}}, 5_000
    assert_receive {:troupe_event, ^sid, %Event{type: "tool_call_completed", data: completed}}, 5_000
    assert completed["ok"] == false
    assert_receive {:troupe_event, ^sid, %Event{type: "agent_done", agent: ["root"]}}, 5_000
  end

  @three [
    %{"id" => "colour", "question" => "Which colour?", "options" => ["red", "blue"]},
    %{"id" => "extras", "question" => "Which extras?", "options" => ["tests", "docs"], "multiple" => true},
    %{"id" => "why", "question" => "Anything else?"}
  ]

  defp batch_session(context, args) do
    %{session: session} =
      start_session(context,
        steps: [
          {:tools, [{"ask_user", args}]},
          {:text_and_tools, "Noted.", [{"finish", finished("asked")}]}
        ]
      )

    :ok = Troupe.subscribe(session.id)
    Troupe.send_input(session.id, "ask me")
    session.id
  end

  defp asked(sid) do
    assert_receive {:troupe_event, ^sid, %Event{type: "question_asked", data: asked}}, 5_000
    asked
  end

  defp result(sid) do
    assert_receive {:troupe_event, ^sid, %Event{type: "tool_call_completed", data: %{"name" => "ask_user"} = done}},
                   5_000

    done["result"] || done["content"]
  end

  test "several questions are one open question, and each answer comes back against its id", context do
    sid = batch_session(context, %{"questions" => @three})
    asked = asked(sid)

    assert [%{"id" => "colour"}, %{"id" => "extras", "multiple" => true}, %{"id" => "why", "options" => []}] =
             asked["questions"]

    assert Enum.all?(asked["questions"], & &1["required"])
    assert asked["options"] == [] and asked["multiple"] == false
    assert asked["question"] =~ "3 questions:\n1. Which colour?\n   - red\n   - blue\n2. Which extras?"

    :ok =
      Troupe.answer(sid, asked["call_id"], %{
        answers: %{"why" => "it is calm", "colour" => "blue", "extras" => "tests, docs"}
      })

    assert_receive {:troupe_event, ^sid, %Event{type: "question_answered", data: answered}}, 5_000
    assert answered["answers"] == %{"colour" => "blue", "extras" => "tests, docs", "why" => "it is calm"}
    assert answered["text"] == "colour: blue\nextras: tests, docs\nwhy: it is calm"

    assert result(sid) ==
             "[colour] Which colour?\nblue\n[extras] Which extras?\ntests, docs\n[why] Anything else?\nit is calm"

    assert Questions.pending(sid) == []
  end

  test "a batch the tool cannot ask says why, and nothing is asked", context do
    one = %{"question" => "Q?"}

    refused = [
      {%{"question" => "Q?", "questions" => @three}, "not both"},
      {%{}, "missing required argument"},
      {%{"questions" => []}, "is empty"},
      {%{"questions" => List.duplicate(one, 7)}, "at most 6"},
      {%{"questions" => [%{"id" => "a", "question" => "Q?"}, %{"id" => "a", "question" => "R?"}]}, "two questions"},
      {%{"questions" => [%{"question" => "Q?"}, %{"id" => "q1", "question" => "R?"}]}, "two questions"},
      {%{"questions" => [%{"id" => "not an id", "question" => "Q?"}, one]}, "malformed `id`"},
      {%{"questions" => [one, %{"question" => "  "}]}, "has no `question`"}
    ]

    # One session and one refused call a turn: a session a case is too slow for one test.
    calls = Enum.map(refused, fn {args, _why} -> {:tools, [{"ask_user", args}]} end)

    %{session: session} =
      start_session(context, steps: calls ++ [{:text_and_tools, "Noted.", [{"finish", finished("asked")}]}])

    :ok = Troupe.subscribe(session.id)
    Troupe.send_input(session.id, "ask me")
    sid = session.id

    for {_args, why} <- refused, do: assert(result(sid) =~ why)

    refute_received {:troupe_event, ^sid, %Event{type: "question_asked"}}
  end

  test "ids are filled in, and a list of one is a plain question", context do
    sid = batch_session(context, %{"questions" => [%{"question" => "A?"}, %{"question" => "B?"}]})
    assert Enum.map(asked(sid)["questions"], & &1["id"]) == ["q1", "q2"]

    sid = batch_session(context, %{"questions" => [%{"id" => "only", "question" => "Alone?", "options" => ["y"]}]})
    asked = asked(sid)
    assert asked["question"] == "Alone?"
    assert [%{"label" => "y"}] = asked["options"]
    refute Map.has_key?(asked, "questions")

    :ok = Troupe.answer(sid, asked["call_id"], "y")
    assert result(sid) == "y"
  end

  test "a required question left blank is refused and stays open; an optional one may be blank", context do
    sid =
      batch_session(context, %{
        "questions" => [
          %{"id" => "a", "question" => "A?"},
          %{"id" => "b", "question" => "B?"},
          %{"id" => "c", "question" => "C?", "required" => false}
        ]
      })

    %{"call_id" => call_id} = asked(sid)

    assert {:error, "these still need an answer: a, b"} =
             Troupe.answer(sid, call_id, %{answers: %{"a" => "  ", "c" => "x"}})

    assert {:error, _} = Troupe.answer(sid, call_id, %{answers: %{"a" => "1", "b" => "2", "z" => "3"}})
    assert {:error, _} = Troupe.answer(sid, call_id, %{answers: %{"a" => 1, "b" => "2"}})
    assert {:error, _} = Troupe.answer(sid, call_id, "  ")
    assert [%{call_id: ^call_id}] = Questions.pending(sid)

    :ok = Troupe.answer(sid, call_id, %{answers: %{"a" => "1", "b" => "2", "c" => " "}})
    assert result(sid) == "[a] A?\n1\n[b] B?\n2\n[c] C?\n(left blank)"

    # A second answer changes nothing and is accepted.
    assert Troupe.answer(sid, call_id, %{answers: %{}}) == :ok
  end

  test "a text answers the whole batch, for a client that knows no better", context do
    sid = batch_session(context, %{"questions" => @three})
    %{"call_id" => call_id} = asked(sid)

    :ok = Troupe.answer(sid, call_id, "blue, tests, no")
    assert result(sid) == "The user answered all the questions in one text:\nblue, tests, no"
  end

  test "answers by id are refused for a question with one part", context do
    sid = batch_session(context, %{"question" => "Ship it?"})
    %{"call_id" => call_id} = asked(sid)

    assert {:error, _} = Troupe.answer(sid, call_id, %{answers: %{"q1" => "yes"}})
    :ok = Troupe.answer(sid, call_id, "yes")
    assert result(sid) == "yes"
  end

  test "normalize coerces what models send" do
    assert %{question: "Q", options: [], multiple: false} = AskUser.normalize(%{"question" => " Q "})

    assert %{options: options, multiple: true} =
             AskUser.normalize(%{
               "question" => "Q",
               "multiple" => "true",
               "options" => [
                 "  a\n b ",
                 %{"name" => "c", "detail" => "  d  "},
                 %{"value" => 3},
                 "a b",
                 nil,
                 %{}
               ]
             })

    assert options == [
             %{label: "a b", description: nil},
             %{label: "c", description: "d"},
             %{label: "3", description: nil}
           ]

    many = AskUser.normalize(%{"question" => "Q", "options" => Enum.map(1..20, &"o#{&1}")})
    assert length(many.options) == AskUser.max_options()
  end
end
