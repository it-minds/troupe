defmodule Troupe.UI.TUI.QuestionDraft do
  @moduledoc """
  The person's draft of the answers to several questions asked at once: which question the
  keys are on (`at`, an index into the list, or `:send` for the row after the last) and what
  each has so far (`answers`, by id: ticked or picked labels and typed words).

  Kept with the call it belongs to and dropped with it, so a question answered elsewhere
  and replaced by another never inherits what was picked. Pure: the keys change it and the
  window draws it, from the same functions.
  """

  @type part :: %{
          id: String.t(),
          question: String.t(),
          options: [%{label: String.t()}],
          multiple: boolean(),
          required: boolean()
        }

  @type entry :: %{selected: [String.t()], words: String.t()}

  @type t :: %{
          call_id: String.t(),
          selected: [String.t()],
          at: non_neg_integer() | :send,
          answers: %{String.t() => entry()}
        }

  @empty %{selected: [], words: ""}

  @doc "A fresh draft for a call."
  @spec new(String.t()) :: t()
  def new(call_id), do: %{call_id: call_id, selected: [], at: 0, answers: %{}}

  @doc "The draft of this call's question: `draft` when it is one, else a fresh one."
  @spec for_call(map() | nil, map()) :: t()
  def for_call(%{call_id: id, at: _, answers: _} = draft, %{call_id: id}), do: draft
  def for_call(_draft, %{call_id: id}), do: new(id)

  @doc "What the question with `id` has so far."
  @spec entry(t(), String.t()) :: entry()
  def entry(draft, id), do: Map.get(draft.answers, id, @empty)

  @doc "What a question's draft sends: the labels, then the words, joined with a comma."
  @spec value(t(), part()) :: String.t()
  def value(draft, part) do
    %{selected: selected, words: words} = entry(draft, part.id)
    Enum.join(selected ++ Enum.reject([String.trim(words)], &(&1 == "")), ", ")
  end

  @doc "The answers to send, by id, without the blank ones."
  @spec values(t(), [part()]) :: %{String.t() => String.t()}
  def values(draft, parts) do
    for part <- parts, value = value(draft, part), value != "", into: %{}, do: {part.id, value}
  end

  @doc "The indices of the required questions with nothing yet."
  @spec missing(t(), [part()]) :: [non_neg_integer()]
  def missing(draft, parts) do
    for {part, at} <- Enum.with_index(parts), part.required, value(draft, part) == "", do: at
  end

  @doc "The question after this one, or the Send row after the last."
  @spec next(t(), [part()]) :: t()
  def next(draft, parts), do: move(draft, parts, 1)

  @doc "Tab (`1`) and Shift-Tab (`-1`): round the questions and the Send row."
  @spec move(t(), [part()], 1 | -1) :: t()
  def move(draft, parts, step) do
    stops = length(parts) + 1
    index = if draft.at == :send, do: stops - 1, else: draft.at
    index = rem(index + step + stops, stops)
    %{draft | at: if(index == stops - 1, do: :send, else: index)}
  end

  @doc """
  A digit. In a question it takes the option in a single choice, and moves on, or ticks it
  in a multiple choice; on the Send row it goes back to that question. `:none` for a digit
  that names nothing here, which is then typed.
  """
  @spec digit(t(), [part()], pos_integer()) :: {:ok, t()} | :none
  def digit(%{at: :send} = draft, parts, n) do
    if n <= length(parts), do: {:ok, %{draft | at: n - 1}}, else: :none
  end

  def digit(draft, parts, n) do
    part = Enum.at(parts, draft.at)

    case Enum.at(part.options, n - 1) do
      nil -> :none
      %{label: label} -> {:ok, pick(draft, parts, part, label)}
    end
  end

  defp pick(draft, parts, %{multiple: false} = part, label),
    do: draft |> put(part.id, %{selected: [label], words: ""}) |> next(parts)

  defp pick(draft, _parts, part, label) do
    %{selected: selected} = entry = entry(draft, part.id)
    selected = if label in selected, do: List.delete(selected, label), else: selected ++ [label]
    put(draft, part.id, %{entry | selected: selected})
  end

  @doc "Typed words and Enter: stored, and on to the next. A single choice's pick gives way."
  @spec words(t(), [part()], String.t()) :: t()
  def words(%{at: at} = draft, parts, text) when is_integer(at) do
    part = Enum.at(parts, at)
    entry = entry(draft, part.id)
    selected = if part.multiple, do: entry.selected, else: []
    draft |> put(part.id, %{selected: selected, words: text}) |> next(parts)
  end

  @doc """
  Enter with an empty box in a question: what is there is kept and the next one comes, and a
  required question with nothing stays where it is.
  """
  @spec enter(t(), [part()]) :: {:ok, t()} | :required
  def enter(%{at: at} = draft, parts) when is_integer(at) do
    part = Enum.at(parts, at)

    if part.required and value(draft, part) == "",
      do: :required,
      else: {:ok, next(draft, parts)}
  end

  defp put(draft, id, entry), do: %{draft | answers: Map.put(draft.answers, id, entry)}
end
