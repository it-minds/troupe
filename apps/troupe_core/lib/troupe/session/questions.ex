defmodule Troupe.Session.Questions do
  @moduledoc """
  Questions an agent asks a person, and the answers.

  The other half of `Troupe.Session.Approvals`: an approval is a yes or no about a tool
  call the agent already decided on, a question is the agent handing the decision over.
  `ask_user` blocks its tool task here until somebody answers over the wire
  (`question.answer`), or until the session says nobody will (`approvals: :deny`, the
  unattended mode), and the answer becomes the tool's result.

  A question may hold several parts (`questions`), answered together: the answer is then a
  map from part id to text, checked here before the question closes, so that no client can
  hand the agent a gap it was not meant to have. A client that knows only one text may
  still send one, and it is taken as the answer to all of it.

  Durable on both sides — `question_asked`, `question_answered` — because a question
  outlives dormancy exactly as an approval does: a person may come back to it days
  later, and a tool re-run after a restart must find its answer rather than ask twice.
  """

  use GenServer

  alias Troupe.Session.Log

  # `preview` is optional: text the question is about, which a client shows as it is
  # beneath the question, such as the prompt a workspace's command would send.
  @type question :: %{
          required(:call_id) => String.t(),
          required(:agent_path) => [String.t()],
          required(:question) => String.t(),
          required(:options) => [option()],
          required(:multiple) => boolean(),
          optional(:preview) => String.t(),
          optional(:questions) => [part()]
        }

  @type option :: %{label: String.t(), description: String.t() | nil}

  @type part :: %{
          required(:id) => String.t(),
          required(:question) => String.t(),
          required(:options) => [option()],
          required(:multiple) => boolean(),
          required(:required) => boolean()
        }

  # What `ask/2` returns for a question with parts: the map, or nil where one text answered
  # all of it, and the text the log holds.
  @type batch_answer :: %{answers: %{String.t() => String.t()} | nil, text: String.t()}

  # `asked` is what the log says was asked and never answered, read back at start-up: the
  # questions a session that slept mid-question asks again when it comes back.
  defstruct [:session_id, mode: :wait, pending: %{}, answered: %{}, asked: %{}]

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    session_id = Keyword.fetch!(opts, :session_id)
    GenServer.start_link(__MODULE__, opts, name: Troupe.Registry.questions(session_id))
  end

  @doc """
  Ask, and wait for the answer: a text, or a `t:batch_answer/0` for a question with parts.

  `:infinity`, like an approval: the timeout that matters is the tool's own, enforced by
  the agent killing the task. `{:error, :unattended}` is the answer of a session running
  in `:deny` mode, so the model hears that nobody is there rather than waiting forever.
  """
  @spec ask(String.t(), question()) :: {:ok, String.t() | batch_answer()} | {:error, :unattended}
  def ask(session_id, %{call_id: _, question: _} = question) do
    GenServer.call(Troupe.Registry.questions(session_id), {:ask, question}, :infinity)
  catch
    :exit, _ -> {:error, :unattended}
  end

  @doc """
  Answer an outstanding question. First complete answer wins.

  `answer` is one text, or `%{answers: %{id => text}}` for a question with parts.
  `{:error, sentence}` is an answer that does not fit the question, which stays open. A
  session with no question process to hear it is `:ok`, as is a question nobody asked.
  """
  @spec answer(
          String.t(),
          String.t(),
          String.t() | %{answers: map()},
          Troupe.Protocol.Event.Actor.t() | nil
        ) :: :ok | {:error, String.t()}
  def answer(session_id, call_id, answer, actor \\ nil) do
    GenServer.call(Troupe.Registry.questions(session_id), {:answer, call_id, answer, actor})
  catch
    :exit, _ -> :ok
  end

  @doc "Questions waiting for an answer, for a client that asks rather than replays."
  @spec pending(String.t()) :: [question()]
  def pending(session_id), do: GenServer.call(Troupe.Registry.questions(session_id), :pending)

  ## Server

  @impl GenServer
  def init(opts) do
    session_id = Keyword.fetch!(opts, :session_id)
    Process.set_label("troupe questions #{session_id}")
    state = %__MODULE__{session_id: session_id, mode: Keyword.get(opts, :mode, :wait)}
    {:ok, replay(state)}
  end

  defp replay(state) do
    state.session_id
    |> Log.replay()
    |> Enum.reduce(state, &fold/2)
  rescue
    _exception -> state
  catch
    :exit, _reason -> state
  end

  defp fold(%{type: "question_asked", data: %{"call_id" => id} = data} = event, state) do
    asked = %{agent_path: data["agent_path"] || event.agent, parts: logged_parts(data["questions"])}
    %{state | asked: Map.put(state.asked, id, asked)}
  end

  defp fold(%{type: "question_answered", data: %{"call_id" => id, "text" => text} = data}, state) do
    %{
      state
      | answered: Map.put(state.answered, id, {text, data["answers"]}),
        asked: Map.delete(state.asked, id)
    }
  end

  # A call closed off some other way — timed out, interrupted — is waiting for nobody.
  defp fold(%{type: "tool_call_completed", data: %{"call_id" => id}}, state),
    do: %{state | asked: Map.delete(state.asked, id)}

  defp fold(_event, state), do: state

  defp logged_parts([_ | _] = parts),
    do: Enum.map(parts, &%{id: &1["id"], required: &1["required"] != false})

  defp logged_parts(_other), do: nil

  @impl GenServer
  def handle_call({:ask, question}, from, state) do
    cond do
      # Already answered, and the tool is only asking again because the session came
      # back and re-dispatched it.
      Map.has_key?(state.answered, question.call_id) ->
        {:reply, {:ok, reply(question, Map.fetch!(state.answered, question.call_id))}, state}

      # Nobody to ask. The question is still written, so the transcript shows what the
      # agent wanted to know.
      state.mode == :deny ->
        Log.append(state.session_id, question.agent_path, :question_asked, describe(question))
        {:reply, {:error, :unattended}, state}

      true ->
        {caller, _tag} = from
        monitor = Process.monitor(caller)
        pending = Map.put(state.pending, question.call_id, %{from: from, monitor: monitor, question: question})
        Log.append(state.session_id, question.agent_path, :question_asked, describe(question))
        {:noreply, %{state | pending: pending}}
    end
  end

  def handle_call(:pending, _from, state) do
    {:reply, Enum.map(state.pending, fn {_id, entry} -> entry.question end), state}
  end

  # A question that is waiting here, or one asked before this tree started and not yet asked
  # again: answering a dormant session's question is what wakes it, so the answer can arrive
  # before the call it answers has gone back out, and is kept for when that call asks.
  #
  # Anything else is a second answer, or one to a question this session never asked:
  # nothing to do, and not an error — two people watching one session is the normal case.
  def handle_call({:answer, call_id, answer, actor}, _from, state) do
    case Map.fetch(state.pending, call_id) do
      {:ok, entry} ->
        parts = entry.question |> Map.get(:questions) |> asked_parts()

        case check(parts, answer) do
          {:ok, given} ->
            Process.demonitor(entry.monitor, [:flush])
            GenServer.reply(entry.from, {:ok, reply(entry.question, given)})
            state = %{state | pending: Map.delete(state.pending, call_id)}
            {:reply, :ok, record(state, call_id, entry.question.agent_path, given, actor)}

          {:error, _sentence} = error ->
            {:reply, error, state}
        end

      :error ->
        not_pending(state, call_id, answer, actor)
    end
  end

  defp not_pending(state, call_id, answer, actor) do
    with {:ok, asked} <- Map.fetch(state.asked, call_id),
         {:ok, given} <- check(asked.parts, answer) do
      {:reply, :ok, record(state, call_id, asked.agent_path, given, actor)}
    else
      :error -> {:reply, :ok, state}
      {:error, _sentence} = error -> {:reply, error, state}
    end
  end

  defp asked_parts(nil), do: nil
  defp asked_parts(parts), do: Enum.map(parts, &Map.take(&1, [:id, :required]))

  # What an answer becomes, `{text, answers}`, or why it does not fit. An error names ids
  # and never an answer, which may be anything a person typed.
  defp check(nil, text) when is_binary(text), do: {:ok, {text, nil}}

  defp check(nil, _answers), do: {:error, "this question takes one answer, not answers by id"}

  defp check(_parts, text) when is_binary(text) do
    if String.trim(text) == "",
      do: {:error, "these questions still need an answer"},
      else: {:ok, {text, nil}}
  end

  defp check(parts, %{answers: answers}) when is_map(answers) do
    ids = Enum.map(parts, & &1.id)

    cond do
      Enum.any?(Map.keys(answers), &(&1 not in ids)) ->
        {:error, "an answer names a question that was not asked"}

      Enum.any?(Map.values(answers), &(not is_binary(&1))) ->
        {:error, "every answer must be text"}

      true ->
        complete(parts, Map.reject(answers, fn {_id, text} -> String.trim(text) == "" end))
    end
  end

  defp check(_parts, _other), do: {:error, "answers must be a map from question id to text"}

  defp complete(parts, answers) do
    case for(%{id: id, required: true} <- parts, not is_map_key(answers, id), do: id) do
      [] ->
        text =
          parts
          |> Enum.filter(&is_map_key(answers, &1.id))
          |> Enum.map_join("\n", &"#{&1.id}: #{answers[&1.id]}")

        {:ok, {text, answers}}

      missing ->
        {:error, "these still need an answer: " <> Enum.join(missing, ", ")}
    end
  end

  defp reply(%{questions: _parts}, {text, answers}), do: %{answers: answers, text: text}
  defp reply(_question, {text, _answers}), do: text

  defp record(state, call_id, agent_path, {text, answers} = given, actor) do
    data = %{"call_id" => call_id, "text" => text}
    data = if answers, do: Map.put(data, "answers", answers), else: data

    Log.append(state.session_id, agent_path, :question_answered, data, actor)

    %{
      state
      | answered: Map.put(state.answered, call_id, given),
        asked: Map.delete(state.asked, call_id)
    }
  end

  @impl GenServer
  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    {gone, pending} =
      Enum.split_with(state.pending, fn {_id, entry} -> entry.monitor == monitor end)

    # The call that was asking has been closed off, so nothing is waiting for this answer
    # any more, including a call from before the tree started.
    asked = Map.drop(state.asked, Enum.map(gone, &elem(&1, 0)))

    {:noreply, %{state | pending: Map.new(pending), asked: asked}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp describe(question) do
    described = %{
      "call_id" => question.call_id,
      "agent_path" => question.agent_path,
      "question" => question.question,
      "options" => describe_options(question.options),
      "multiple" => question.multiple
    }

    described =
      case question do
        %{preview: preview} when is_binary(preview) -> Map.put(described, "preview", preview)
        _ -> described
      end

    case question do
      %{questions: parts} -> Map.put(described, "questions", Enum.map(parts, &describe_part/1))
      _ -> described
    end
  end

  defp describe_part(part) do
    %{
      "id" => part.id,
      "question" => part.question,
      "options" => describe_options(part.options),
      "multiple" => part.multiple,
      "required" => part.required
    }
  end

  defp describe_options(options),
    do: Enum.map(options, &%{"label" => &1.label, "description" => &1.description})
end
