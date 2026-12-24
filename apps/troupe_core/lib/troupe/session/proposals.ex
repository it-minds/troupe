defmodule Troupe.Session.Proposals do
  @moduledoc """
  What the harness offers a session's owner (#1208): `proposal_made`, written when the root
  comes to rest or when the person asks the agent for it, and `proposal_answered`, written
  once, at the first answer.

  A proposal is not a question. Nothing waits for it: it is in no `pending_*` and in no
  "Waiting for you", and a turn goes on while it is open. Only the session's owner answers
  it, which the gateway and the plane check: `later` and `never` here (`answer/4`), a yes on
  the plane, which does what the proposal drafted and tells the pod (`decided/3`). The first
  answer wins; a second is refused, saying so.

  A projection like `Session.Checkpoints`, after it in the tree: it subscribes, folds the
  log (`Proposals.TriggerRule` for the one kind there is), and at the root's rest, never
  during a turn, asks the host (`Troupe.Proposals`) whether to propose what the rule
  drafted, which on a pod is the plane, holding the team's switch, the owner's `never`s,
  what reruns already and whether triggers are its own or a repository's, read each time.
  Where the host installed nothing, as on a person's machine, it does not start: nothing
  there schedules.

  The rule asks about an artifact once, and again only where the first answer left it open:
  never while a proposal of its kind is open; after `later`, at the next publish of the same
  artifact; after a proposal that could make nothing (a yes that handed over a file to
  commit), only once the plane answers that a yes would now make it. A `never`, or a yes
  that turned a rerun on, closes it. Where a publish could have led to a proposal and did
  not, the session gets one line saying why (`config_note`, key `proposals`), once for each
  reason.

  The person's own request is `request/2`, the tool `propose_rerun`: the same draft and the
  same check, held to none of the rule's once, and made only where a yes would turn the
  rerun on; otherwise the agent is told why, in the plane's words, and no card is made.

  Each proposal made and each `later` or `never` is told to the host (`Troupe.Proposals.record/2`),
  which on a pod is the plane's audit trail; a yes is the plane's own to record.

  A crash here restarts nothing else, and a fold that raises makes no proposal from then on
  in this tree.
  """

  use GenServer

  alias Troupe.Events
  alias Troupe.Protocol.Event
  alias Troupe.Session.{Checkpoint, Log, Sensitive}
  alias Troupe.Session.Proposals.TriggerRule

  require Logger

  @options ~w(accepted later never)

  @gitops "this plane's triggers are kept in a repository, so nothing can be turned on from " <>
            "a session: a team admin commits a Trigger resource there"

  defstruct session_id: nil,
            rule: nil,
            last_seq: 0,
            n: 0,
            # By key: the last proposal's `mode`, `at`, and its `answer` with `answered_at`.
            asked: %{},
            # The lines already said, so each reason is said once.
            told: MapSet.new(),
            open: %{},
            # The seq each proposal's `proposal_made` was written at.
            made_at: %{},
            answered: %{},
            reruns: []

  @doc "The answers a proposal offers."
  @spec options() :: [String.t()]
  def options, do: @options

  @spec start_link(keyword()) :: GenServer.on_start() | :ignore
  def start_link(opts) do
    session_id = Keyword.fetch!(opts, :session_id)

    if Troupe.Proposals.proposes?(),
      do: GenServer.start_link(__MODULE__, opts, name: Troupe.Registry.proposals(session_id)),
      else: :ignore
  end

  @doc """
  The owner's `later` or `never` to an open proposal: `proposal_answered` with `actor`. A
  `never` is kept by the host first, so a refusal there leaves the proposal open and says
  why. A yes is not answered here: it is the plane's, which tells the pod (`decided/3`).
  """
  @spec answer(String.t(), String.t(), String.t(), map() | nil) :: :ok | {:error, String.t()}
  def answer(session_id, id, decision, actor \\ nil) do
    GenServer.call(Troupe.Registry.proposals(session_id), {:answer, id, decision, actor}, 30_000)
  catch
    :exit, _ -> {:error, "this session makes no proposals"}
  end

  @doc """
  What the plane did with the owner's yes: `proposal_answered` with `decision: accepted`,
  the fields they changed (`edited`) and what was made (`result`), once. The same yes heard
  twice writes nothing more.
  """
  @spec decided(String.t(), String.t(), map()) :: :ok | {:error, String.t()}
  def decided(session_id, id, %{} = data) do
    GenServer.call(Troupe.Registry.proposals(session_id), {:decided, id, data}, 15_000)
  catch
    :exit, _ -> {:error, "this session makes no proposals"}
  end

  @doc """
  The person's request, through the agent, for a rerun of `artifact` (one this session
  published) on `schedule`, with `instruction` where given: `{:ok, proposal_made's data}`
  once the card is in the session, or `{:error, sentence}` saying why none was made.
  """
  @spec request(String.t(), String.t(), String.t(), String.t() | nil) ::
          {:ok, map()} | {:error, String.t()}
  def request(session_id, artifact, schedule, instruction \\ nil) do
    GenServer.call(
      Troupe.Registry.proposals(session_id),
      {:request, artifact, schedule, instruction},
      30_000
    )
  catch
    :exit, _ -> {:error, "this session makes no proposals: nothing here schedules"}
  end

  @doc "The open proposals, each as `proposal_made` carries it."
  @spec open(String.t()) :: [map()]
  def open(session_id) do
    GenServer.call(Troupe.Registry.proposals(session_id), :open)
  catch
    :exit, _ -> []
  end

  @doc """
  The seq an open proposal was made at, or `:error`: what the files stored for it are at
  or after.
  """
  @spec made_at(String.t(), String.t()) :: {:ok, pos_integer()} | :error
  def made_at(session_id, id) do
    GenServer.call(Troupe.Registry.proposals(session_id), {:made_at, id})
  catch
    :exit, _ -> :error
  end

  @doc """
  The triggers a yes in this session made, each `%{"name", "schedule", "title"}`, for the
  root's next turn to be told, so it does not offer in prose what already reruns. A yes the
  plane answered with a `Trigger` file to commit instead made nothing, and its entry says
  `"on" => false` with the file's `"path"`, so the turn is told it is not on.
  """
  @spec reruns(String.t()) :: [map()]
  def reruns(session_id) do
    GenServer.call(Troupe.Registry.proposals(session_id), :reruns, 1_000)
  catch
    :exit, _ -> []
  end

  # -- server -------------------------------------------------------------------

  @impl GenServer
  def init(opts) do
    session_id = Keyword.fetch!(opts, :session_id)
    Process.set_label("troupe proposals #{session_id}")
    Events.subscribe(session_id, :internal)

    state = %__MODULE__{session_id: session_id, rule: TriggerRule.new()}

    # A rest read back from the log ended a turn this projection was there for, or not: the
    # root's first turn on a pod can begin before the tree reaches this child and end before
    # it has read the log, which then holds the rest and nothing after it. That last rest, the
    # root still resting, is owed a look as the live one would have had (`:owed`); any
    # earlier one ended a turn the root has worked past.
    {state, owed} =
      Enum.reduce(Log.replay_from(session_id, 0), {state, nil}, fn event, {state, owed} ->
        state = step(state, event)

        cond do
          is_nil(state.rule) -> {state, nil}
          Checkpoint.rest?(event) -> {%{state | rule: TriggerRule.rested(state.rule)}, state.rule}
          works?(event) -> {state, nil}
          true -> {state, owed}
        end
      end)

    {:ok, state, {:continue, {:owed, owed}}}
  end

  @impl GenServer
  def handle_continue({:owed, nil}, state), do: {:noreply, state}
  def handle_continue({:owed, rule}, state), do: {:noreply, rest(%{state | rule: rule})}

  @impl GenServer
  def handle_call(:open, _from, state), do: {:reply, Map.values(state.open), state}
  def handle_call(:reruns, _from, state), do: {:reply, state.reruns, state}

  def handle_call({:made_at, id}, _from, state) do
    case state do
      %{open: %{^id => _}, made_at: %{^id => seq}} -> {:reply, {:ok, seq}, state}
      _ -> {:reply, :error, state}
    end
  end

  def handle_call({:answer, id, decision, actor}, _from, state)
      when decision in ["later", "never"] do
    with {:ok, proposal} <- closed(state, id),
         :ok <- keep_never(state.session_id, proposal, decision) do
      state = write_answer(state, id, %{"id" => id, "decision" => decision}, actor)

      record(state.session_id, %{
        "event" => "answered",
        "id" => id,
        "kind" => proposal["kind"],
        "key" => proposal["key"],
        "decision" => decision
      })

      {:reply, :ok, state}
    else
      {:error, _reason} = refused -> {:reply, refused, state}
    end
  end

  def handle_call({:answer, _id, "accepted", _actor}, _from, state),
    do:
      {:reply, {:error, "a yes is the plane's: session.proposal.accept makes what it drafted"},
       state}

  def handle_call({:answer, _id, _decision, _actor}, _from, state),
    do: {:reply, {:error, "the answer is later or never"}, state}

  def handle_call({:decided, id, data}, _from, state) do
    case {state.open[id], state.answered[id]} do
      {nil, "accepted"} ->
        {:reply, :ok, state}

      {nil, nil} ->
        {:reply, {:error, "there is no proposal #{id} in this session"}, state}

      {nil, decision} ->
        {:reply, {:error, "the proposal #{id} was already answered: #{decision}"}, state}

      {_open, nil} ->
        answer =
          %{"id" => id, "decision" => "accepted"}
          |> put_present("edited", data["edited"])
          |> put_present("result", data["result"])
          |> put_present("by_name", data["by_name"])

        {:reply, :ok, write_answer(state, id, answer, data["actor"])}
    end
  end

  def handle_call({:request, artifact, schedule, instruction}, _from, state) do
    case requested(state, artifact, schedule, instruction) do
      {:ok, state, data} -> {:reply, {:ok, data}, state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  @impl GenServer
  def handle_info(
        {:troupe_event, _session_id, %Event{ephemeral?: false, seq: seq} = event},
        state
      )
      when is_integer(seq) do
    if seq <= state.last_seq do
      {:noreply, state}
    else
      event = normal(event)
      state = step(state, event)
      {:noreply, if(Checkpoint.rest?(event), do: rest(state), else: state)}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  # -- the fold -----------------------------------------------------------------

  defp step(%{rule: nil} = state, %Event{seq: seq}),
    do: %{state | last_seq: max(state.last_seq, seq || 0)}

  defp step(state, %Event{} = event) do
    state = %{
      state
      | rule: TriggerRule.fold(state.rule, event),
        last_seq: max(state.last_seq, event.seq || 0)
    }

    own(state, event)
  rescue
    error ->
      Logger.warning(
        "troupe: #{state.session_id} makes no proposals: #{Exception.message(error)} at seq #{event.seq}"
      )

      %{state | rule: nil, last_seq: max(state.last_seq, event.seq || 0)}
  end

  # Each is folded once, whether it is heard from the log or from the write that made it.
  defp own(state, %Event{type: "proposal_made", data: %{"id" => id}})
       when is_map_key(state.open, id) or is_map_key(state.answered, id),
       do: state

  defp own(state, %Event{type: "proposal_made", data: data} = event) do
    asked = %{"mode" => data["mode"] || "direct", "at" => day(event), "answer" => nil}

    %{
      state
      | n: state.n + 1,
        asked: Map.put(state.asked, data["key"], asked),
        open: Map.put(state.open, data["id"], data),
        made_at: Map.put(state.made_at, data["id"], event.seq)
    }
  end

  defp own(state, %Event{type: "proposal_answered", data: %{"id" => id}})
       when is_map_key(state.answered, id),
       do: state

  defp own(state, %Event{type: "proposal_answered", data: %{"id" => id} = data} = event) do
    proposal = state.open[id]

    reruns =
      case {data["decision"], proposal} do
        {"accepted", %{"kind" => "trigger", "draft" => draft}} ->
          name = get_in(data, ["result", "name"]) || draft["name"]

          rerun = %{
            "name" => name,
            "schedule" => draft["schedule"],
            "title" => get_in(draft, ["artifact", "title"])
          }

          # Handed back as a file to commit: nothing runs until it is applied.
          rerun =
            case data["result"] do
              %{"yaml" => _} = result ->
                Map.merge(rerun, %{"on" => false, "path" => result["path"]})

              _made ->
                rerun
            end

          state.reruns ++ [rerun]

        _ ->
          state.reruns
      end

    asked =
      case proposal && state.asked[proposal["key"]] do
        %{} = asked ->
          Map.put(
            state.asked,
            proposal["key"],
            Map.merge(asked, %{"answer" => data["decision"], "answered_at" => day(event)})
          )

        nil ->
          state.asked
      end

    %{
      state
      | open: Map.delete(state.open, id),
        answered: Map.put(state.answered, id, data["decision"]),
        reruns: reruns,
        asked: asked
    }
  end

  defp own(state, %Event{type: "config_note", data: %{"key" => "proposals", "message" => line}}),
    do: %{state | told: MapSet.put(state.told, line)}

  defp own(state, _event), do: state

  # The root at work again after a rest: its turn is past being proposed about.
  @works ~w(input_accepted user_input agent_woken llm_request tool_call_started compacted)
  defp works?(%Event{agent: ["root"], type: type}), do: type in @works
  defp works?(_event), do: false

  # -- at rest ------------------------------------------------------------------

  defp rest(%{rule: nil} = state), do: state

  defp rest(state) do
    draft = TriggerRule.draft(state.rule)
    state = %{state | rule: TriggerRule.rested(state.rule)}

    cond do
      is_nil(draft) ->
        state

      # A sensitive session proposes nothing: a trigger made from it would rerun what read
      # the data, and publish where it may not.
      Sensitive.mark_of(state.session_id) ->
        tell(
          state,
          draft,
          "this session is sensitive, and a rerun would read the same data and publish it again"
        )

      # One card of a kind at a time: the open one is there to answer.
      Enum.any?(state.open, fn {_id, open} -> open["kind"] == draft["kind"] end) ->
        state

      true ->
        again(state, draft, state.asked[draft["key"]])
    end
  end

  # Whether the rule asks about this artifact again, by how the last proposal was answered.
  defp again(state, draft, nil), do: by_rule(state, draft, nil)
  defp again(state, draft, %{"answer" => "later"}), do: by_rule(state, draft, nil)

  defp again(state, draft, %{"answer" => "never"} = asked),
    do: tell(state, draft, "it was answered never on #{asked["answered_at"]}")

  defp again(state, draft, %{"answer" => "accepted", "mode" => "direct"} = asked),
    do:
      tell(
        state,
        draft,
        "a trigger turned on from this session on #{asked["answered_at"]} reruns it"
      )

  # A yes that made nothing does not count: asked again once the plane would make it.
  defp again(state, draft, %{"answer" => "accepted", "mode" => mode} = asked),
    do: by_rule(state, draft, {mode, asked["answered_at"]})

  defp again(state, draft, _asked), do: by_rule(state, draft, nil)

  defp by_rule(state, draft, unless) do
    case check(state, draft) do
      {:ok, %{"propose" => true, "mode" => mode}}
      when is_tuple(unless) and elem(unless, 0) == mode ->
        tell(
          state,
          draft,
          "the Trigger file to commit was handed over on #{elem(unless, 1)}, and this plane " <>
            "still keeps its triggers in a repository"
        )

      {:ok, %{"propose" => true} = answer} ->
        {state, _data} = make(state, draft, answer, "rule")
        state

      {:ok, %{"reason" => reason}} when is_binary(reason) ->
        tell(state, draft, reason)

      {:ok, _not_now} ->
        state

      {:error, reason} ->
        Logger.info("troupe: #{state.session_id} proposes nothing: #{inspect(reason)}")
        state
    end
  end

  # The person's request: the same draft and check, held to none of the rule's once.
  defp requested(%{rule: nil}, _artifact, _schedule, _instruction),
    do: {:error, "this session makes no proposals now"}

  defp requested(state, artifact, schedule, instruction) do
    with :ok <- not_sensitive(state),
         :ok <- asked_in_turn(state),
         {:ok, draft} <- TriggerRule.requested(state.rule, artifact, schedule, instruction),
         :ok <- not_open(state, draft) do
      case check(state, draft) do
        {:ok, %{"propose" => true, "mode" => "gitops"}} ->
          {:error, "nothing proposed: " <> @gitops}

        {:ok, %{"propose" => true, "mode" => "unavailable"} = answer} ->
          {:error, "nothing proposed: " <> (answer["reason"] || "the profile would stop a run")}

        {:ok, %{"propose" => true} = answer} ->
          {state, data} = make(state, draft, answer, "request")
          {:ok, state, data}

        {:ok, answer} ->
          {:error, "nothing proposed: " <> (answer["reason"] || "the plane said not to")}

        {:error, reason} ->
          Logger.info("troupe: #{state.session_id} could not check a request: #{inspect(reason)}")
          {:error, "nothing proposed: the plane could not be asked from here; try again later"}
      end
    end
  end

  defp not_sensitive(state) do
    if Sensitive.mark_of(state.session_id),
      do:
        {:error,
         "nothing proposed: this session is sensitive, and a rerun would read the same data and publish it again"},
      else: :ok
  end

  # Only a turn a person's words began: the agent does not put a schedule to them unasked.
  defp asked_in_turn(%{rule: %TriggerRule{words: [_ | _]}}), do: :ok

  defp asked_in_turn(_state),
    do:
      {:error,
       "nothing proposed: a rerun is proposed only when the person asks for one in this turn"}

  defp not_open(state, %{"key" => key}) do
    if Enum.any?(state.open, fn {_id, open} -> open["key"] == key end),
      do:
        {:error,
         "a proposal to rerun it is already open in this session: the person answers its card"},
      else: :ok
  end

  defp check(state, draft) do
    Troupe.Proposals.check(state.session_id, draft)
  catch
    :exit, reason ->
      Logger.warning("troupe: #{state.session_id} could not make a proposal: #{inspect(reason)}")
      {:error, reason}
  end

  defp make(state, draft, answer, by) do
    data =
      draft
      |> Map.put("id", "proposal-#{state.n + 1}")
      |> Map.put("options", options_for(answer["mode"]))
      |> Map.put("mode", answer["mode"] || "direct")
      |> Map.update!("draft", &Map.merge(&1, answer["draft"] || %{}))
      |> put_present("reason", answer["reason"])

    {:ok, seq} = Log.append(state.session_id, ["root"], :proposal_made, data)
    data = normal_data(data)

    record(state.session_id, %{
      "event" => "made",
      "id" => data["id"],
      "kind" => data["kind"],
      "key" => data["key"],
      "mode" => data["mode"],
      "by" => by
    })

    {own(state, %Event{type: "proposal_made", data: data, seq: seq, ts: now()}), data}
  end

  # One line in the session saying why a publish led to no proposal, once for each reason.
  defp tell(state, draft, reason) do
    title = get_in(draft, ["draft", "artifact", "title"])
    line = "No rerun of #{quoted(title)} is offered: #{reason}."

    if MapSet.member?(state.told, line) do
      state
    else
      {:ok, _seq} =
        Log.append(state.session_id, ["root"], :config_note, %{
          "key" => "proposals",
          "message" => line
        })

      %{state | told: MapSet.put(state.told, line)}
    end
  end

  # Told to the host as it happens, never waited for: an audit row is not the session's.
  defp record(session_id, data) do
    {:ok, _pid} =
      Task.start(fn ->
        case Troupe.Proposals.record(session_id, data) do
          :ok -> :ok
          other -> Logger.info("troupe: #{session_id} proposal not recorded: #{inspect(other)}")
        end
      end)

    :ok
  end

  # A proposal that cannot be carried out here is still said, with why, and only waved off.
  defp options_for("unavailable"), do: ["later", "never"]
  defp options_for(_mode), do: @options

  defp closed(state, id) do
    case {state.open[id], state.answered[id]} do
      {%{} = proposal, _} -> {:ok, proposal}
      {nil, nil} -> {:error, "there is no proposal #{id} in this session"}
      {nil, decision} -> {:error, "the proposal #{id} was already answered: #{decision}"}
    end
  end

  defp keep_never(session_id, proposal, "never") do
    case Troupe.Proposals.never(session_id, proposal["kind"], proposal["key"]) do
      :ok -> :ok
      {:error, reason} when is_binary(reason) -> {:error, "not kept: " <> reason}
      {:error, reason} -> {:error, "not kept: #{inspect(reason)}"}
    end
  end

  defp keep_never(_session_id, _proposal, _later), do: :ok

  defp write_answer(state, id, data, actor) do
    {:ok, _seq} = Log.append(state.session_id, ["root"], :proposal_answered, data, actor)

    own(state, %Event{
      type: "proposal_answered",
      data: normal_data(Map.put(data, "id", id)),
      ts: now()
    })
  end

  defp day(%Event{ts: ts}) when is_binary(ts) and byte_size(ts) >= 10, do: binary_part(ts, 0, 10)
  defp day(_event), do: binary_part(now(), 0, 10)

  defp now, do: DateTime.utc_now() |> DateTime.to_iso8601()

  defp quoted(title) when is_binary(title) and title != "", do: "\"#{title}\""
  defp quoted(_none), do: "this report"

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp normal(%Event{data: data} = event), do: %{event | data: normal_data(data)}
  defp normal_data(data), do: data |> Jason.encode!() |> Jason.decode!()
end
