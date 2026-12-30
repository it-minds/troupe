defmodule Troupe.UI.TUI.QuestionDraftTest do
  @moduledoc "The draft of several answers: moves, picks and what is still missing."

  use ExUnit.Case, async: true

  alias Troupe.UI.TUI.QuestionDraft

  @parts [
    %{
      id: "a",
      question: "A?",
      options: [%{label: "x"}, %{label: "y"}],
      multiple: false,
      required: true
    },
    %{
      id: "b",
      question: "B?",
      options: [%{label: "p"}, %{label: "q"}],
      multiple: true,
      required: true
    },
    %{id: "c", question: "C?", options: [], multiple: false, required: false}
  ]

  test "Tab goes round the questions and the Send row" do
    draft = QuestionDraft.new("1")

    ats =
      Enum.scan(1..4, draft, fn _, d -> QuestionDraft.move(d, @parts, 1) end) |> Enum.map(& &1.at)

    assert ats == [1, 2, :send, 0]
    assert QuestionDraft.move(draft, @parts, -1).at == :send
  end

  test "a digit takes a single choice and moves on, ticks a multiple one, and goes back from Send" do
    {:ok, draft} = QuestionDraft.digit(QuestionDraft.new("1"), @parts, 2)
    assert draft.at == 1
    assert QuestionDraft.values(draft, @parts) == %{"a" => "y"}

    {:ok, draft} = QuestionDraft.digit(draft, @parts, 1)
    {:ok, draft} = QuestionDraft.digit(draft, @parts, 2)
    {:ok, draft} = QuestionDraft.digit(draft, @parts, 1)
    assert draft.at == 1
    assert QuestionDraft.values(draft, @parts)["b"] == "q"

    assert QuestionDraft.digit(draft, @parts, 9) == :none
    assert {:ok, %{at: 1}} = QuestionDraft.digit(%{draft | at: :send}, @parts, 2)
  end

  test "words take a single choice's place and stand beside ticks, and Enter keeps what is there" do
    {:ok, draft} = QuestionDraft.digit(QuestionDraft.new("1"), @parts, 1)
    draft = QuestionDraft.words(%{draft | at: 0}, @parts, "green")
    assert QuestionDraft.values(draft, @parts) == %{"a" => "green"}

    {:ok, draft} = QuestionDraft.digit(draft, @parts, 1)
    draft = QuestionDraft.words(draft, @parts, " and r ")
    assert QuestionDraft.values(draft, @parts)["b"] == "p, and r"

    assert QuestionDraft.enter(%{draft | at: 0}, @parts) == {:ok, %{draft | at: 1}}
  end

  test "what is missing is the required questions with nothing, and Enter stays on one" do
    draft = QuestionDraft.new("1")
    assert QuestionDraft.missing(draft, @parts) == [0, 1]
    assert QuestionDraft.enter(draft, @parts) == :required
    assert {:ok, _} = QuestionDraft.enter(%{draft | at: 2}, @parts)
  end

  test "a draft belongs to its call" do
    draft = %{QuestionDraft.new("1") | at: 2}
    assert QuestionDraft.for_call(draft, %{call_id: "1"}) == draft
    assert QuestionDraft.for_call(draft, %{call_id: "2"}) == QuestionDraft.new("2")
  end
end
