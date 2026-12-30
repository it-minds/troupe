defmodule Troupe.Tools.AskUser do
  @moduledoc """
  Ask the person a question, or several that belong together, and wait for the answer.

  A question may carry a list of options. A client then offers them as a numbered menu
  instead of an empty input box, and `multiple` decides whether the reader picks one or
  toggles several. Typing a free-text answer stays available either way, so an option
  list is a shortcut and never a cage.

  Several questions that do not depend on one another go in one call (`questions`), and
  are one open question under this call's id with a part each: everything that counts,
  sleeps, wakes or notifies on an open question reads the call id. Each part has an id,
  and the answer is a map from id to text, so nothing turns on order or prompt wording.

  The waiting is `Troupe.Session.Questions`': the tool task blocks there until
  `question.answer` arrives, and the answer is the tool's result.
  """

  @behaviour Troupe.Tool

  alias Troupe.Agent.Server
  alias Troupe.Session.Questions
  alias Troupe.Tool

  # One per digit key in the terminal.
  @max_options 9
  # What a card and a terminal window show without becoming a form.
  @max_questions 6

  @typep part :: %{
           id: String.t(),
           question: String.t(),
           options: [map()],
           multiple: boolean(),
           required: boolean()
         }

  @impl Troupe.Tool
  def name, do: "ask_user"

  @impl Troupe.Tool
  def description do
    "Ask the user a question and wait for the answer. Use it only when you genuinely " <>
      "cannot proceed without a decision from the user. Pass `options` to offer concrete " <>
      "choices (at most #{@max_options}; the user picks by number and can still type " <>
      "something else), and `multiple: true` when several may be chosen at once. " <>
      "Put questions that belong together in one call, as `questions` (2 to #{@max_questions}); " <>
      "ask one at a time only when the next depends on the answer."
  end

  @impl Troupe.Tool
  def schema do
    %{
      "type" => "object",
      "properties" => %{
        "question" => %{"type" => "string", "description" => "One question. Not with `questions`."},
        "options" => options_schema(),
        "multiple" => multiple_schema(),
        "questions" => %{
          "type" => "array",
          "description" =>
            "2 to #{@max_questions} questions asked together and answered together. Not with `question`.",
          "items" => %{
            "type" => "object",
            "properties" => %{
              "id" => %{
                "type" => "string",
                "description" =>
                  "Names the answer: 1 to 40 letters, digits, `_` or `-`. Defaults to q1, q2 and so on."
              },
              "question" => %{"type" => "string"},
              "options" => options_schema(),
              "multiple" => multiple_schema(),
              "required" => %{
                "type" => "boolean",
                "description" => "Whether it must be answered. Defaults to true."
              }
            },
            "required" => ["question"]
          }
        }
      }
    }
  end

  defp options_schema do
    %{
      "type" => "array",
      "description" =>
        "Concrete answers to offer, at most #{@max_options}. Each is a plain string, or an object with `label` and an optional `description`.",
      "items" => %{
        "type" => "object",
        "properties" => %{
          "label" => %{"type" => "string"},
          "description" => %{"type" => "string"}
        },
        "required" => ["label"]
      }
    }
  end

  defp multiple_schema do
    %{"type" => "boolean", "description" => "Whether more than one option may be selected. Defaults to false."}
  end

  @impl Troupe.Tool
  def default_permission, do: :auto

  @impl Troupe.Tool
  def run(args, ctx) do
    case request(args) do
      {:one, question} ->
        ctx
        |> ask(question)
        |> answered()

      {:batch, parts} ->
        ctx
        |> ask(%{question: fallback(parts), options: [], multiple: false, questions: parts})
        |> answered(parts)

      {:error, _reason} = error ->
        error
    end
  end

  # The time the question waits on the person is not the agent's working time.
  defp ask(ctx, question) do
    asked = Map.merge(%{call_id: ctx.call_id, agent_path: ctx.agent_path}, question)
    Server.waiting_on_person(ctx.agent_pid, ctx.call_id, fn -> Questions.ask(ctx.session_id, asked) end)
  end

  defp request(args) do
    case {present?(args, "question"), present?(args, "questions")} do
      {true, true} -> invalid("pass `question` or `questions`, not both")
      {false, false} -> invalid("missing required argument \"question\" (or `questions`)")
      {true, false} -> one(args)
      {false, true} -> batch(args["questions"])
    end
  end

  defp present?(args, key), do: Map.get(args, key) not in [nil, ""]

  defp one(args) do
    with {:ok, _question} <- Tool.fetch_string(args, "question") do
      {:one, normalize(args)}
    end
  end

  defp batch(list) do
    case normalize_batch(list) do
      {:ok, [only]} -> {:one, Map.take(only, [:question, :options, :multiple])}
      {:ok, parts} -> {:batch, parts}
      {:error, reason} -> invalid(reason)
    end
  end

  defp invalid(reason), do: {:error, {:invalid_args, reason}}

  @doc """
  Normalises the `questions` of one call: each entry as `normalize/1` has it, with its id
  and whether it must be answered. A list it cannot ask says why, and nothing is asked.
  """
  @spec normalize_batch(term()) :: {:ok, [part()]} | {:error, String.t()}
  def normalize_batch([]), do: {:error, "`questions` is empty"}

  def normalize_batch(list) when is_list(list) and length(list) > @max_questions,
    do: {:error, "`questions` holds at most #{@max_questions} questions, not #{length(list)}"}

  def normalize_batch(list) when is_list(list) do
    list
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {entry, at}, {:ok, parts} ->
      case part(entry, at) do
        {:ok, part} -> {:cont, {:ok, [part | parts]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, parts} -> parts |> Enum.reverse() |> distinct()
      {:error, _} = error -> error
    end
  end

  def normalize_batch(_other), do: {:error, "`questions` must be a list"}

  defp part(entry, at) when is_map(entry) do
    normal = normalize(entry)

    cond do
      normal.question == "" ->
        {:error, "question #{at} of `questions` has no `question`"}

      not valid_id?(entry["id"]) ->
        {:error, "question #{at} has a malformed `id`: 1 to 40 letters, digits, `_` or `-`"}

      true ->
        {:ok,
         Map.merge(normal, %{
           id: entry["id"] || "q#{at}",
           required: Map.get(entry, "required") not in [false, "false"]
         })}
    end
  end

  defp part(_entry, at), do: {:error, "question #{at} of `questions` must be an object"}

  defp valid_id?(nil), do: true
  defp valid_id?(id) when is_binary(id), do: Regex.match?(~r/\A[A-Za-z0-9_-]{1,40}\z/, id)
  defp valid_id?(_other), do: false

  defp distinct(parts) do
    ids = Enum.map(parts, & &1.id)

    case ids -- Enum.uniq(ids) do
      [] -> {:ok, parts}
      [twice | _] -> {:error, "two questions have the id `#{twice}`"}
    end
  end

  # What a client from before batches reads as the question: the whole list, to be
  # answered with one text.
  defp fallback(parts) do
    listed =
      parts
      |> Enum.with_index(1)
      |> Enum.map(fn {part, at} ->
        optional = if part.required, do: "", else: " (optional)"

        ["#{at}. #{part.question}#{optional}" | Enum.map(part.options, &option_line/1)]
        |> Enum.join("\n")
      end)

    Enum.join(["#{length(parts)} questions:" | listed], "\n")
  end

  defp option_line(%{label: label, description: nil}), do: "   - #{label}"
  defp option_line(%{label: label, description: description}), do: "   - #{label}: #{description}"

  defp answered({:ok, ""}), do: {:ok, "(the user answered with nothing)"}
  defp answered({:ok, text}), do: {:ok, text}
  defp answered({:error, :unattended}), do: unattended()

  # Each question with its answer under its id, in the order they were asked.
  defp answered({:ok, %{answers: nil, text: text}}, _parts),
    do: {:ok, "The user answered all the questions in one text:\n" <> text}

  defp answered({:ok, %{answers: answers}}, parts) do
    {:ok,
     Enum.map_join(parts, "\n", fn part ->
       "[#{part.id}] #{part.question}\n#{Map.get(answers, part.id, "(left blank)")}"
     end)}
  end

  defp answered({:error, :unattended}, _parts), do: unattended()

  defp unattended, do: {:error, "nobody is attached to this session to answer; decide yourself or finish"}

  @doc "The largest number of options a question may offer, one per digit key."
  @spec max_options() :: pos_integer()
  def max_options, do: @max_options

  @doc """
  Normalises whatever the model sent.

  Models are loose with this shape: options arrive as bare strings, as objects under
  `label`/`name`/`value`/`text`, with blank or duplicate labels, or in their hundreds.
  Everything is coerced here, once, so the event, the client and the answer agree on
  what was offered.
  """
  @spec normalize(map()) :: %{question: String.t(), options: [map()], multiple: boolean()}
  def normalize(input) when is_map(input) do
    %{
      question: input |> Map.get("question") |> text() |> String.trim(),
      options: input |> Map.get("options") |> normalize_options(),
      multiple: Map.get(input, "multiple") in [true, "true"]
    }
  end

  def normalize(_input), do: %{question: "", options: [], multiple: false}

  defp text(value) when is_binary(value), do: value
  defp text(value) when is_number(value) or is_atom(value), do: to_string(value)
  defp text(_other), do: ""

  defp normalize_options(list) when is_list(list) do
    list
    |> Enum.map(&normalize_option/1)
    |> Enum.reject(&(&1.label == ""))
    |> Enum.uniq_by(& &1.label)
    |> Enum.take(@max_options)
  end

  defp normalize_options(_other), do: []

  defp normalize_option(label) when is_binary(label), do: %{label: one_line(label), description: nil}

  defp normalize_option(option) when is_map(option) do
    label =
      Enum.find_value(["label", "name", "value", "text", "title"], "", fn key ->
        case Map.get(option, key) do
          value when is_binary(value) or is_number(value) -> to_string(value)
          _ -> nil
        end
      end)

    %{label: one_line(label), description: description(option)}
  end

  defp normalize_option(other) when is_number(other), do: %{label: to_string(other), description: nil}
  defp normalize_option(_other), do: %{label: "", description: nil}

  defp description(option) do
    case Map.get(option, "description") || Map.get(option, "detail") do
      value when is_binary(value) ->
        case one_line(value) do
          "" -> nil
          text -> text
        end

      _ ->
        nil
    end
  end

  defp one_line(text), do: text |> String.replace(~r/\s+/u, " ") |> String.trim()
end
