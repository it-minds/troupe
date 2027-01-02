defmodule Troupe.Agent.Server do
  @moduledoc """
  The agent: a `:gen_statem` over `:idle`, `:thinking`, `:acting`, `:compacting`,
  `:done`.

  Three properties are load-bearing and every change here has to preserve them.

  **The mailbox never blocks.** The LLM request runs in its own task and streams back
  as messages. Tool calls run in their own tasks, concurrently, and their results are
  reassembled in `tool_call` order before the next turn. The only synchronous calls
  out of this process are to `Session.Log`, which never calls back.

  **Input arriving while busy is postponed**, using `gen_statem`'s `:postpone`, not a
  hand-rolled queue. `gen_statem` re-queues postponed events on the next state change,
  so a message that arrives mid-turn is delivered at the turn boundary. `:done` is the
  one busy-ish state that must *not* postpone: nothing but a person changes it, so a
  postponed event would sit in the mailbox forever. A root agent that *finished* is
  woken by the next input and takes it as a new turn on the same conversation; one
  whose budget ran out stays done, because the reason it stopped has not changed
  (Decision 635).

  **Failure is supervision, not `try/rescue`.** The single deliberate exception is a
  tool that raises, times out or exits: that becomes an error `tool_result` and the
  loop continues, because the model needs the feedback to correct itself. Everything
  else crashes, and `Agent.Node`'s `one_for_all` rebuilds the agent from its own event
  log while killing its tasks, its OS processes and its subagent subtree. A root crashing
  on the last start its Node allows writes why before it goes (`turn_ended` with
  `agent_failed`, Decision 727), and crashes all the same.

  See `docs/developer/architecture.md` for the transition table and the failure matrix.
  """

  @behaviour :gen_statem

  alias Troupe.Agent.{
    Background,
    BudgetQuestion,
    Call,
    Definition,
    Definitions,
    Headroom,
    Hold,
    Local,
    Spend,
    State,
    Writes
  }
  alias Troupe.{
    Budget,
    Config,
    Events,
    Instructions,
    Registry,
    Scratch,
    Skills,
    Todo,
    Tool,
    Tools
  }

  alias Troupe.LLM.{
    Catalog,
    Delta,
    Gateway,
    Message,
    Progress,
    Provider,
    ProviderType,
    Reasoning,
    Request,
    Response,
    Text,
    ToolResult,
    ToolUse,
    Usage
  }

  alias Troupe.Protocol.Digest
  alias Troupe.Protocol.Effort
  alias Troupe.Protocol.Event
  alias Troupe.Protocol.Principal
  alias Troupe.Protocol.Words
  alias Troupe.Session.{Approvals, Blobs, Log, MCPCalls, Memory, Organisation, Proposals, Questions, Sensitive, Shell}
  alias Troupe.Session.MCP, as: SessionMCP
  alias Troupe.Session.Summary
  alias Troupe.Sessions.Index
  alias Troupe.Tool.{Ctx, Result}
  alias Troupe.Tools.{Delegate, Finish, Output, OutsideText, Patch, ReadFile, ReadOutput, Show}
  alias Troupe.Watch.Trigger

  require Logger

  @default_tool_timeout 180_000
  # How long a view's tool call is waited on: a tool's own longest.
  @view_call_ms @default_tool_timeout

  # -- client -----------------------------------------------------------------

  @spec start_link(keyword()) :: :gen_statem.start_ret()
  def start_link(opts) do
    session_id = Keyword.fetch!(opts, :session_id)
    agent_path = Keyword.fetch!(opts, :agent_path)
    :gen_statem.start_link(Registry.agent(session_id, agent_path), __MODULE__, opts, [])
  end

  @doc false
  def child_spec(opts) do
    %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, type: :worker, shutdown: 10_000}
  end

  @doc """
  Send input. Always async: this is how the client API, clients and the watcher talk.

  `actor` records who asked, so a session shared between several clients shows who
  did what. `command_id` is the client's own identifier for the send, echoed back in
  `input_queued` and `input_accepted` so an optimistic render can reconcile against what
  actually happened rather than against what it hoped. One is generated for callers that
  have none — the watcher, a seeded task — so every input in the log has the same shape.

  A `:loop` input is `%{loop: loop_id, text: text}`, an iteration of `/loop`, and is taken
  only while that loop is the one `loop/2` last named: one that was still queued when its
  loop stopped is dropped rather than run.
  """
  @spec input(pid(), :user | :watch | :tui_todo_edit | :loop, term(), Event.Actor.t() | nil, keyword()) ::
          :ok
  def input(pid, source, content, actor \\ nil, opts \\ []) when is_pid(pid) do
    command_id = Keyword.get_lazy(opts, :command_id, &command_id/0)
    send(pid, {:input, source, content, actor, %{command_id: command_id}})
    :ok
  end

  @doc "An identifier for an input that arrived without one of its own."
  @spec command_id() :: String.t()
  def command_id,
    do: "in-" <> (8 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false))

  @doc """
  Cancel whatever is in flight and return to `:idle`. Valid from every state. `actor` is
  who asked, written on the `cancelled` event; nil is the system.
  """
  @spec cancel(pid(), Troupe.Protocol.Event.Actor.t() | nil) :: :ok
  def cancel(pid, actor \\ nil) do
    send(pid, {:cancel, actor})
    :ok
  end

  @doc """
  Switch the agent to another primary definition, applied at the next turn boundary, or at
  once to an agent that is done (#503, Decision 841). The definitions are read again from
  their files first, so an agent written or edited since the session started is the one
  switched to; a name nothing defines, or a subagent's, is refused here and nothing is
  sent. `opts`: `:actor`, who switched it, and `:command_id`, both written on
  `profile_switched`.
  """
  @spec switch_profile(pid(), String.t(), keyword()) ::
          {:ok, Definition.t()}
          | {:error,
             {:unknown_agent, String.t()}
             | {:not_primary, String.t()}
             | {:function_agent, String.t()}}
  def switch_profile(pid, name, opts \\ []) do
    definitions = pid |> definitions() |> Definitions.reload()

    with {:ok, definition} <- Definitions.fetch(definitions, name),
         :ok <- primary(definition) do
      meta = %{actor: Keyword.get(opts, :actor), command_id: Keyword.get(opts, :command_id)}
      send(pid, {:switch_profile, name, definitions, meta})
      {:ok, definition}
    end
  end

  # A person runs a primary agent, in a session or a branch; a subagent is an agent's to
  # delegate to (`Definitions.primaries/1`), and a function agent the harness's to start
  # for its one job, which a session switched to it would not be doing.
  defp primary(%Definition{mode: :primary}), do: :ok

  defp primary(%Definition{mode: :function} = definition),
    do: {:error, {:function_agent, Definition.function_refusal(definition)}}

  defp primary(%Definition{name: name}), do: {:error, {:not_primary, name}}

  @doc """
  Set the session's goal, or clear it with `nil`. Taken in any state rather than at the
  next turn boundary: it changes what the next request's prompt says and never the one
  already in flight. `:command_id` in `opts` is echoed in the event.
  """
  @spec set_goal(pid(), String.t() | nil, Event.Actor.t() | nil, keyword()) :: :ok
  def set_goal(pid, text, actor \\ nil, opts \\ []) do
    send(pid, {:goal, text, actor, Keyword.get(opts, :command_id)})
    :ok
  end

  @doc """
  Set the session's reasoning effort or temperature: `change` holds `:effort`,
  `:temperature` or both, `nil` to drop one. Applied at the next turn boundary, since a
  provider refuses thinking switched on inside a tool loop; `check_effort/2` says whether
  it may be. `:command_id` in `opts` is echoed in `session_effort_changed`.
  """
  @spec set_effort(pid(), map(), Event.Actor.t() | nil, keyword()) :: :ok
  def set_effort(pid, change, actor \\ nil, opts \\ []) do
    send(pid, {:effort, change, %{actor: actor, command_id: Keyword.get(opts, :command_id)}})
    :ok
  end

  @doc "Whether the session may take `change`, or the sentence it is refused with."
  @spec check_effort(pid(), map()) :: :ok | {:error, {:refused, String.t()}}
  def check_effort(pid, change), do: :gen_statem.call(pid, {:check_effort, change}, 5_000)

  @doc "What the next call sends for effort and temperature, as `session.effort.get` answers it."
  @spec effort(pid()) :: map()
  def effort(pid), do: :gen_statem.call(pid, :effort, 5_000)

  @doc """
  Say that the GitHub repositories the session holds moved, as its pod cloned or took one
  away: `change` is `session_repository_changed`'s data (`action`, `repository`, `path`,
  `repositories`, the whole list as it now is, and `by_name` or `reason`), which this
  agent writes under `actor` and its turn context says from its next call.
  """
  @spec set_repositories(pid(), map(), Event.Actor.t() | nil) :: :ok
  def set_repositories(pid, change, actor \\ nil) do
    send(pid, {:repositories, change, actor})
    :ok
  end

  @doc """
  The GitHub repositories this agent was last told the session holds (each `repository`,
  `path`, `ref`), or `nil` where it never was.
  """
  @spec repositories(pid()) :: [map()] | nil
  def repositories(pid), do: :gen_statem.call(pid, :repositories, 5_000)

  @doc """
  The goal this agent carries. Asked of the agent rather than read from the log, so a
  `session.goal.set` the agent has not written yet is still in its mailbox ahead of this
  call and is answered.
  """
  @spec goal(pid()) :: String.t() | nil
  def goal(pid), do: :gen_statem.call(pid, :goal, 5_000)

  @doc """
  Call one tool of the session's MCP server for a view (#1350), once the person approved it
  in the client that shows the view: `call` names the `view`, the `server`, the `tool` as
  that server names it, its `arguments` and the `command_id`. Through this agent's own gate,
  so a tool the session's rules deny is refused, and with this agent's context, so the call
  goes out as the session's calls do; never into the model's history. Written as
  `view_tool_called` under `actor`. The tool's `Result`, or `{:refused, sentence}` for a
  tool the server does not offer here or the rules deny.
  """
  @spec view_call(pid(), map(), Troupe.Protocol.Event.Actor.t() | nil) ::
          {:ok, Troupe.Tool.Result.t()} | {:error, {:refused, String.t()}}
  def view_call(pid, call, actor), do: :gen_statem.call(pid, {:view_call, call, actor}, @view_call_ms)

  @doc """
  Compact the conversation now, between turns: `:ok` once the summariser is asked, written
  as `compacted` with `reason: "manual"` when it answers. Refused with `:busy` while the
  agent is anywhere but resting, and with `:too_little` while the conversation is no longer
  than what a compaction keeps. `opts`: `:actor` and `:command_id`, written on `compacted`.
  """
  @spec compact(pid(), keyword()) :: :ok | {:error, :busy | :too_little}
  def compact(pid, opts \\ []) do
    :gen_statem.call(pid, {:compact, Keyword.get(opts, :actor), Keyword.get(opts, :command_id)}, 5_000)
  end

  @doc """
  Every agent definition this agent's session was started with: on a pod its bundle's,
  narrowed by the team's grant, which nothing outside the session can work out again.
  """
  @spec definitions(pid()) :: Definitions.t()
  def definitions(pid), do: :gen_statem.call(pid, :definitions, 5_000)

  @doc "Which layer each skill this session holds came from, by name (`Troupe.Skills.sources/1`)."
  @spec skill_sources(pid()) :: [%{String.t() => String.t()}]
  def skill_sources(pid), do: :gen_statem.call(pid, :skill_sources, 5_000)

  @doc """
  Which loop's iterations this agent takes (Decision 679): `Troupe.Session.Loop` names
  its loop when it starts or resumes one, and says when it ends. Process-local rather
  than folded, because the loop process says it again whenever either of them restarts.
  """
  @spec loop(pid(), String.t()) :: :ok
  def loop(pid, loop_id) when is_binary(loop_id) do
    send(pid, {:loop, loop_id})
    :ok
  end

  @doc """
  The loop has ended: take no more of its iterations. With `cancel: true` a turn that is
  one of its iterations is cancelled too, which is what `/loop stop` means mid-iteration;
  asked of the agent because only the agent knows, without a race, whether the turn it is
  on is the loop's.
  """
  @spec end_loop(pid(), keyword()) :: :ok
  def end_loop(pid, opts \\ []) do
    send(pid, {:loop_ended, Keyword.get(opts, :cancel, false)})
    :ok
  end

  @doc "A snapshot for the UI and for tests. Read-only; never used inside the loop."
  @spec snapshot(pid()) :: map()
  def snapshot(pid), do: :gen_statem.call(pid, :snapshot, 5_000)

  @doc """
  What a person's own command in this session runs with (Decision 813): the workspace and
  its mount table, the config, and the definitions its policy is read from. Answered in
  every state.
  """
  @spec shell_setup(pid()) :: %{
          workspace: Troupe.Workspace.t(),
          config: Config.t(),
          definitions: Definitions.t()
        }
  def shell_setup(pid), do: :gen_statem.call(pid, :shell_setup, 5_000)

  @doc """
  A person's own command has ended. The root writes it as `user_shell` under `actor`, in
  any state, and unless it was kept from the agent holds its note for the next model call
  (Decision 813): it starts no turn.
  """
  @spec shell_ran(pid(), map(), Event.Actor.t() | nil) :: :ok
  def shell_ran(pid, data, actor), do: :gen_statem.call(pid, {:shell_ran, data, actor}, 5_000)

  @doc """
  Run `fun`, which waits on a person (an approval, a question), with the agent at `agent`
  told so before and after: its wall clock counts working time, and stands still for as
  long as `fun` waits. `id` is the call's. Anything but a pid for `agent` runs `fun` alone.
  """
  @spec waiting_on_person(pid() | nil, String.t(), (-> result)) :: result when result: term()
  def waiting_on_person(agent, id, fun) when is_pid(agent) do
    send(agent, {:person_wait, id, true})

    try do
      fun.()
    after
      send(agent, {:person_wait, id, false})
    end
  end

  def waiting_on_person(_agent, _id, fun), do: fun.()

  # -- init and replay --------------------------------------------------------

  @impl :gen_statem
  def callback_mode, do: :state_functions

  @impl :gen_statem
  def init(opts) do
    session_id = Keyword.fetch!(opts, :session_id)
    agent_path = Keyword.fetch!(opts, :agent_path)

    Process.set_label("troupe agent #{Enum.join(agent_path, "/")}")

    # Asked before anything that can fail, so a start that fails is counted too.
    {_max_restarts, window} = limit = restart_limit(opts)
    start = Log.started(session_id, agent_path, window)

    try do
      start_agent(opts, start, limit)
    catch
      kind, reason ->
        # The last start the Node allows, and it failed: a root says why before its
        # session goes down. Supervision still does the rest.
        if last_start?(start, limit, opts) and not is_pid(Keyword.get(opts, :parent)),
          do: crash_ended(session_id, agent_path, crash_detail(kind, reason, __STACKTRACE__))

        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  defp start_agent(opts, start, limit) do
    session_id = Keyword.fetch!(opts, :session_id)
    agent_path = Keyword.fetch!(opts, :agent_path)
    definitions = Keyword.fetch!(opts, :definitions)
    profile = Keyword.fetch!(opts, :profile)
    config = Keyword.fetch!(opts, :config)

    definition = Definitions.fetch!(definitions, profile)
    {:ok, provider} = Provider.adapter(config.provider)

    state = %State{
      session_id: session_id,
      agent_path: agent_path,
      workspace: Keyword.fetch!(opts, :workspace),
      config: config,
      definitions: definitions,
      definition: definition,
      provider: provider,
      parent: Keyword.get(opts, :parent),
      parent_ref: Keyword.get(opts, :parent_ref),
      watcher: Keyword.get(opts, :watcher),
      bundle: Keyword.get(opts, :bundle),
      # The wall clock is not running: it counts working time, from a turn's start. A
      # restarted agent's starts again from nothing; the time worked before is forgiven.
      budget: Keyword.get(opts, :budget, Config.budget(config)),
      turn: %Spend{},
      fake: Keyword.get(opts, :fake),
      restart_limit: limit,
      turn_actor: Keyword.get(opts, :turn_actor),
      # A subagent on its parent's model is given the session's choice; a root's is in its log.
      effort: Keyword.get(opts, :effort),
      temperature: Keyword.get(opts, :temperature)
    }

    state = apply_definition_budget(state)

    # State is a fold over this agent's own events. A fresh agent replays nothing; a
    # restarted one rebuilds its conversation, todos and profile before doing any work.
    {state, resume} =
      replay(state, Keyword.get(opts, :task), start == :cold, Keyword.get(opts, :repair))

    initial = if state.done_reason, do: :done, else: :idle
    publish_state(state, initial)

    case resume do
      :none -> {:ok, initial, state}
      action -> {:ok, initial, state, [{:next_event, :internal, action}]}
    end
  end

  # A definition may cap turns below whatever budget it was handed.
  defp apply_definition_budget(%State{definition: %Definition{max_turns: nil}} = state), do: state

  defp apply_definition_budget(%State{definition: %Definition{max_turns: max}} = state) do
    %{state | budget: %{state.budget | max_turns: min(state.budget.max_turns, max)}}
  end

  # `cold_start?` is asked first and unconditionally, in `init/1`: it is "have I started
  # before under this tree", and an agent whose log is empty on its first start has still
  # started.
  defp replay(state, task, cold_start?, repair) do
    logged = Log.replay(state.session_id, state.agent_path)
    events = readable(logged, state, repair)

    case started?(logged) do
      # Never started under this path before. This is the only branch that seeds a
      # task: a session activated again with the same prompt finds its start here and
      # replays the input it already took rather than taking it twice. An empty log
      # is not the test: others write under an agent's path before the agent starts, as
      # the mark of a session that is sensitive from its first activation is.
      false ->
        log(state, :agent_started, started_data(state))

        case task do
          nil -> {state, :none}
          text -> {state, {:seed, text}}
        end

      true ->
        state =
          events
          |> Enum.reduce(state, &fold_event(&1, folded_actor(&1, &2)))
          |> hold_background(events)
          |> told(events)

        incomplete = incomplete_calls(events)
        awaiting = awaiting_person(events)
        action = resume_action(state, incomplete, awaiting, cold_start?, cancelled?(events))

        log(state, :agent_restarted, %{
          "replayed_events" => length(events),
          "interrupted" => match?({:interrupted, _}, action) or action == :interrupted,
          "incomplete_calls" => Enum.map(incomplete, fn {id, _name, _args} -> id end)
        })

        {if(takes_up_turn?(action), do: open_batch(state, events), else: state), action}
    end
  end

  # Whether this agent has been up under its path, by what only the agent itself writes.
  defp started?(events),
    do: Enum.any?(events, &(&1.type in ["agent_started", "agent_restarted"]))

  # What the agent folds: its events but those a `log_repaired` skipped. On a wake past what
  # it cannot read (`Troupe.repair/2`), each event up to `through` that its fold raises on
  # is skipped too, and a `log_repaired` appended for it, never a rewrite, so the chain
  # stays whole; a later one is folded as it is, so a restart does not skip what nobody
  # was asked about.
  defp readable(events, state, repair) do
    skipped = for %Event{type: "log_repaired", data: %{"event" => seq}} <- events, into: MapSet.new(), do: seq
    events = Enum.reject(events, &MapSet.member?(skipped, &1.seq))

    case repair do
      %{through: through} = repair -> past_unreadable(events, state, repair, through)
      nil -> events
    end
  end

  defp past_unreadable(events, state, repair, through) do
    {_folded, kept} =
      Enum.reduce(events, {state, []}, fn event, {folded, kept} ->
        case fold_past(event, folded, through) do
          {:ok, folded} ->
            {folded, [event | kept]}

          :unreadable ->
            data = %{"event" => event.seq, "at" => event.ts, "by" => by(repair.by)}
            log(state, :log_repaired, data, repair.by)
            {folded, kept}
        end
      end)

    Enum.reverse(kept)
  end

  defp fold_past(%Event{seq: seq} = event, state, through) when seq <= through do
    {:ok, fold_event(event, folded_actor(event, state))}
  rescue
    _raised -> :unreadable
  end

  defp fold_past(event, state, _through),
    do: {:ok, fold_event(event, folded_actor(event, state))}

  defp by(%Event.Actor{display_name: name}) when is_binary(name), do: name
  defp by(%Event.Actor{subject: subject}) when is_binary(subject), do: subject
  defp by(_actor), do: "system"

  # The ends of the children it started in the background that it was never handed, held
  # again, after closing those its restart took down (Decision 853). Read off the whole log
  # only when it has started one.
  defp hold_background(state, events) do
    if Background.any?(events),
      do: %{state | child_reports: Background.held(state.session_id, state.agent_path)},
      else: state
  end

  # The session was told a call is held to a ceiling, on its thinking or on its effort,
  # under the root: a restart claims that for the session again, so it is not told twice.
  # The session's, not a part of the agent's state.
  defp told(state, events) do
    for %Event{type: "config_note", data: %{"key" => key}} <- events do
      case key do
        "max_tokens" -> Log.first?(state.session_id, held_key(state))
        "max_effort" -> Log.first?(state.session_id, effort_held_key(state))
        _other -> nil
      end
    end

    state
  end

  # The bundle version rides along when there is one, so a transcript says which
  # definition the agent ran under and not only its name.
  defp started_data(state) do
    data = %{
      "profile" => state.definition.name,
      "mode" => Atom.to_string(state.definition.mode)
    }

    case state.bundle do
      %{version: version} when not is_nil(version) ->
        Map.put(data, "bundle_version", to_string(version))

      _ ->
        data
    end
  end

  # The goal replaces itself whole and belongs to the root alone. Heads of their own rather
  # than two more arms of the case below, which is as long as one function should be;
  # `FoldTest` reads both forms.
  defp fold_event(%Event{type: "goal_set", data: data}, state), do: %{state | goal: data["text"]}
  defp fold_event(%Event{type: "goal_cleared"}, state), do: %{state | goal: nil}

  # The session's own effort and temperature, the whole choice each time: a key left out is
  # no choice.
  defp fold_event(%Event{type: "session_effort_changed", data: data}, state),
    do: %{state | effort: data["effort"], temperature: data["temperature"]}

  # The session's configuration moved to another bundle version: kept, so the turn context
  # that says so is the same after a restart and is not sent twice.
  defp fold_event(%Event{type: "config_upgraded", data: data}, state),
    do: %{state | configuration: Map.take(data, ["from", "to", "reason", "by_name"])}

  # The repositories the session holds moved: the whole list as it now is, and the change,
  # kept so the turn context that says so is the same after a restart.
  defp fold_event(%Event{type: "session_repository_changed", data: data}, state),
    do: %{state | repositories: repositories_said(data)}

  # The number the next child takes (Decision 688), a head of its own for the same reason.
  defp fold_event(%Event{type: "delegation_started", data: data}, state),
    do: %{state | child_seq: child_seq(state, data["child_path"])}

  # The turn context a call put into the conversation, put back where it was, so the call
  # after a restart sends the prefix the one before it sent (Decision 863). And what a turn's
  # first call held, so a restart in the middle of the turn offers what it began with
  # (Decision 876). A call that put or took neither, and a log written before them, fold as
  # they did.
  defp fold_event(%Event{type: "llm_request", data: data}, state),
    do: state |> fold_context(data) |> fold_hold(data) |> fold_behind(data)

  # The note a root's failed request left in its conversation (Decision 693). A log written
  # before the note was, has none, and replays as it always did. A call the agent gave up
  # on is counted as it was live (Decision 788).
  defp fold_event(%Event{type: "llm_error", data: %{"note" => note} = data}, state)
       when is_binary(note),
       do: %{fold_stopped(state, data) | conversation: state.conversation ++ [Message.user(note)]}

  defp fold_event(%Event{type: "llm_error", data: data}, state), do: fold_stopped(state, data)

  # A summary that failed leaves the conversation as it was, and its call counted as it was
  # live.
  defp fold_event(%Event{type: "compaction_failed", data: data}, state), do: fold_stopped(state, data)

  # Compacting held because it no longer brought the prompt under the threshold, until a
  # prompt is under it again.
  defp fold_event(%Event{type: "config_note", data: %{"key" => "compaction"}}, state),
    do: %{state | compaction_held: true}

  # A person's own command, which the next model call is given unless it was kept from the
  # agent (Decision 813); the `user_input` from `shell` that gave it clears it below.
  defp fold_event(%Event{type: "user_shell", data: data}, state), do: hold_shell(state, data)

  # A turn ends cancelled as well as at rest, and the next one counts what it costs from
  # nothing (Decision 769) and takes its tools afresh (Decision 876).
  defp fold_event(%Event{type: "cancelled", data: data}, state),
    do: let_go(%{fold_stopped(state, data) | turn: %Spend{}})

  # A delegation that came back, with what its subagent spent: the turn's and the budget's,
  # as it was live. One written before it was carried, and any other call, adds nothing.
  defp fold_event(%Event{type: "tool_call_completed", data: %{"spent" => %{} = spent}}, state),
    do: charge_child(state, Spend.from_json(spent))

  defp fold_event(%Event{type: type, data: data}, state) do
    case type do
      "user_input" ->
        fold_input(
          %{state | conversation: state.conversation ++ [Message.user(data["text"])]},
          data
        )

      "llm_response" ->
        message = Message.from_json(data["message"])
        usage = Usage.from_json(data["usage"])

        %{
          state
          | conversation: let_thinking_go(state.conversation, data) ++ [message],
            budget: state.budget |> Budget.charge_turn() |> Budget.charge_usage(usage),
            last_input_tokens: Usage.total_input(usage),
            turn: Spend.call(state.turn, usage, get_in(data, ["gateway", "cost_micros"]))
        }
        |> replayed_relief(usage)

      "tool_results" ->
        results = Enum.map(data["results"], &resolve_results(state, &1))
        %{state | conversation: state.conversation ++ results}

      "todo_updated" ->
        %{state | todos: Enum.map(data["items"], &Todo.from_json/1)}

      "profile_switched" ->
        switch_definition(state, data["to"])

      type
      when type in [
             "compacted",
             "budget_ask_started",
             "budget_ask_answered",
             "turn_ended",
             "tool_failures_ask_started",
             "tool_failures_ask_answered"
           ] ->
        fold_limits(state, type, data)

      type when type in ["agent_done", "agent_woken"] ->
        fold_done(state, type, data)

      _ ->
        state
    end
  end

  # An input starts a turn, whose prompt shows the task list as it was then (Decision 792).
  # A note from the harness is a `user_input` too, but one written in the middle of a turn,
  # which left the list the prompt shows alone when it was written, and does so here.
  defp fold_input(state, %{"source" => "harness"}), do: state

  # A background child's end (Decision 853) is given before a model call wherever it falls,
  # as a harness note is, and leaves the list alone the same way.
  defp fold_input(state, %{"source" => "subagent"}), do: state

  # The person's commands, given to the model before a call (Decision 813): written before
  # the input that starts a turn, or between a tool exchange and the call after it, and the
  # list the prompt shows is the turn's either way.
  defp fold_input(state, %{"source" => "shell"}), do: %{state | shell_notes: []}
  defp fold_input(state, _data), do: state |> show_todos() |> let_go()

  # A request sent again after the provider refused it as too long, with every large tool
  # result left out, says where that left the boundary.
  defp fold_behind(state, %{"behind" => behind}) when is_integer(behind),
    do: %{state | compacted_through: behind}

  defp fold_behind(state, _data), do: state

  defp fold_context(state, %{"turn_context_block" => %{} = put}), do: put_context(state, put)
  defp fold_context(state, _data), do: state

  # What the turn's first call held, or the hold written before that it names by its
  # digest (Decision 876). One naming none leaves the next call to take them afresh.
  defp fold_hold(state, %{"turn_hold" => %{} = hold}) do
    case Hold.fold(hold, state.hold_written) do
      {:ok, tools, skills, written} ->
        %{state | turn_tools: tools, turn_skills: skills, hold_written: written}

      :error ->
        state
    end
  end

  defp fold_hold(state, _data), do: state

  # Being finished is not visible in the conversation — a subagent's last message is
  # the tool_results of its own `finish` call, which looks exactly like owing the model
  # a turn. Without folding `agent_done`, a restarted `:done` agent would resume, spend
  # budget it has none of, and report to its parent a second time. Being woken again is
  # not visible either: the turn that followed looks like any other, and without
  # folding `agent_woken` a restarted agent would come back `:done` with a
  # conversation that has moved on.
  # What the conversation was compacted to, and the budget's own history (Decision 660):
  # a grant survives a restart, and a question without its answer is still owed.
  # The turn context the conversation carried goes with it (Decision 863), as it does live.
  defp fold_limits(state, "compacted", data) do
    conversation = Enum.map(data["conversation"], &resolve_results(state, &1))

    %{
      state
      | conversation: conversation,
        compacted_through: compacted_through(conversation),
        turn_context: %{},
        context_sent: %{},
        compaction_check: true
    }
    |> show_todos()
    |> fold_summary_call(data)
  end

  defp fold_limits(state, "budget_ask_started", data) do
    %{
      state
      | budget_ask_pending: data["call_id"],
        budget_asks: state.budget_asks + 1,
        budget_ask_limit: limit_of(data["dimension"]),
        budget: worked_at_least(state.budget, data)
    }
  end

  # An `always` written before Decision 687 does not say what it lifted. It lifts the limit
  # its question named, which is all that question was about; a limit it used to lift as
  # well asks again when it is reached, which costs a question and never any work. A
  # `raise` names its limit, scope and amount (Decision 699); an `unclear` applied nothing.
  defp fold_limits(state, "budget_ask_answered", data) do
    %{state | budget_ask_limit: limit_named(data["limit"] || data["lifted"]) || state.budget_ask_limit}
    |> apply_budget_decision(folded_decision(data))
    |> Map.merge(%{budget_ask_pending: nil, budget_ask_limit: nil})
  end

  # A raise for one run is given back where the run ended (Decision 699), and the next run
  # counts what it costs from nothing (Decision 769) and takes its tools afresh (876).
  #
  # A subagent's wait for a child of its own (Decision 853) ends no run: its sum goes on.
  defp fold_limits(state, "turn_ended", %{"reason" => "waiting"}), do: state

  defp fold_limits(state, "turn_ended", _data),
    do: let_go(%{reclaim_run_grant(state) | turn: %Spend{}})

  defp fold_limits(state, "tool_failures_ask_started", data) do
    %{
      state
      | budget_ask_pending: data["call_id"],
        failure_asks: state.failure_asks + 1,
        failure_ask: {data["tool"], data["failures"]}
    }
  end

  defp fold_limits(state, "tool_failures_ask_answered", _data) do
    %{state | budget_ask_pending: nil, failure_ask: nil}
  end

  # A restarted agent's wall clock starts from nothing, the time worked before forgiven,
  # except what a question about it wrote down: that much was worked, so a question owed
  # when the session slept is still owed when it wakes.
  defp worked_at_least(budget, %{"dimension" => "wall", "used" => used}) when is_integer(used),
    do: %{budget | worked_ms: max(budget.worked_ms, used)}

  defp worked_at_least(budget, _data), do: budget

  # The summariser's call, charged and counted as it was live (Decision 769). A `compacted`
  # written before that has no usage, and folds as it always did.
  defp fold_summary_call(state, %{"usage" => %{} = usage} = data) do
    usage = Usage.from_json(usage)
    cost = get_in(data, ["gateway", "cost_micros"])

    %{
      state
      | budget: Budget.charge_usage(state.budget, usage),
        turn: Spend.call(state.turn, usage, cost)
    }
  end

  defp fold_summary_call(state, _data), do: state

  # A call stopped before it answered (Decision 788): one of the turn's calls, and the
  # budget charged what it had reported, which may be nothing.
  defp fold_stopped(state, %{"stopped" => %{} = stopped}) do
    usage = Usage.from_json(stopped["usage"])
    cost = get_in(stopped, ["gateway", "cost_micros"])

    %{
      state
      | budget: Budget.charge_usage(state.budget, usage),
        turn: Spend.call(state.turn, usage, cost)
    }
  end

  defp fold_stopped(state, _data), do: state

  defp fold_done(state, "agent_done", data),
    do: %{reclaim_run_grant(state) | done_reason: safe_reason(data["reason"]), turn: %Spend{}}

  defp fold_done(state, "agent_woken", _data), do: %{state | done_reason: nil}

  # Reasons are a closed set this module writes, so an unknown one from a log written
  # by a newer version still marks the agent finished rather than crashing replay.
  defp safe_reason(reason) when is_binary(reason) do
    String.to_existing_atom(reason)
  rescue
    ArgumentError -> :finished
  end

  defp safe_reason(_reason), do: :finished

  # A child's path is used once (Decision 688). One started again under a path an earlier
  # child had would replay that child's log — its conversation, its open calls, a `finish`
  # it already reported — instead of taking the task it was given. The number a path ends
  # in is the one to beat, rather than a count: a child that failed to start took a number
  # and wrote no `delegation_started`. A path without one counts as one more.
  defp child_seq(state, path) do
    with [_ | _] <- path,
         last when is_binary(last) <- List.last(path),
         [_, n] <- Regex.run(~r/#(\d+)$/, last) do
      max(state.child_seq, String.to_integer(n))
    else
      _ -> state.child_seq + 1
    end
  end

  # What to do after replay.
  #
  # `cold_start?` separates "the whole session came back" from "this one agent
  # crashed". A crashed agent inside a live session finishes what it started, which is
  # the at-least-once behaviour tools are written for and what the user watching it
  # expects.
  #
  # By default: **nothing**. A session that was mid-turn when the daemon died comes
  # back interrupted and makes no model call until someone asks it to carry on. The
  # alternative — picking up where it left off — means a crash loop spends money and
  # re-runs shell commands nobody is watching, which is a worse failure than a session
  # that waits.
  #
  # `resume_on_restart: true` opts back into the old behaviour: incomplete tool calls
  # are re-run (at-least-once, documented in docs/developer/architecture.md) and a turn the model owes
  # is taken.
  #
  # A turn that was cancelled is owed nothing, whichever kind of start this is: the
  # cancel closed its calls, and a conversation ending on the person's message or on the
  # results the cancel wrote only looks like a turn the model still owes. A log from
  # before cancels closed their calls still has them open, and goes the old way.
  defp resume_action(state, incomplete, awaiting, cold_start?, cancelled?) do
    cond do
      state.done_reason != nil -> :none
      cancelled? and incomplete == [] -> :none
      not cold_start? or state.config.resume_on_restart -> carry_on(state, incomplete)
      true -> interrupt(state, incomplete, awaiting)
    end
  end

  # A background child's end still to hand over is a turn owed, as it is to a resting agent
  # (Decision 853).
  defp carry_on(state, []),
    do: if(needs_turn?(state) or state.child_reports != [], do: :turn, else: :none)
  defp carry_on(_state, incomplete), do: {:rerun, incomplete}

  # A question at the gate still waiting on a person — a spent budget's (Decision 660), or
  # the failure guard's (Decision 687), which waits in the same place — is asked again
  # rather than dropped: the turn goes only as far as the gate, which asks under the same
  # id and makes no model call until it is answered. A cancelled one is not waiting.
  defp interrupt(state, [], awaiting) do
    cond do
      MapSet.member?(awaiting, state.budget_ask_pending) -> :turn
      needs_turn?(state) -> :interrupted
      true -> :none
    end
  end

  # A call that never finished because it was waiting for a person is not an interrupted
  # call. A session can go dormant with an approval or a question outstanding and be
  # answered three days later, and closing it off as an error on the way back would throw
  # away the turn the person is about to say yes to. It is re-dispatched instead, which
  # puts the request back in front of whoever is watching — and if the answer is already
  # in the log, the gate replies with it immediately.
  defp interrupt(_state, incomplete, awaiting) do
    {pending, stopped} = Enum.split_with(incomplete, fn {id, _name, _args} -> id in awaiting end)

    cond do
      pending == [] -> {:interrupted, stopped}
      stopped == [] -> {:rerun, pending}
      true -> {:resume, pending, stopped}
    end
  end

  # Calls with an approval requested and no decision, or a question asked and no answer.
  # All four events are durable, which is what makes this answerable from the log alone
  # after any amount of time. A cancelled turn is waiting for nobody, whatever it asked:
  # the cancel closed its calls, and in a log from before cancels did, they are closed off
  # on the way back like any other rather than asked again.
  defp awaiting_person(events) do
    Enum.reduce(events, MapSet.new(), fn
      %Event{type: type, data: %{"call_id" => id}}, awaiting
      when type in ["approval_requested", "question_asked"] ->
        MapSet.put(awaiting, id)

      %Event{type: type, data: %{"call_id" => id}}, awaiting
      when type in ["approval_decided", "question_answered"] ->
        MapSet.delete(awaiting, id)

      %Event{type: "cancelled"}, _awaiting ->
        MapSet.new()

      _event, awaiting ->
        awaiting
    end)
  end

  defp incomplete_calls(events) do
    completed =
      for %Event{type: "tool_call_completed", data: %{"call_id" => id}} <- events,
          into: MapSet.new(),
          do: id

    for %Event{type: "tool_call_started", data: data} <- events,
        not MapSet.member?(completed, data["call_id"]),
        do: {data["call_id"], data["name"], data["args"]}
  end

  # The turn a restart came back in the middle of: the model's calls whose results were back
  # before it. They reach the conversation with the ones it re-runs or closes, since the
  # model is owed a result for every call it made, and a `finish` among them still ends the
  # agent once the rest are back (Decision 693). Only a conversation that ends on the model's
  # calls has a turn open; `tool_results` closes one. And only an action that re-runs or
  # closes calls takes it up: one that takes nothing up would leave a `finish` summary
  # standing to end some later turn (Decision 688).
  defp takes_up_turn?({:resume, _pending, _stopped}), do: true
  defp takes_up_turn?({action, _calls}), do: action in [:interrupted, :rerun]
  defp takes_up_turn?(_action), do: false

  defp open_batch(state, events) do
    with %Message{role: :assistant} = message <- List.last(state.conversation),
         [_ | _] = uses <- Message.tool_uses(message) do
      turn = events |> Enum.reverse() |> Enum.take_while(&(&1.type != "llm_response"))

      started =
        for %Event{type: "tool_call_started", data: data} <- turn,
            into: %{},
            do: {data["call_id"], data}

      back =
        for %Event{type: "tool_call_completed", data: %{"call_id" => id} = data} <- turn,
            Map.has_key?(started, id),
            into: %{},
            do: {id, returned(state, started[id], data)}

      %{
        state
        | pending: back,
          call_order: Enum.map(uses, & &1.id),
          finish_summary: finished_with(back)
      }
    else
      _ -> state
    end
  end

  defp returned(state, started, completed) do
    result = %Result{
      call_id: completed["call_id"],
      name: completed["name"],
      ok?: completed["ok"] == true,
      content: resolve_payload(state, completed["content"])
    }

    %Call{
      id: completed["call_id"],
      name: completed["name"],
      args: started["args"] || %{},
      result: result
    }
  end

  # The parts the `finish` gave, read off its call as `Finish` read them live (Decision
  # 847); one from before the parts gave a summary alone.
  defp finished_with(back) do
    Enum.find_value(Map.values(back), fn
      %Call{name: "finish", args: %{} = args, result: %Result{ok?: true}} -> Finish.replayed(args)
      _call -> nil
    end)
  end

  # Whether the last thing that happened to a turn was a cancel: no input, model call or
  # tool call since. A turn the failure guard stopped (Decision 687) counts as one — the
  # harness cancelled it, and taking it up again after a restart is the loop it stopped —
  # and so does one a crashing agent ended (Decision 727), for the same reason.
  defp cancelled?(events) do
    last =
      events
      |> Enum.filter(&(&1.type in ~w(user_input llm_request tool_call_started cancelled turn_ended)))
      |> List.last()

    match?(%Event{type: "cancelled"}, last) or harness_stopped?(last)
  end

  defp harness_stopped?(%Event{type: "turn_ended", data: %{"reason" => reason}}),
    do: reason in ["tool_failures", "agent_failed"]

  defp harness_stopped?(_event), do: false

  defp needs_turn?(%State{conversation: []}), do: false

  defp needs_turn?(%State{conversation: conversation}) do
    # The model owes us a turn whenever the last thing said was ours.
    match?(%Message{role: :user}, List.last(conversation))
  end

  # -- :idle ------------------------------------------------------------------

  @doc false
  def idle(:internal, {:seed, text}, state) do
    start_turn(accept_input(state, :user, text, nil, %{command_id: command_id()}))
  end

  def idle(:internal, :turn, state), do: start_turn(state)

  # A run ended with a background child's end held: it is the next turn (Decision 853), after
  # any input that waited for the run to end, whose turn is given it too.
  def idle(:info, :child_reports, %State{child_reports: []}), do: {:keep_state_and_data, []}
  def idle(:info, :child_reports, state), do: start_turn(state)

  # Came back from a restart with work half-done. The calls that never finished are
  # closed off as errors rather than left dangling: the model needs a `tool_result` for
  # every `tool_use` it emitted, and a log with a `tool_call_started` and nothing after
  # it would look incomplete again on the next restart, forever.
  def idle(:internal, :interrupted, state), do: {:keep_state, state}

  # The results fold in with the turn's others that were back before the restart.
  def idle(:internal, {:interrupted, calls}, state) do
    state = close_interrupted(state, calls)
    {:keep_state, fold_results(state, State.ordered_results(state))}
  end

  def idle(:internal, {:rerun, calls}, state) do
    # Replay handed us calls that started but never completed. Re-dispatching them
    # here rather than in init keeps one code path for tool dispatch.
    dispatch_reruns(state, calls)
  end

  # Some were waiting for a person and some were not. The ones that were not are closed
  # off first, so the model has a `tool_result` for every `tool_use` it emitted, and then
  # the waiting ones go back out; the turn's results fold in together once they are back.
  def idle(:internal, {:resume, pending, stopped}, state) do
    state |> close_interrupted(stopped) |> dispatch_reruns(pending)
  end

  def idle({:call, from}, :snapshot, state), do: reply_snapshot(from, :idle, state)

  # A compaction a person asked for, while nothing runs: the summariser's call, and back to
  # rest. One with nothing old enough to summarise is refused rather than started, so the
  # person hears why nothing happened.
  def idle({:call, from}, {:compact, actor, command_id}, state) do
    {_keep, drop} = state |> shown_left_out(state.conversation) |> split_for_compaction()

    if drop == [] do
      {:keep_state_and_data, [{:reply, from, {:error, :too_little}}]}
    else
      state = %{state | compact_reason: "manual", compact_command: {actor, command_id}}
      {:next_state, name, state} = enter_compaction(state, :idle)
      {:next_state, name, state, [{:reply, from, :ok}]}
    end
  end

  # An iteration of a loop that has stopped since it was sent, or of one this agent was
  # never told about. Dropped: nothing is asking for it any more.
  def idle(:info, {:input, :loop, %{loop: loop}, _actor, _meta}, %State{loop: current})
      when loop != current,
      do: {:keep_state_and_data, []}

  def idle(:info, {:input, source, content, actor, meta}, state) do
    start_turn(accept_input(state, source, content, actor, meta))
  end

  def idle(:info, {:switch_profile, name, definitions, meta}, state) do
    {:keep_state, do_switch_profile(state, name, definitions, meta)}
  end

  def idle(:info, {:effort, change, meta}, state), do: {:keep_state, put_effort(state, change, meta)}

  # Resting, nothing is in flight but what it left running in the background (Decision 853),
  # which a cancel stops.
  def idle(:info, :cancel, %State{background: background} = state) when map_size(background) > 0,
    do: cancel_everything(state)

  def idle(:info, :cancel, state), do: {:keep_state, state}

  def idle(event_type, event, state), do: common(event_type, event, :idle, state)

  # -- :thinking --------------------------------------------------------------

  @doc false
  def thinking({:call, from}, :snapshot, state), do: reply_snapshot(from, :thinking, state)

  def thinking(:info, {:llm_stream_started, ref, pid}, %State{llm_ref: ref} = state) do
    monitor = Process.monitor(pid)
    {:keep_state, %{state | llm_monitor: monitor} |> State.watch(monitor, {:llm, ref})}
  end

  def thinking(:info, {:llm_first_byte, ref}, %State{llm_ref: ref} = state),
    do: {:keep_state, first_byte(state)}

  def thinking(:info, {:llm_headers, ref, %Gateway{} = gateway}, %State{llm_ref: ref} = state),
    do: {:keep_state, %{state | llm_gateway_id: gateway.request_id}}

  def thinking(:info, {:llm_delta, ref, delta}, %State{llm_ref: ref} = state) do
    state = first_byte(state)
    publish(state, %{type: :llm_delta, data: Delta.to_json(delta)})
    {:keep_state, accumulate_delta(state, delta)}
  end

  # What the provider has reported of the call so far, a running total: the response's
  # replaces it, and a call given up on is counted by it (Decision 788).
  def thinking(:info, {:llm_usage, ref, %Usage{} = usage}, %State{llm_ref: ref} = state),
    do: {:keep_state, %{first_byte(state) | llm_usage: usage}}

  def thinking(:info, {:llm_done, ref, %Response{} = response}, %State{llm_ref: ref} = state) do
    state = state |> stream_ended("answered", response.stop_reason) |> clear_llm() |> record_response(response)
    handle_response(state, response)
  end

  def thinking(:info, {:llm_error, ref, reason}, %State{llm_ref: ref} = state) do
    classified = Provider.classify(reason)
    described = Provider.describe_error(classified)
    call = failed_call(state, nil)
    state = state |> stream_ended("failed", described) |> clear_llm()

    case classified do
      {:context_overflow, _detail} = overflow -> context_overflow(state, overflow, call)
      _other -> llm_failed(state, described, nil, call)
    end
  end

  def thinking(:info, {:llm_timeout, ref}, %State{llm_ref: ref} = state),
    do: given_up(state, Provider.describe_error({:timeout, state.config.llm_timeout_ms}), "total")

  # Not a byte came in `llm_first_byte_ms`: the call is stopped as one that outlasts
  # `llm_timeout_ms` is, and the turn fails with a sentence naming the host. A reply that
  # has begun is not held to this; it may pause for as long as the whole call is given.
  def thinking(:info, {:llm_first_byte_timeout, ref}, %State{llm_ref: ref, llm_first_byte_timer: timer} = state)
      when timer != nil,
      do: given_up(state, first_byte_sentence(state), "first_byte")

  def thinking(:info, :cancel, state), do: cancel_everything(state)

  def thinking(:info, {:input, _source, _content, _actor, _meta} = event, state),
    do: queue_input(state, event)

  def thinking(:info, {:switch_profile, _name, _definitions, _meta}, _state),
    do: {:keep_state_and_data, :postpone}

  def thinking(:info, {:effort, _change, _meta}, _state), do: {:keep_state_and_data, :postpone}

  def thinking(event_type, event, state), do: common(event_type, event, :thinking, state)

  # -- :acting ----------------------------------------------------------------

  @doc false
  def acting({:call, from}, :snapshot, state), do: reply_snapshot(from, :acting, state)

  def acting(:info, {:tool_result, call_id, %Result{} = result}, state) do
    case Map.fetch(state.pending, call_id) do
      {:ok, call} -> state |> complete_call(call, result) |> maybe_next_turn()
      :error -> {:keep_state_and_data, []}
    end
  end

  def acting(:info, {:child_result, ref, child_result}, state) do
    case find_call_by_child(state, ref) do
      nil ->
        background_ended(state, ref, child_result, :acting)

      call ->
        state
        |> charge_child_usage(child_result)
        |> complete_call(call, child_result_to_result(call, child_result))
        |> stop_child(call)
        |> maybe_next_turn()
    end
  end

  def acting(:info, {:tool_timeout, call_id}, state) do
    case Map.fetch(state.pending, call_id) do
      {:ok, %Call{result: nil} = call} ->
        kill_task(state, call)
        result = Result.error(call.id, call.name, {:timeout, tool_timeout(state)})
        state |> complete_call(call, result) |> maybe_next_turn()

      _ ->
        {:keep_state_and_data, []}
    end
  end

  def acting(:info, {:approval, call_id, decision}, state) do
    Approvals.decide(state.session_id, call_id, decision)
    {:keep_state_and_data, []}
  end

  # A delegation the person was asked about (Decision 850), answered.
  def acting(:info, {:delegation_answer, call_id, answer}, state) do
    case Map.fetch(state.pending, call_id) do
      {:ok, %Call{result: nil, child_ref: nil} = call} ->
        {:keep_state, delegation_answered(state, call, answer)}

      _ ->
        {:keep_state_and_data, []}
    end
  end

  def acting(:info, :cancel, state), do: cancel_everything(state)

  def acting(:info, {:input, _source, _content, _actor, _meta} = event, state),
    do: queue_input(state, event)

  def acting(:info, {:switch_profile, _name, _definitions, _meta}, _state),
    do: {:keep_state_and_data, :postpone}

  def acting(:info, {:effort, _change, _meta}, _state), do: {:keep_state_and_data, :postpone}

  def acting(event_type, event, state), do: common(event_type, event, :acting, state)

  # -- :waiting ---------------------------------------------------------------
  #
  # The budget is spent, or a tool keeps failing, and the person attached has been asked
  # (Decisions 660, 687). Nothing runs; input queues as it does mid-turn; the answer comes
  # back from the task that waited on `Troupe.Session.Questions`.

  @doc false
  def waiting({:call, from}, :snapshot, state), do: reply_snapshot(from, :waiting, state)

  def waiting(:info, {:budget_answer, call_id, answer}, %State{budget_ask_pending: call_id} = state) do
    budget_answered(%{state | budget_ask_task: nil}, budget_decision(state, answer))
  end

  def waiting(:info, {:failure_answer, call_id, answer}, %State{budget_ask_pending: call_id} = state) do
    failures_answered(%{state | budget_ask_task: nil}, failure_decision(answer))
  end

  def waiting(:info, :cancel, state), do: cancel_everything(state)

  def waiting(:info, {:input, _source, _content, _actor, _meta} = event, state),
    do: queue_input(state, event)

  def waiting(:info, {:switch_profile, _name, _definitions, _meta}, _state),
    do: {:keep_state_and_data, :postpone}

  def waiting(:info, {:effort, _change, _meta}, _state), do: {:keep_state_and_data, :postpone}

  def waiting(event_type, event, state), do: common(event_type, event, :waiting, state)

  # -- :compacting ------------------------------------------------------------

  @doc false
  def compacting({:call, from}, :snapshot, state), do: reply_snapshot(from, :compacting, state)

  def compacting(:info, {:llm_stream_started, ref, pid}, %State{llm_ref: ref} = state) do
    monitor = Process.monitor(pid)
    {:keep_state, %{state | llm_monitor: monitor} |> State.watch(monitor, {:llm, ref})}
  end

  def compacting(:info, {:llm_first_byte, ref}, %State{llm_ref: ref} = state),
    do: {:keep_state, first_byte(state)}

  def compacting(:info, {:llm_headers, ref, %Gateway{} = gateway}, %State{llm_ref: ref} = state),
    do: {:keep_state, %{state | llm_gateway_id: gateway.request_id}}

  def compacting(:info, {:llm_delta, ref, _delta}, %State{llm_ref: ref} = state),
    do: {:keep_state, first_byte(state)}

  def compacting(:info, {:llm_usage, ref, %Usage{} = usage}, %State{llm_ref: ref} = state),
    do: {:keep_state, %{first_byte(state) | llm_usage: usage}}

  def compacting(
        :info,
        {:llm_done, ref, %Response{stop_reason: :max_tokens} = response},
        %State{llm_ref: ref} = state
      ),
      do: state |> stream_ended("answered", :max_tokens) |> clear_llm() |> summary_cut(response)

  def compacting(:info, {:llm_done, ref, %Response{} = response}, %State{llm_ref: ref} = state) do
    state = state |> stream_ended("answered", response.stop_reason) |> clear_llm() |> apply_compaction(response)
    resume_after_compaction(state)
  end

  # A summary refused, or whose stream crashed, after the provider had said what it used is
  # counted by what it said, as a stopped call is; one refused before a word is no call.
  def compacting(:info, {:llm_error, ref, reason}, %State{llm_ref: ref} = state) do
    state = stream_ended(state, "failed", Provider.describe_error(reason))
    {state, stopped} = if state.llm_usage, do: stop_llm(state), else: {clear_llm(state), nil}
    summary_failed(state, reason, stopped, nil)
  end

  # A summary that never comes fails as one refused does, after as long as any other
  # model call is given, and is stopped as any other is. One whose first byte never comes
  # is given up on sooner, as a turn's call is.
  def compacting(:info, {:llm_timeout, ref}, %State{llm_ref: ref} = state) do
    reason = {:timeout, state.config.llm_timeout_ms}
    state = stream_ended(state, "failed", Provider.describe_error(reason))
    {state, stopped} = stop_llm(state)
    summary_failed(state, reason, stopped, "total")
  end

  def compacting(:info, {:llm_first_byte_timeout, ref}, %State{llm_ref: ref, llm_first_byte_timer: timer} = state)
      when timer != nil do
    reason = {:first_byte, state.llm_host, state.config.llm_first_byte_ms}
    state = stream_ended(state, "failed", Provider.describe_error(reason))
    {state, stopped} = stop_llm(state)
    summary_failed(state, reason, stopped, "first_byte")
  end

  def compacting(:info, :cancel, state), do: cancel_everything(state)

  def compacting(:info, {:input, _source, _content, _actor, _meta} = event, state),
    do: queue_input(state, event)

  def compacting(:info, {:switch_profile, _name, _definitions, _meta}, _state),
    do: {:keep_state_and_data, :postpone}

  def compacting(:info, {:effort, _change, _meta}, _state), do: {:keep_state_and_data, :postpone}

  def compacting(event_type, event, state), do: common(event_type, event, :compacting, state)

  # -- :done ------------------------------------------------------------------

  @doc false
  def done({:call, from}, :snapshot, state), do: reply_snapshot(from, :done, state)

  def done(:info, {:input, :loop, %{loop: loop}, _actor, _meta}, %State{loop: current})
      when loop != current,
      do: {:keep_state_and_data, []}

  # The model said it was finished and the person has more to say. The `finish` call's
  # result is already in the conversation, so the model owes nothing and the input is
  # simply the next turn. Only the root: a subagent that finished has reported to its
  # parent, and its parent is what the person talks to.
  def done(
        :info,
        {:input, source, content, actor, meta},
        %State{done_reason: :finished, parent: nil} = state
      ) do
    log(state, :agent_woken, %{"from" => "finished", "source" => Atom.to_string(source)})
    start_turn(accept_input(%{state | done_reason: nil}, source, content, actor, meta))
  end

  # Deliberately not postponed: a budget that ran out is not changed by asking again,
  # so a postponed event would sit in the mailbox for the life of the process.
  def done(:info, {:input, source, _content, _actor, _meta}, state) do
    log(state, :input_after_done, %{"source" => Atom.to_string(source)})
    {:keep_state_and_data, []}
  end

  def done(:info, :cancel, _state), do: {:keep_state_and_data, []}

  # Nothing is in flight, so a switch is applied now rather than postponed, which here
  # would be for good (Decision 841): a finished branch's next input runs on the agent it
  # was switched to. It wakes nothing; one whose budget ran out stays done.
  def done(:info, {:switch_profile, name, definitions, meta}, state),
    do: {:keep_state, do_switch_profile(state, name, definitions, meta)}

  def done(:info, {:effort, change, meta}, state), do: {:keep_state, put_effort(state, change, meta)}

  def done(event_type, event, state), do: common(event_type, event, :done, state)

  # -- shared event handling --------------------------------------------------

  # A monitor firing is attributed to whatever it was watching. Anything else is
  # logged and dropped: an unknown message must never crash an agent.
  defp common(:info, {:DOWN, monitor, :process, _pid, reason}, state_name, state) do
    case Map.get(state.monitors, monitor) do
      {:llm, ref} when state.llm_ref == ref ->
        handle_llm_down(state_name, State.unwatch(state, monitor), ref, reason)

      {:tool, call_id} ->
        handle_tool_down(state_name, State.unwatch(state, monitor), call_id, reason)

      {:child, child_ref} ->
        handle_child_down(state_name, State.unwatch(state, monitor), child_ref, reason)

      _ ->
        {:keep_state, State.unwatch(state, monitor)}
    end
  end

  # A child started in the background reports in whatever state its parent is in (Decision
  # 853); a waited-for one only ever finds its parent `:acting`, which takes it there.
  defp common(:info, {:child_result, ref, result}, state_name, state),
    do: background_ended(state, ref, result, state_name)

  # The goal is taken in every state, `:done` included: a finished agent woken by the next
  # input should find the goal it was given while it rested.
  defp common(:info, {:goal, text, actor, command_id}, _state_name, state) do
    {:keep_state, put_goal(state, text, actor, command_id)}
  end

  # Taken in every state, as the goal is: a clone the pod made while the agent worked is
  # there for its next call to say.
  defp common(:info, {:repositories, change, actor}, _state_name, state) do
    log(state, :session_repository_changed, change, actor)
    {:keep_state, %{state | repositories: repositories_said(change)}}
  end

  defp common(:info, {:loop, loop_id}, _state_name, state), do: {:keep_state, %{state | loop: loop_id}}

  # A cancel says who asked; the state it arrives in carries it out as it always did.
  defp common(:info, {:cancel, actor}, _state_name, state),
    do: {:keep_state, %{state | cancelled_by: actor}, [{:next_event, :info, :cancel}]}

  # Only a turn the loop started is cancelled with it: a person's own turn, in flight
  # while the loop's next iteration waited behind it, is theirs to finish.
  defp common(:info, {:loop_ended, cancel?}, state_name, state) do
    state = %{state | loop: nil}

    if cancel? and state.turn_mode == :loop and state_name in [:thinking, :acting, :waiting, :compacting],
      do: cancel_everything(state),
      else: {:keep_state, state}
  end

  defp common({:call, from}, {:view_call, call, actor}, _state_name, state) do
    name = Troupe.MCP.tool_name(call.server, call.tool)
    id = "view-" <> (8 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false))
    ctx = %{base_ctx(state, id) | turn_actor: actor}

    case Tools.authorize(name, state.definition, ctx, call.arguments) do
      {:run, %Troupe.MCP.Tool{} = tool, _mode} ->
        run = fn -> run_view_call(state, from, tool, call, ctx, actor) end
        {:ok, _pid} = Task.Supervisor.start_child(tasks(state), run)
        :keep_state_and_data

      # A tool a person's client offers under that name is no server's: a view calls its
      # own server's tools alone.
      {:run, _not_a_servers, _mode} ->
        {:keep_state_and_data, [{:reply, from, {:error, {:refused, "#{name} is not one of #{call.server}'s tools"}}}]}

      {:reject, %{content: sentence}} ->
        {:keep_state_and_data, [{:reply, from, {:error, {:refused, sentence}}}]}
    end
  end

  defp common({:call, from}, :goal, _state_name, state) do
    {:keep_state_and_data, [{:reply, from, state.goal}]}
  end

  defp common({:call, from}, :effort, _state_name, state) do
    view = Troupe.Agent.Effort.view(state.config, state.definition.model, chosen_effort(state))
    {:keep_state_and_data, [{:reply, from, view}]}
  end

  defp common({:call, from}, {:check_effort, change}, _state_name, state) do
    said = Troupe.Agent.Effort.check(state.config, state.definition.model, chosen_effort(state), change)
    {:keep_state_and_data, [{:reply, from, said}]}
  end

  defp common({:call, from}, :repositories, _state_name, state) do
    held = state.repositories && state.repositories["repositories"]
    {:keep_state_and_data, [{:reply, from, held}]}
  end

  defp common({:call, from}, :definitions, _state_name, state) do
    {:keep_state_and_data, [{:reply, from, state.definitions}]}
  end

  defp common({:call, from}, :skill_sources, _state_name, state) do
    ws = state.workspace
    found = Skills.found(state.bundle, ws.root_real, trusted: ws.trusted?)
    {:keep_state_and_data, [{:reply, from, Skills.sources(found)}]}
  end

  # A person's own command (Decision 813), in every state: what it runs with, and its end,
  # written here so the log and what the next call is given agree.
  defp common({:call, from}, :shell_setup, _state_name, state) do
    setup = %{workspace: state.workspace, config: state.config, definitions: state.definitions}
    {:keep_state_and_data, [{:reply, from, setup}]}
  end

  # A runner whose call reached an agent that wrote the record and was killed before it
  # answered calls again, and the agent that took over has the record from the log already.
  defp common({:call, from}, {:shell_ran, data, actor}, _state_name, state) do
    if MapSet.member?(state.shell_runs, data["run_id"]) do
      {:keep_state_and_data, [{:reply, from, :ok}]}
    else
      log(state, :user_shell, data, actor)
      {:keep_state, hold_shell(state, data), [{:reply, from, :ok}]}
    end
  end

  # A call of this agent's, or of one under it, began or stopped waiting on a person.
  defp common(:info, {:person_wait, id, waiting?}, state_name, state),
    do: {:keep_state, person_wait(state, id, waiting?, state_name)}

  defp common(:info, message, state_name, state) do
    Logger.debug(
      "troupe agent #{State.label(state)} dropped #{inspect(message)} in #{state_name}"
    )

    {:keep_state_and_data, []}
  end

  defp common({:call, from}, {:compact, _actor, _command_id}, _state_name, _state),
    do: {:keep_state_and_data, [{:reply, from, {:error, :busy}}]}

  defp common({:call, from}, request, _state_name, state) do
    Logger.debug("troupe agent #{State.label(state)} got unknown call #{inspect(request)}")
    {:keep_state_and_data, [{:reply, from, {:error, :unknown_request}}]}
  end

  defp common(_event_type, _event, _state_name, _state), do: {:keep_state_and_data, []}

  # A view's call, off the agent's process: run, written as `view_tool_called`, answered.
  # The gate let it through in `authorize/4` and nobody is asked, so its verdict is final
  # here, and recorded here as the agent's own calls are in `Tools.run_task/4`.
  defp run_view_call(state, from, %Troupe.MCP.Tool{server: server} = tool, call, ctx, actor) do
    MCPCalls.record(tool, ctx, :allowed)
    result = Tools.execute(tool, call.arguments, ctx)

    data =
      %{"view" => call.view, "server" => server, "tool" => call.tool, "ok" => result.ok?}
      |> then(&if(call.command_id, do: Map.put(&1, "command_id", call.command_id), else: &1))

    {:ok, _seq} = Log.append(state.session_id, state.agent_path, :view_tool_called, data, actor)
    :gen_statem.reply(from, {:ok, result})
  end

  defp handle_llm_down(_state_name, state, _ref, :normal), do: {:keep_state, state}

  defp handle_llm_down(state_name, state, ref, reason)
       when state_name in [:thinking, :compacting] do
    {:keep_state, state, [{:next_event, :info, {:llm_error, ref, {:stream_crashed, reason}}}]}
  end

  defp handle_llm_down(_state_name, state, _ref, _reason), do: {:keep_state, state}

  defp handle_tool_down(_state_name, state, call_id, reason) do
    case Map.fetch(state.pending, call_id) do
      {:ok, %Call{result: nil} = call} when reason != :normal ->
        result = Result.error(call.id, call.name, {:tool_crashed, inspect(reason)})
        {:keep_state, state, [{:next_event, :info, {:tool_result, call_id, result}}]}

      _ ->
        {:keep_state, state}
    end
  end

  # A child Node that exceeded its restart intensity becomes an error result for that
  # one delegation. Siblings are untouched — the whole point of per-delegation Nodes.
  #
  # A child in the background that does the same ends `failed`, and its parent is handed what
  # its log says it had done (Decision 853).
  defp handle_child_down(state_name, state, child_ref, reason) do
    case {find_call_by_child(state, child_ref), Map.fetch(state.background, child_ref)} do
      {%Call{result: nil}, _} when reason != :normal ->
        {:keep_state, state,
         [{:next_event, :info, {:child_result, child_ref, {:error, {:child_failed, reason}}}}]}

      {nil, {:ok, child}} when reason != :normal ->
        state |> end_background(child, "failed") |> deliver(state_name)

      _ ->
        {:keep_state, state}
    end
  end

  # -- input ------------------------------------------------------------------

  # An input that arrived mid-turn. `gen_statem` re-queues a postponed event on the next
  # state change, so the wait costs nothing — but it re-queues it on *every* state change,
  # and `thinking -> acting` is one. Announcing from here without remembering what has
  # been announced would tell everybody watching that the same input was queued three
  # times, which is worse than not telling them at all.
  #
  # A loop's iteration waits unannounced: nobody typed it and is waiting to see it taken,
  # and one whose loop stops while it waits is dropped, which an `input_queued` would
  # leave standing for ever. `input_accepted` still says when it is taken.
  defp queue_input(_state, {:input, :loop, _content, _actor, _meta}),
    do: {:keep_state_and_data, :postpone}

  defp queue_input(state, {:input, source, content, actor, meta}) do
    command_id = meta.command_id

    cond do
      MapSet.member?(state.queued, command_id) ->
        {:keep_state_and_data, :postpone}

      not acceptable?(source, content) ->
        {:keep_state_and_data, :postpone}

      true ->
        # Durable, and visible to everyone: somebody typed something and nothing
        # happened, and they are entitled to know whether it was taken.
        log(
          state,
          :input_queued,
          %{
            "command_id" => command_id,
            "author" => author(actor, source),
            "text" => rendered(source, content)
          },
          actor
        )

        {:keep_state, %{state | queued: MapSet.put(state.queued, command_id)}, [:postpone]}
    end
  end

  defp accept_input(state, source, content, actor, meta) do
    if acceptable?(source, content) do
      # The person's commands since the last call come first, in the order they happened:
      # "the tests fail, fix them" after `!mix test` reads after the run it is about.
      state = fold_shell(state)

      # Before the content, and carrying the author and the command id, which is what a
      # client's optimistic render reconciles against.
      log(
        state,
        :input_accepted,
        %{"command_id" => meta.command_id, "author" => author(actor, source)},
        actor
      )

      state = %{
        state
        | queued: MapSet.delete(state.queued, meta.command_id),
          turn_actor: turn_actor(state, source, actor)
      }

      brief_attempted(state)

      state
      |> apply_input(source, content, actor, meta.command_id)
      |> show_todos()
      |> instructions_due()
      |> let_go()
    else
      Logger.debug("troupe: ignoring #{inspect(source)} input of #{inspect(content)}")
      state
    end
  end

  defp acceptable?(:user, text), do: is_binary(text)
  defp acceptable?(:watch, %Trigger{}), do: true
  defp acceptable?(:tui_todo_edit, %Todo.Edit{}), do: true
  defp acceptable?(:loop, %{loop: loop, text: text}), do: is_binary(loop) and is_binary(text)
  defp acceptable?(_source, _content), do: false

  # What a person reading the log would call the author. A subject when there is one —
  # several clients on one session is the whole point — and otherwise the source, because
  # "watch" says more about who asked than "system" does.
  defp author(%Event.Actor{subject: subject}, _source) when is_binary(subject), do: subject
  defp author(_actor, source), do: Atom.to_string(source)

  # Who the turn an input starts is for: the person who typed it, or a `/loop` they run. A
  # subagent's inputs are its task and what it is told, and its turn stays the one that
  # delegated to it; any other input no person typed is nobody's.
  defp turn_actor(%State{parent: parent} = state, _source, _actor) when is_pid(parent),
    do: state.turn_actor

  defp turn_actor(_state, source, %Event.Actor{kind: :user, subject: subject})
       when source in [:user, :loop, "user", "loop"] and is_binary(subject),
       do: subject

  defp turn_actor(_state, _source, _actor), do: nil

  # Replayed, as the input was taken, for the inputs that start a turn; any other event, a
  # harness note, a subagent's end or a person's command, lands inside one and leaves whose
  # it is.
  defp folded_actor(%Event{type: "user_input", data: %{"source" => source}} = event, state)
       when source in ~w(user loop watch tui_todo_edit),
       do: %{state | turn_actor: turn_actor(state, source, event.actor)}

  defp folded_actor(_event, state), do: state

  defp rendered(:watch, %Trigger{} = trigger), do: Trigger.render(trigger)
  defp rendered(:tui_todo_edit, %Todo.Edit{} = edit), do: inspect(edit)
  defp rendered(_source, text) when is_binary(text), do: text
  defp rendered(_source, content), do: inspect(content)

  # The `user_input` carries the command id its `input_accepted` did: it is the copy with
  # the text, and what a client that drew the line when it was typed knows it by (#181).
  defp apply_input(state, :user, text, actor, command_id) do
    log(
      state,
      :user_input,
      %{"source" => "user", "text" => text, "command_id" => command_id},
      actor
    )

    %{state | conversation: state.conversation ++ [Message.user(text)], turn_mode: :normal}
  end

  defp apply_input(state, :watch, %Trigger{} = trigger, _actor, command_id) do
    text = Trigger.render(trigger)
    log(state, :user_input, %{"source" => "watch", "text" => text, "command_id" => command_id})

    # An `AI?` turn runs under the plan permission set so it cannot edit, then the
    # profile goes back. `turn_mode` is what `effective_definition/1` reads.
    mode = if trigger.mode == :question, do: :question, else: :normal
    %{state | conversation: state.conversation ++ [Message.user(text)], turn_mode: mode}
  end

  # An iteration of `/loop`: a user message the model reads like any other, logged as the
  # loop's rather than a person's, on a turn whose `turn_mode` offers `goal_complete`.
  defp apply_input(state, :loop, %{text: text}, actor, command_id) do
    log(
      state,
      :user_input,
      %{"source" => "loop", "text" => text, "command_id" => command_id},
      actor
    )

    %{state | conversation: state.conversation ++ [Message.user(text)], turn_mode: :loop}
  end

  defp apply_input(state, :tui_todo_edit, %Todo.Edit{} = edit, _actor, command_id) do
    {todos, note} = Todo.Edit.apply(edit, state.todos)
    log(state, :todo_updated, %{"items" => Enum.map(todos, &Todo.to_json/1), "source" => "tui"})

    log(state, :user_input, %{
      "source" => "tui_todo_edit",
      "text" => note,
      "command_id" => command_id
    })

    %{
      state
      | todos: todos,
        conversation: state.conversation ++ [Message.user(note)],
        turn_mode: :normal
    }
  end

  # -- the person's own commands (Decision 813) -------------------------------

  defp hold_shell(state, data) do
    state = %{state | shell_runs: MapSet.put(state.shell_runs, data["run_id"])}

    case data do
      %{"agent" => true} -> %{state | shell_notes: state.shell_notes ++ [Shell.note(data)]}
      _kept_from_the_agent -> state
    end
  end

  # Before a model call, and only there: never between a tool call and its results, since
  # a call is only ever made with every result in. One user message for whatever ran since
  # the last call, written as `user_input` from `shell` so a replay puts it back.
  defp fold_shell(%State{shell_notes: []} = state), do: state

  defp fold_shell(state) do
    text = Enum.join(state.shell_notes, "\n\n")
    log(state, :user_input, %{"source" => "shell", "text" => text})
    %{state | conversation: state.conversation ++ [Message.user(text)], shell_notes: []}
  end

  # The ends of children started in the background (Decision 853), in the same place and for
  # the same reason: each a user message of its own, written as a `user_input` from
  # `subagent`, which is also the record that it was handed over, once.
  defp fold_child_reports(%State{child_reports: []} = state), do: state

  defp fold_child_reports(state) do
    messages =
      for ended <- state.child_reports do
        log(state, :user_input, Background.input(ended))
        Message.user(ended.text)
      end

    %{state | conversation: state.conversation ++ messages, child_reports: []}
  end

  # -- turns ------------------------------------------------------------------

  defp start_turn(state) do
    case gate(state) do
      halt when halt != :ok ->
        gate_halt(halt)

      :ok ->
        info(state, "#{turn_label(state)} preparing")

        {state, held} =
          state
          |> clock_on()
          |> fold_shell()
          |> fold_child_reports()
          |> take_organisation()
          |> take_memory()
          |> hold_turn_tools()

        # After the hold, so the harness's word names the tools this turn offers.
        state = load_instructions(state)

        {state, attached} = attach_turn_context(state)
        definition = effective_definition(state)
        request = state |> build_request(definition) |> Request.identified()
        {prefix, changed} = prefix_changes(state.prefix, request)
        :ok = note_held(state, request)
        :ok = note_effort_held(state, request)
        state = announce_context(state)

        log(
          state,
          :llm_request,
          %{
            "model" => request.model,
            # The count, not the messages: the whole conversation is already in the log
            # once, and writing it again on every turn makes the log grow with the square
            # of the turns.
            "message_count" => length(request.messages),
            "tools" => Enum.map(request.tools, & &1.name),
            "profile" => definition.name,
            # What the prompt was made of, in bytes: which part is the large
            # one is the question a long turn's bill raises.
            "prompt_bytes" => prompt_bytes(state, request),
            # The name the call goes with, which a gateway's log can be searched by.
            "request_id" => request.request_id
          }
          |> Map.merge(changed)
          |> put_attached(attached)
          |> put_held(held)
          |> put_behind(state)
        )

        state =
          state
          |> send_request(request)
          |> Map.merge(%{
            llm_summariser: false,
            llm_text: "",
            llm_tool_names: %{},
            prefix: prefix,
            output_cap: request.max_tokens
          })

        info(state, "#{call_label(state)} asking #{request.model} at #{state.llm_host}")
        publish_state(state, :thinking)
        {:next_state, :thinking, state}
    end
  end

  defp put_behind(data, %State{overflow_left_out: true, compacted_through: behind}),
    do: Map.put(data, "behind", behind)

  defp put_behind(data, _state), do: data

  # Whether this call's system prompt and tools are those of the agent's call before it
  # (issue #465, Decision 815): what a kept thinking block and the cached prefix are bound
  # to, on the call's `llm_request` for `Troupe.Bench.Prefix` to count. Not on an agent's
  # first call, nor on the first after a restart, which has no call before it to compare.
  defp prefix_changes(previous, %Request{} = request) do
    prefix = %{system: digest(Request.system_text(request)), tools: digest(request.tools)}

    changed =
      case previous do
        nil ->
          %{}

        %{system: system, tools: tools} ->
          %{"system_changed" => system != prefix.system, "tools_changed" => tools != prefix.tools}
      end

    {prefix, changed}
  end

  defp digest(term), do: :crypto.hash(:sha256, :erlang.term_to_binary(term, [:deterministic]))

  defp put_attached(data, nil), do: data

  defp put_attached(data, {sections, put}),
    do: data |> Map.put("turn_context", sections) |> Map.put("turn_context_block", put)

  defp put_held(data, nil), do: data
  defp put_held(data, held), do: Map.put(data, "turn_hold", held)

  # The profile in force for this turn. Normally the agent's own; during an `AI?` watch
  # turn, the agent's own under the plan permission set (Decision 844): its model, prompt
  # and turns, with only the tools `plan` has too and `plan`'s denials over its own, so a
  # question cannot edit files and `answer` stays the cheap agent TUI Decision 67 made it.
  defp effective_definition(%State{turn_mode: :question, definition: own} = state) do
    case Definitions.fetch(state.definitions, "plan") do
      {:ok, plan} -> under_plan(own, plan)
      {:error, _} -> own
    end
  end

  defp effective_definition(%State{definition: definition}), do: definition

  defp under_plan(own, plan) do
    tools =
      case {own.tools, plan.tools} do
        {tools, :all} -> tools
        {:all, tools} -> tools
        {tools, allowed} -> Enum.filter(tools, &(&1 in allowed))
      end

    denied = for {name, :deny} <- plan.permissions, into: %{}, do: {name, :deny}
    %{own | tools: tools, permissions: Map.merge(own.permissions, denied)}
  end

  # The MCP servers' and the person's clients' tools, taken as a turn's first call begins
  # and held for the rest of the turn (Decision 871, as 798 holds the instruction files):
  # what comes or goes in the middle of a turn is offered, or not, from the next one. The
  # skills too (Decision 876), and what was taken goes on that call's `llm_request`, whole
  # or by the digest of the hold written whole before it, for a restart to fold back.
  defp hold_turn_tools(%State{turn_tools: nil} = state) do
    for note <- Tools.take_person_tools(state.session_id, state.config),
        do: log(state, :config_note, %{"key" => "connections", "message" => note})

    tools = Tools.mcp(state.session_id)
    ws = state.workspace
    skills = Skills.found(state.bundle, ws.root_real, trusted: ws.trusted?)
    {held, written} = tools |> Hold.to_json(skills) |> Hold.written(state.hold_written)
    {%{state | turn_tools: tools, turn_skills: skills, hold_written: written}, held}
  end

  defp hold_turn_tools(state), do: {state, nil}

  # A turn's hold let go of, as the turn ends or an input is taken: the next call takes it.
  defp let_go(state), do: %{state | turn_tools: nil, turn_skills: nil}

  # The configuration a change to the organisation's document gave the session since this
  # agent last took one (`Troupe.Session.Organisation`), taken by the root as a turn begins
  # and never during one, and said in a line. Its children are started with the root's
  # configuration, so they follow. The budget's use so far is kept, and its limits held to
  # what the organisation now enforces; a looser limit is had by asking, as before. The
  # organisation's memory is not taken here but by `take_memory/1`, which says so and reads
  # the instructions again.
  defp take_organisation(%State{agent_path: ["root"]} = state) do
    case Organisation.given(state.session_id) do
      %{revision: revision, config: config} = given when revision != state.organisation_taken ->
        log(state, :config_note, %{
          "key" => "organisation",
          "message" => Organisation.line(given)
        })

        {:ok, provider} = Provider.adapter(config.provider)

        %{
          state
          | config: %{config | plane_memory: state.config.plane_memory},
            provider: provider,
            budget: held_budget(state.budget, config.ceilings),
            organisation_taken: revision
        }

      _nothing_new ->
        state
    end
  end

  defp take_organisation(state), do: state

  defp held_budget(budget, ceilings) do
    Enum.reduce(ceilings, budget, fn
      {dimension, %{limit: limit}}, budget when dimension in [:max_turns, :wall_clock] ->
        field = Troupe.Budget.field(dimension)
        Map.update!(budget, field, &min(&1, limit))

      _other, budget ->
        budget
    end)
  end

  # The tools are offered knowing whether the model they go to binds its thinking to them:
  # one that does is offered the same on every call.
  defp build_request(state, definition) do
    ctx = base_ctx(state, "")
    tools = Tools.specs(definition, ctx)

    %Request{
      model: nil,
      messages: state |> sent_conversation(tools, ctx) |> with_turn_context(state.turn_context),
      system: system_prompt(state, definition),
      system_tail: if(stable?(state), do: nil, else: todo_section(state.prompt_todos)),
      cache: true,
      tools: tools,
      max_tokens: own_cap(state.config.max_tokens, definition.max_tokens),
      attribution: attribution(state),
      extra: request_extra(state)
    }
    |> aim(state, definition.model)
    |> chosen(state, definition.model)
  end

  # The session's own effort and temperature, over what `aim/3` took from the model's entry,
  # held to the same ceiling. The summariser does not come through here.
  defp chosen(request, %State{effort: nil, temperature: nil}, _model), do: request

  defp chosen(%Request{} = request, %State{config: config} = state, model) do
    in_force = Config.effort_in_force(config, model, state.effort)
    warm = Config.takes_temperature?(config, model, in_force.value)

    %{
      request
      | reasoning_effort: in_force.value,
        effort_from: in_force.source,
        effort_asked: in_force.asked,
        temperature: if(warm != false, do: state.temperature)
    }
  end

  defp chosen_effort(state), do: %{effort: state.effort, temperature: state.temperature}

  # An agent's own `max_tokens` lowers the session's (a profile's on a pod, the setting on a
  # machine) and never raises it: what an administrator or a person allowed holds.
  defp own_cap(session, nil), do: session
  defp own_cap(session, agent), do: min(session, agent)

  # The conversation, but for a large tool result behind the boundary, the last
  # compaction's or a refused prompt's: that goes as a stub naming the `read_output` call
  # that returns it, when this turn offers the call. The conversation and the log keep the
  # result whole.
  defp sent_conversation(state, tools, ctx) do
    if Enum.any?(tools, &(&1.name == ReadOutput.name())),
      do: Output.stub_behind(state.conversation, state.compacted_through, ctx),
      else: state.conversation
  end

  # Where the request goes. A model spelled `<provider>/<model>` names a provider of its
  # own — its URL, its key, its auth scheme, the wire id it renamed the model to, possibly
  # an output cap smaller than the session's and how hard it should think — and the
  # adapter for it; a bare id goes to the session's provider with the session's key. The
  # catalog may say which form the model takes thinking in. Wherever it goes, it names
  # Troupe and the session's client unless the config says not to. An organisation's
  # enforced `max_tokens` holds every call, the summariser's own included, and goes with
  # it as the ceiling an adapter's raise for thinking stops at.
  defp aim(%Request{} = request, %State{config: config} = state, model) do
    target = Config.target(config, model)
    ceiling = output_ceiling(config)
    in_force = Config.effort_in_force(config, model, nil)

    %{
      request
      | model: target.model,
        base_url: target.base_url,
        api_key: target.api_key,
        auth: target.auth,
        max_tokens:
          Enum.min(Enum.reject([request.max_tokens, target.max_output, ceiling], &is_nil/1)),
        ceiling: ceiling,
        reasoning_effort: in_force.value,
        effort_from: in_force.source,
        effort_asked: in_force.asked,
        thinking: Config.thinking(config, model),
        thinking_binding:
          if(config.thinking_binding in ["drop_block", "error"], do: config.thinking_binding),
        provider: adapter_for(target.provider, state),
        type: ProviderType.atom(target.provider),
        api_version: target.api_version,
        timeout_ms: config.llm_timeout_ms,
        first_byte_ms: config.llm_first_byte_ms,
        identify: config.identify != false,
        client: config.client
    }
  end

  defp output_ceiling(config) do
    case config |> Map.get(:ceilings, %{}) |> Map.get(:max_tokens) do
      %{limit: limit} -> limit
      nil -> nil
    end
  end

  # Where an organisation's enforced `max_tokens` shortened the thinking a call's effort
  # asks for, or left it none, the person is told, once a session, with the limit and where
  # it came from. Once a session and not once an agent, as an unpriced model is said: the
  # first agent whose call is held claims it for the session, and the note goes under the
  # root, whose restart claims it again from its own log.
  defp note_held(_state, %Request{ceiling: nil}), do: :ok

  defp note_held(%State{} = state, %Request{} = request) do
    with %{} = held <- Provider.thinking_held(request.provider || state.provider, request),
         true <- Log.first?(state.session_id, held_key(state)) do
      {:ok, _seq} =
        Log.append(
          state.session_id,
          Troupe.Session.root_path(),
          :config_note,
          held_note(state, request, held)
        )
    end

    :ok
  end

  defp held_key(%State{session_id: session_id}), do: {:thinking_held, session_id}
  defp effort_held_key(%State{session_id: session_id}), do: {:effort_held, session_id}

  # Where the ceiling lowers the effort a call asks for, the person is told, once a session,
  # as for the output ceiling.
  defp note_effort_held(%State{} = state, %Request{effort_asked: asked, reasoning_effort: sent} = request) do
    if Effort.higher?(asked, sent) and Log.first?(state.session_id, effort_held_key(state)) do
      {:ok, _seq} =
        Log.append(
          state.session_id,
          Troupe.Session.root_path(),
          :config_note,
          Troupe.Agent.Effort.held_note(state.config, request.model, asked, sent)
        )
    end

    :ok
  end

  defp held_note(%State{config: config}, %Request{} = request, %{asked: asked, given: given}) do
    %{limit: limit, source: source} = config.ceilings.max_tokens
    effort = "reasoning_effort #{request.reasoning_effort}"

    caps =
      "Your organisation caps a model call's output at #{thousands(limit)} tokens " <>
        "(#{Troupe.Paths.display(source)}), so reasoning is "

    said =
      if given == 0,
        do:
          caps <>
            "off for this session: #{effort} asks for #{thousands(asked)} tokens of thinking, " <>
            "and less than 1,024 is left beside the answer.",
        else:
          caps <>
            "shortened for this session: #{thousands(given)} tokens of thinking where #{effort} " <>
            "asks for #{thousands(asked)}."

    %{
      "key" => "max_tokens",
      "limit" => limit,
      "source" => source,
      "model" => request.model,
      "effort" => request.reasoning_effort,
      "thinking" => given,
      "message" => said
    }
  end

  defp thousands(n) do
    n
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
    |> String.reverse()
  end

  defp adapter_for(name, %State{provider: default}) do
    case Provider.adapter(name) do
      {:ok, adapter} -> adapter
      {:error, _reason} -> default
    end
  end

  # What the gateway records against this call. Read from the config rather than from
  # the session's own log, because a worker sets it once when the plane places the
  # session and nothing in the turn can change it.
  defp attribution(%State{} = state) do
    state.config
    |> Map.get(:attribution, %{})
    |> Map.put(:session_id, state.session_id)
    |> Map.put(:agent, Enum.join(state.agent_path, "/"))
  end

  # `:agent_path` rides along so the Fake can tell which agent is asking; real
  # adapters ignore `extra` entirely.
  defp request_extra(%State{fake: nil} = state), do: %{agent_path: state.agent_path}
  defp request_extra(%State{fake: fake} = state), do: %{fake: fake, agent_path: state.agent_path}

  # What a call's prompt was made of, in bytes, with the brief told apart from the rest.
  # Under a stable system prompt it goes with the turn, a part of the conversation, from
  # the call that put it there until a compaction rewrites the conversation: its size as it
  # was last put, where it is in the prompt, and 0 before that.
  defp prompt_bytes(state, %Request{} = request) do
    recall? = Enum.any?(request.tools, &(&1.name == "recall"))
    brief = Instructions.to_prompt(state.instructions, recall: recall?)

    nothing = Digest.tagged("")

    if stable?(state) and Map.get(state.context_sent, "instructions", nothing) == nothing,
      do: Spend.prompt_bytes(request, ""),
      else: Spend.prompt_bytes(request, brief)
  end

  # The repository's instruction files and the project brief come right after the
  # profile's own words and before the environment: what the people who work here wrote
  # for agents, and what earlier agents learned, are the first things a new one should
  # read. Both are read fresh as each turn begins, so an edit to `AGENTS.md` and a
  # `remember` made in this session reach the next turn (Decisions 706 and 798).
  #
  # The goal comes after everything that describes the agent and its surroundings and
  # before the task list: it is what the list is for, and it changes less often than the
  # list does, which keeps more of the prompt the same from one request to the next. The
  # list itself is the request's `system_tail`: still the end of the system prompt, but
  # behind the prompt cache's mark (Decision 770), and the list as the turn began, so a
  # rewrite within the turn leaves the cached conversation after it alone (Decision 792).
  #
  # With `system_prompt: stable` (issue #465's second option, Decision 815, the default
  # since Decision 863) the instruction files and the brief, the goal and the task list are
  # left out of it, so it is the same on every call of the session, and go with the turn
  # instead (`attach_turn_context/1`). `per_turn`, chosen by name, is the prompt as it was.
  defp system_prompt(state, definition) do
    stable? = stable?(state)

    [
      definition.prompt,
      unless(stable?,
        do: Instructions.to_prompt(state.instructions, recall: recall?(definition))
      ),
      environment_section(state),
      # How a result marked as outside text is read: fixed, so the prompt is the same on
      # every call whatever tools a turn offers.
      OutsideText.section(),
      skills_section(state, definition),
      unless(stable?, do: goal_section(state)),
      unless(stable?, do: configuration_section(state))
    ]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join("\n\n")
  end

  defp stable?(%State{config: config}), do: config.system_prompt == "stable"

  # The skills as the turn's first call found them (Decision 876), for the profile in force,
  # so a skill file added in the middle of a turn changes the prompt at the next one.
  defp skills_section(%State{turn_skills: %{} = held}, definition),
    do: held |> Skills.offered(definition) |> Skills.prompt_section_for()

  defp skills_section(%State{workspace: ws} = state, definition),
    do: Skills.prompt_section(state.bundle, definition, ws.root_real, trusted: ws.trusted?)

  # The brief names `recall` only to an agent that has it (Decision 838).
  defp recall?(%Definition{} = definition),
    do: Definition.permission(definition, "recall", :auto) != :deny

  # Issue #465's second option (Decision 815), the default (Decision 863). What the system
  # prompt would have changed by between turns goes into the conversation instead, as a
  # text block after what the turn's last user message holds — the person's input as a
  # turn begins, after a tool's results when a compaction or a goal comes in the middle
  # of one — and stays there,
  # where it was put, on every later call: a request is then the one before with
  # something added, which is what keeps a kept thinking block valid and the cached
  # conversation readable. A section goes again only when it changed since the copy the
  # conversation already carries; one that emptied says so. A compaction rewrites the
  # conversation, and they are put again after it.
  #
  # Each block put is on its call's `llm_request` (`turn_context_block`: where, the text,
  # and the digest of each section it carried) and folded back on replay (`put_context/2`),
  # so an agent restarted, or a session resumed, sends the prefix it sent before (Decision
  # 863).
  @nothing_sent Digest.tagged("")

  defp attach_turn_context(%State{} = state) do
    if stable?(state),
      do: attach_changed(state, last_user_index(state.conversation)),
      else: {state, nil}
  end

  defp attach_changed(state, nil), do: {state, nil}

  defp attach_changed(state, index) do
    changed =
      Enum.reject(turn_sections(state), fn {name, text} ->
        Map.get(state.context_sent, name, @nothing_sent) == section_digest(text)
      end)

    case changed do
      [] ->
        {state, nil}

      changed ->
        put = %{
          "at" => index,
          "text" => render_turn_context(changed),
          "sent" => Map.new(changed, fn {name, text} -> {name, section_digest(text)} end)
        }

        {put_context(state, put), {Enum.map(changed, &elem(&1, 0)), put}}
    end
  end

  # A block put after what the message at `at` holds, after any put there before; the
  # same live and on replay.
  defp put_context(state, %{"at" => at, "text" => text, "sent" => sent}) do
    %{
      state
      | turn_context: Map.update(state.turn_context, at, text, &(&1 <> "\n\n" <> text)),
        context_sent: Map.merge(state.context_sent, sent)
    }
  end

  defp section_digest(text),
    do: Digest.tagged(text)

  defp turn_sections(state) do
    [
      {"instructions",
       Instructions.to_prompt(state.instructions, recall: recall?(effective_definition(state)))},
      {"goal", goal_section(state)},
      {"task_list", todo_section(state.prompt_todos)},
      {"configuration", configuration_section(state)}
    ]
  end

  # The root is told when the session's configuration moved to another bundle version,
  # once, as the other sections are: by the pin it started with, when this start is the
  # move (its `config_upgraded` is written after the tree is up), or by the last
  # `config_upgraded` folded. A session that never moved sends nothing.
  defp configuration_section(%State{agent_path: ["root"]} = state) do
    lines =
      Enum.reject(
        [
          bundle_line(configuration_moved(state)),
          repositories_lines(state.repositories),
          sensitive_line(state)
        ],
        &(&1 == "")
      )

    if lines == [], do: "", else: "<configuration>\n" <> Enum.join(lines, "\n") <> "\n</configuration>"
  end

  defp configuration_section(_state), do: ""

  defp bundle_line(%{"from" => from, "to" => to} = moved) when not is_nil(to),
    do:
      "Your configuration moved from v#{from} to v#{to} (#{why_moved(moved)}); " <>
        "tools, skills and servers are the new version's."

  defp bundle_line(_moved), do: ""

  # A sensitive session (#1239): since when, by what, and what its profile refuses in one,
  # said from the first turn after the mark, which changes the section, and kept after.
  defp sensitive_line(%State{session_id: session_id, config: config}) do
    case Sensitive.mark_of(session_id) do
      nil ->
        ""

      mark ->
        deny = for rule <- List.wrap(config.sensitive && config.sensitive.deny), do: rule.text
        # A pod's rules are its profile's; this computer's, the organisation's and the user's.
        whose = if config.sensitive && config.sensitive.profile, do: "its profile", else: "this computer's configuration"

        refused =
          if deny == [],
            do: "#{String.capitalize(whose)} refuses nothing more in a sensitive session.",
            else:
              "In a sensitive session #{whose} refuses #{Words.and_list(deny)}: a call to one " <>
                "is refused and does not run, so say what is left undone instead of looking for " <>
                "another way to do it."

        "This session is sensitive since #{Result.since(mark, :dated)}, and nothing clears " <>
          "that: what it read must not leave it. " <> refused
    end
  end

  # What the session holds on GitHub, each repository where its clone is, and what moved
  # last: said when it changes, as the rest of the section is.
  defp repositories_lines(nil), do: ""

  defp repositories_lines(%{"repositories" => held} = said) do
    moved = repository_moved(said)

    case held do
      [] ->
        moved <> "This session holds no GitHub repository now."

      held ->
        each = Enum.map_join(held, "\n", &held_line/1)

        moved <>
          "The GitHub repositories this session holds, each a clone in the workspace:\n" <>
          each <>
          "\ngit_push, pr_open, pr_comment and pr_checks act on one of them: name it as " <>
          "repository where there is more than one."
    end
  end

  defp held_line(entry) do
    branch = if entry["ref"], do: ", branch #{entry["ref"]}", else: ", its default branch"
    "- #{entry["repository"]}: #{where(entry["path"])}" <> branch
  end

  defp where(path) when path in [nil, "."], do: "at the workspace's root"
  defp where(path), do: "in #{path}/"

  defp repository_moved(%{"action" => "attached", "repository" => name} = said),
    do: "#{name} was attached#{moved_by(said)}. "

  defp repository_moved(%{"action" => "detached", "repository" => name} = said),
    do: "#{name} was taken off#{moved_by(said)}; its directory is gone. "

  defp repository_moved(%{"action" => "failed", "repository" => name, "reason" => reason}),
    do: "#{name} could not be cloned (#{reason}). "

  defp repository_moved(_said), do: ""

  defp moved_by(%{"by_name" => name}) when is_binary(name) and name != "", do: " by #{name}"
  defp moved_by(_said), do: ""

  defp repositories_said(data) do
    data
    |> Map.take(["action", "repository", "reason", "by_name", "repositories"])
    |> Map.update("repositories", [], &(&1 || []))
  end

  defp configuration_moved(%State{bundle: %{upgraded_from: from} = bundle})
       when not is_nil(from) do
    %{
      "from" => from,
      "to" => bundle.version,
      "reason" => Map.get(bundle, :upgrade_reason),
      "by_name" => Map.get(bundle, :upgraded_by_name)
    }
  end

  defp configuration_moved(state), do: state.configuration

  defp why_moved(%{"reason" => "raised", "by_name" => name}) when is_binary(name) and name != "",
    do: "raised by #{name}"

  defp why_moved(%{"reason" => "raised"}), do: "raised by the session's owner"
  defp why_moved(%{"from" => from}), do: "v#{from} was retired"

  defp render_turn_context(sections) do
    body =
      Enum.map_join(sections, "\n\n", fn
        {"instructions", ""} -> "# Instruction files\nNone apply now."
        {"goal", ""} -> "<goal>\nNo goal is set now.\n</goal>"
        {"task_list", ""} -> "<task_list>\nThe task list is empty now.\n</task_list>"
        {_name, text} -> text
      end)

    """
    <turn_context>
    Part of your instructions, sent with the turn rather than in the system prompt. Each \
    section here stands until a later turn_context has a section of the same kind.

    #{body}
    </turn_context>\
    """
  end

  defp last_user_index(conversation) do
    conversation
    |> Enum.with_index()
    |> Enum.filter(fn {message, _index} -> message.role == :user end)
    |> List.last()
    |> case do
      nil -> nil
      {_message, index} -> index
    end
  end

  defp with_turn_context(messages, contexts) when map_size(contexts) == 0, do: messages

  defp with_turn_context(messages, contexts) do
    messages
    |> Enum.with_index()
    |> Enum.map(fn {message, index} ->
      case Map.fetch(contexts, index) do
        {:ok, text} -> %{message | content: message.content ++ [%Text{text: text}]}
        :error -> message
      end
    end)
  end

  # Read from disk as a turn begins, so an edit takes effect on the next one, and held for
  # the rest of the turn, so the system prompt in front of the cached conversation is the
  # same on every call of it (Decision 798, as 792 holds the task list). The directories
  # read are the workspace's and those of the files the conversation worked on. The
  # digest is the cache: an `instructions_loaded` event is written when what reached the
  # prompt changed since this agent's last turn, and never when it did not, so the log
  # says which files each turn was read from without saying so every turn.
  #
  # A root whose session its client put under Local only says so once, in the next
  # `instructions_loaded`, written for it even where nothing read changed.
  defp load_instructions(%State{instructions: %{}, instructions_due: false} = state), do: state

  defp load_instructions(%State{} = state) do
    focus = Instructions.focus(state.conversation)
    {base, base_text} = Instructions.Harness.base(state.config, state.bundle)
    loaded = Instructions.load(state.workspace.root_real, state.config, focus, harness: harness(state, base_text))
    local_only? = state.agent_path == ["root"] and Troupe.LocalOnly.session?(state.session_id)
    say_local_only? = local_only? and not state.local_only_said

    if state.instructions == nil or loaded.digest != state.instructions.digest or say_local_only? do
      provenance = loaded |> Instructions.provenance() |> Map.put("base", Atom.to_string(base))
      provenance = if say_local_only?, do: Map.put(provenance, "local_only", Troupe.LocalOnly.line()), else: provenance
      log(state, :instructions_loaded, provenance)
    end

    %{state | instructions: loaded, instructions_due: false, local_only_said: local_only?}
  end

  defp instructions_due(%State{} = state), do: %{state | instructions_due: true}

  # Troupe's word to every agent (`Instructions.Harness`): the base, and for the main agent
  # also what is open for a file in this session, the tools this turn offers it that store
  # files, whether an artifact can be published from here, and where the workspace is. A
  # subagent's brief says where its work goes, so it has the base without them.
  defp harness(%State{agent_path: ["root"]} = state, base) do
    tools = Tools.available(effective_definition(state), base_ctx(state, ""))

    artifact =
      if Enum.any?(tools, &(Troupe.Tool.name(&1) == "publish_artifact")),
        do: Troupe.Artifacts.ready(state.session_id),
        else: :none

    where =
      case Troupe.Session.resolved(state.session_id) do
        %{kind: :team} -> :pod
        _local -> :local
      end

    open = %{
      file_tools: Instructions.Harness.file_tools(tools),
      # A store's server still starting is said, not waited for: its tools join at the
      # next turn, and this one is not held up for it.
      starting: SessionMCP.starting_stores(state.session_id),
      artifact: artifact,
      where: where,
      reruns: state.reruns
    }

    %{text: Instructions.Harness.text(base, open), open: Instructions.Harness.json(open)}
  end

  defp harness(_child, base), do: %{text: Instructions.Harness.text(base, nil), open: nil}

  # The organisation's memory a save on the plane gave the session since this agent's
  # configuration was resolved (`Troupe.Session.PlaneMemory`), taken as a turn begins and
  # never during one, said in the log with the versions from and to, and read into the
  # instructions this turn. The same versions again change nothing and say nothing.
  #
  # The root's turn first asks, where the host can (a pod asks the plane), whether what the
  # session holds is in force, so a push lost since the last turn is not this turn's memory;
  # and keeps what the turn then reads, which the host tells the plane.
  defp take_memory(%State{} = state) do
    root? = state.agent_path == ["root"]
    if root?, do: :ok = Troupe.Session.PlaneMemory.before_turn(state.session_id, state.config.plane_memory)

    state =
      with %{documents: documents} <- Troupe.Session.PlaneMemory.given(state.session_id),
           [_ | _] = changes <- Troupe.PlaneMemory.changes(state.config.plane_memory, documents) do
        # A profile that came to extend another, or none, says so: the documents moved
        # because the chain they are read along did.
        chain = Troupe.PlaneMemory.chain_change(state.config.plane_memory, documents)

        log(
          state,
          :memory_changed,
          %{"changes" => changes, "message" => Troupe.PlaneMemory.change_line(changes, chain)}
          |> then(&if(chain, do: Map.put(&1, "chain", chain), else: &1))
        )

        instructions_due(%{state | config: %{state.config | plane_memory: documents}})
      else
        _same -> state
      end

    if root?, do: :ok = Troupe.Session.PlaneMemory.read(state.session_id, state.config.plane_memory)
    if root?, do: take_reruns(state), else: state
  end

  # A trigger the owner turned on from a proposal since the last turn: the root's
  # instructions say so from this turn, so it does not offer in prose what already reruns.
  defp take_reruns(%State{} = state) do
    case Proposals.reruns(state.session_id) do
      same when same == state.reruns -> state
      reruns -> instructions_due(%{state | reruns: reruns})
    end
  end

  defp environment_section(state) do
    """
    <environment>
    Workspace root: #{state.workspace.root_real}
    Platform: #{platform_name()}
    Agent: #{State.label(state)} (depth #{State.depth(state)} of #{state.config.max_depth})
    </environment>
    """
    |> String.trim()
  end

  defp platform_name do
    case :os.type() do
      {:unix, :darwin} -> "macOS"
      {:win32, _} -> "Windows"
      _ -> "Linux"
    end
  end

  # Every turn, not only the one after it was set: a goal is what the whole session is
  # working towards, and it stays until a person clears or replaces it.
  defp goal_section(%State{goal: nil}), do: ""

  defp goal_section(%State{goal: goal}) do
    """
    <goal>
    The goal the person set for this session. Keep working towards it across turns; it
    stays until they clear or replace it.

    #{goal}
    </goal>
    """
    |> String.trim()
  end

  # The list the turn began with (Decision 792). A `todo_write` since then says the whole
  # list in its result, and the line in front of the items says that one is the list now.
  defp todo_section([]), do: ""

  defp todo_section(todos) do
    """
    <task_list>
    Your task list when this turn began. If you have called todo_write since, its latest \
    result is the list now.
    #{Todo.render(todos)}
    </task_list>\
    """
  end

  defp show_todos(%State{} = state), do: %{state | prompt_todos: state.todos}

  # What became of the thinking the call handed back, when anything did (issue #465,
  # Decision 815): refused as bound to another conversation and the call sent again
  # without it (Decision 805), or the blocks Anthropic's thinking-binding beta dropped;
  # and what the API's header said of why, in its own words (issue #591, Decision 863).
  defp put_thinking_kept(data, %Response{} = response) do
    data
    |> then(&if response.thinking_resent, do: Map.put(&1, "thinking_resent", true), else: &1)
    |> then(fn data ->
      if response.thinking_dropped > 0,
        do: Map.put(data, "thinking_dropped", response.thinking_dropped),
        else: data
    end)
    |> then(fn data ->
      if is_binary(response.prefix_mismatch),
        do: Map.put(data, "prefix_mismatch", response.prefix_mismatch),
        else: data
    end)
  end

  # A call refused for thinking bound to another conversation and sent again without it, or
  # one whose thinking the binding beta dropped, says that the blocks it carried were made
  # before the prompt in front of them changed. Kept, they meet the same refusal on every
  # later call until a compaction. So the conversation lets them go, at that call and only
  # then: every block of Anthropic's it carried where the call was sent again with none,
  # the last `dropped` where the beta dropped those (a dropped block takes every one after
  # it with it). What is left is a leading run taken out, which the API accepts, and the
  # blocks made since, under the prompt as it is now. The log keeps what the call said, so
  # a resumed session lets the same blocks go when it folds the call.
  defp let_thinking_go(conversation, %{"thinking_resent" => true}),
    do: Enum.map(conversation, &without_thinking/1)

  defp let_thinking_go(conversation, %{"thinking_dropped" => dropped})
       when is_integer(dropped) and dropped > 0 do
    conversation
    |> Enum.reverse()
    |> Enum.map_reduce(dropped, &without_last_thinking/2)
    |> elem(0)
    |> Enum.reverse()
  end

  defp let_thinking_go(conversation, _data), do: conversation

  defp without_last_thinking(%Message{role: :assistant, content: blocks} = message, left)
       when left > 0 do
    {kept, left} =
      blocks
      |> Enum.reverse()
      |> Enum.flat_map_reduce(left, fn
        %Reasoning{provider: :anthropic}, n when n > 0 -> {[], n - 1}
        block, n -> {[block], n}
      end)

    # A message that was nothing but thinking is left as it was rather than sent empty.
    if kept == [], do: {message, left}, else: {%{message | content: Enum.reverse(kept)}, left}
  end

  defp without_last_thinking(message, left), do: {message, left}

  defp record_response(state, %Response{} = response) do
    message = Response.to_message(response)
    gateway = gateway_json(response.gateway, state, response)

    data =
      %{
        "message" => Message.to_json(message),
        "usage" => Usage.to_json(response.usage),
        "stop_reason" => Atom.to_string(response.stop_reason),
        "model" => response.model || state.llm_model,
        "gateway" => gateway
      }
      |> put_thinking_kept(response)

    log(state, :llm_response, data)

    state = state |> count_call(response.usage, gateway) |> compaction_relief(response.usage)

    # The call is one of the budget's turns; the prompt's whole length, cached or not, is
    # what compaction and the context gauge read (Decision 657).
    %{
      state
      | conversation: let_thinking_go(state.conversation, data) ++ [message],
        budget: Budget.charge_turn(state.budget),
        last_input_tokens: Usage.total_input(response.usage),
        overflow_retried: false,
        overflow_left_out: false
    }
    |> warn_headroom()
    |> context_status()
  end

  # How full the root's window is, for a client's gauge: the window compaction plans
  # against where the model's is known (declared, or the provider's catalog), `nil` where
  # only the fallback is, and the prompt's whole length on the last call. Ephemeral: it is
  # derived from the log's `llm_response` and the configuration, so a replay loses nothing.
  defp context_status(%State{agent_path: ["root"]} = state) do
    model = state.definition.model || state.config.model

    publish(state, %{
      type: :context_status,
      data: %{
        "window_tokens" => Config.known_window(state.config, model),
        "used_tokens" => state.last_input_tokens
      }
    })

    %{state | context_model: model}
  end

  defp context_status(state), do: state

  # Before the call of a turn on a model the root has not yet said the window of: the
  # first turn of this process, or one after the model changed.
  defp announce_context(%State{agent_path: ["root"]} = state) do
    if state.context_model == (state.definition.model || state.config.model),
      do: state,
      else: context_status(state)
  end

  defp announce_context(state), do: state

  # A model call, wherever spend is added up: the listing, the budget, which is charged
  # what was billed, and the turn's spend. The summariser's call is counted here too,
  # since it is billed like any other.
  defp count_call(state, %Usage{} = usage, gateway) do
    cost = gateway && gateway["cost_micros"]

    # The same numbers the log just took, added to what a listing reports. The index has
    # carried `tokens` and `cost` from the start and only `pin_session/2` ever wrote to
    # it, so every session showed 0 tokens and $0.00 for as long as it ran.
    Index.observe(state.session_id, usage.input_tokens + usage.output_tokens, cost)

    %{
      state
      | budget: Budget.charge_usage(state.budget, usage),
        turn: Spend.call(state.turn, usage, cost)
    }
  end

  # One `budget_warning` per dimension that has crossed `budget_warn_at`, so a person
  # hears that a limit is near before it stops the agent — and hears it once. Durable:
  # an ephemeral may be dropped under load, and a warning that may not arrive is not one.
  defp warn_headroom(%State{config: %{full_send: true}} = state), do: state

  defp warn_headroom(%State{} = state) do
    headroom = headroom(state)

    headroom
    |> Headroom.crossed(state.config.budget_warn_at, state.headroom_warned)
    |> Enum.reduce(state, fn {dim, entry}, acc ->
      log(acc, :budget_warning, %{
        "dimension" => to_string(dim),
        "used" => entry.used,
        "limit" => entry.limit,
        "fraction" => Float.round(entry.fraction, 3),
        "detail" => Headroom.describe(dim, entry)
      })

      %{acc | headroom_warned: MapSet.put(acc.headroom_warned, dim)}
    end)
  end

  defp headroom(%State{} = state) do
    window = Config.context_window(state.config, state.definition.model || state.config.model)
    Headroom.of(state.budget, state.last_input_tokens, window)
  end

  # What the gateway said about the call it just billed, or nothing. Written as a nested
  # object rather than two flat keys so that a reader can tell "the gateway said nothing"
  # from "the gateway said this call was free", which are different facts and reconcile
  # differently. Keys the gateway did not answer are left out rather than sent as null.
  defp gateway_json(%Gateway{} = gateway, state, response, addressed \\ nil) do
    ours = is_nil(gateway.cost_micros) and priced_here(state, response, addressed)

    %{
      "request_id" => gateway.request_id,
      "cost_micros" => gateway.cost_micros || ours || nil,
      "priced_locally" => (is_integer(ours) and true) || nil
    }
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
    |> case do
      empty when map_size(empty) == 0 -> nil
      json -> json
    end
  end

  # What this call cost, worked out from the catalog or `models.prices`, when the gateway
  # did not say.
  #
  # A streamed response cannot carry a cost header: the headers are sent before a token
  # is generated, so LiteLLM's `x-litellm-response-cost` is simply absent and its
  # breakdown headers all read `0.0` (`docs/AUDIT.md` §3.17, which assumed otherwise).
  # Streaming is how the harness talks to a model, so on a gateway that prices this way
  # every session's cost was zero.
  #
  # `priced_locally` marks the difference for whoever reconciles later: the gateway's own
  # number, when there is one, still wins, then the catalog's price, then a configured
  # one (Decision 689). A model with none of the three is still nothing rather than a
  # guess, and is said out loud once a session.
  defp priced_here(%State{} = state, %Response{} = response, addressed) do
    names = priced_as(state, response, addressed)

    case Config.price(state.config, names) do
      {%Catalog{} = entry, _source} -> round(Catalog.cost(entry, Map.from_struct(response.usage)) * 1_000_000)
      nil -> unpriced(state, List.first(names))
    end
  end

  # Every name the model goes by, the one the agent addressed it with first: that is how
  # the catalog is keyed and how a person writes it in `models.prices`, while the wire id
  # and the one the provider answered as may be a gateway's renaming of it. The summariser
  # addresses the cheap model rather than the agent's.
  defp priced_as(%State{} = state, %Response{} = response, addressed) do
    model = addressed || effective_definition(state).model || state.config.model
    names = [Config.resolve_model(state.config, model), state.llm_model, response.model]
    Enum.uniq(Enum.filter(names, &is_binary/1))
  end

  # A call nobody priced counts as free wherever spend is added up — a team's budget on
  # the plane among them — so a model with no price anywhere is said once a session, to
  # the log and as telemetry, rather than left to look free. Once a session and not once
  # an agent: the first agent to call it claims it for the session, and the others find it
  # claimed, a subagent that has since stopped among them (Decision 693).
  defp unpriced(%State{} = state, model) do
    if Log.first?(state.session_id, {:unpriced, state.session_id, model}) do
      Logger.warning(
        "troupe: #{model} has no price, so its calls count as free in session #{state.session_id}: " <>
          "the gateway did not say what they cost, and neither the catalog nor models.prices prices it. " <>
          "Set models.prices for it (on the platform, the profile's llm.prices)"
      )

      :telemetry.execute([:troupe, :llm, :unpriced], %{count: 1}, %{
        session_id: state.session_id,
        agent_path: state.agent_path,
        model: model
      })
    end

    nil
  end

  # A turn that produced no tool calls ends the turn. A subagent that answered without
  # calling `finish` is treated as having finished: its parent is waiting, and losing
  # the answer to a missing tool call would be the worst possible outcome.
  # What a reply *is*, before what it says (Decision 659). A refusal ends the agent as
  # refused rather than as finished; a reply the output cap cut must never end a turn
  # silently; a reply with neither text nor a tool call is not "finished with nothing";
  # and only then the two ordinary cases.
  defp handle_response(state, %Response{stop_reason: :refusal} = response) do
    finish_short(state, :refused, refusal_summary(response))
  end

  defp handle_response(state, %Response{stop_reason: :max_tokens} = response) do
    truncated(state, response)
  end

  # Whitespace is not text: a reply of "\n\n" is as empty as one of nothing, and handed
  # to a parent as a summary it said nothing.
  defp handle_response(state, %Response{} = response) do
    case Response.tool_uses(response) do
      [] ->
        case emptyable(Message.text(Response.to_message(response))) do
          nil -> empty_reply(state)
          text -> finish_turn(%{state | truncation_retried: false}, text)
        end

      tool_uses ->
        dispatch_tools(%{state | truncation_retried: false}, tool_uses)
    end
  end

  # Both name the cap the call asked for, so the next attempt can be sized to fit it.
  defp truncated_note(state),
    do:
      "Your previous reply was cut off because it reached #{cap_words(state)}. " <>
        "Answer again in smaller steps: make one tool call at a time, and keep text short."

  defp truncated_call(state),
    do:
      "This tool call was cut off mid-argument because the reply reached #{cap_words(state)}, " <>
        "so its input could not be parsed and it was not run. Re-issue it on its own, with a " <>
        "shorter argument."

  defp cap_words(%State{output_cap: cap}) when is_integer(cap),
    do: "the output cap of #{thousands(cap)} tokens"

  defp cap_words(_state), do: "the output token cap"

  # A document too long for one reply is not shorter when it is asked again: it goes in
  # parts, the start shown and the rest added with `patch`, each part a reply of its own.
  @truncated_document " A document too long for one reply goes in parts: show its start, then " <>
                        "add the rest with patch and no old_string, one part a call."

  @empty_note "Your previous reply contained no text and no tool call, so there was nothing to " <>
                "act on. Continue the task: make a tool call, or call `finish` with a summary of " <>
                "what you did."

  @empty_summary "The model ended its turn with no text and no tool call, twice in a row " <>
                   "(reasoning only, or nothing at all). Nothing was finished."

  # `stop_reason: :max_tokens` was parsed, logged and read by nothing, so a reply the
  # provider cut in half became a finished turn — with half a sentence, or with nothing
  # at all when thinking ate the whole allowance. With tool calls in the reply the turn
  # goes on: every `tool_use` still owes a `tool_result`, and a call whose arguments did
  # not survive is answered by `dispatch_tool/2` with an error naming the cause rather
  # than run on a fragment of JSON. With no tool call there is nothing to carry the turn,
  # so the model is told what happened and asked again — once, and then the agent ends
  # visibly rather than claiming it finished.
  defp truncated(state, %Response{} = response) do
    case Response.tool_uses(response) do
      [] when state.truncation_retried ->
        log(state, :truncated, %{"reason" => "max_tokens", "final" => true})
        text = Message.text(Response.to_message(response))
        finish_short(state, :output_truncated, truncation_summary(text))

      [] ->
        note = truncated_note(state)
        log(state, :truncated, %{"reason" => "max_tokens", "note" => note})
        nudge(state, note)

      tool_uses ->
        log(state, :truncated, %{"reason" => "max_tokens", "calls" => length(tool_uses)})
        dispatch_tools(%{state | truncation_retried: false}, tool_uses)
    end
  end

  # A reply with `stop_reason: :end_turn` but neither text nor a tool call — typically a
  # reasoning model that spent its whole allowance thinking and then declared itself
  # done. `Message.text/1` drops reasoning, so this is the "nothing to carry the turn"
  # case above minus the stop reason, and it gets the same recovery: once.
  defp empty_reply(%State{truncation_retried: true} = state) do
    log(state, :truncated, %{"reason" => "empty", "final" => true})
    finish_short(state, :empty_reply, @empty_summary)
  end

  defp empty_reply(state) do
    log(state, :truncated, %{"reason" => "empty", "note" => @empty_note})
    nudge(state, @empty_note)
  end

  # The note is a user message so the model reads it and so a replay rebuilds it: the
  # log carries it as `user_input` from the harness, which is what it is.
  defp nudge(state, note) do
    log(state, :user_input, %{"source" => "harness", "text" => note})

    %{state | conversation: state.conversation ++ [Message.user(note)], truncation_retried: true}
    |> continue_after_results()
  end

  defp truncation_summary(""),
    do:
      "The model hit its output token cap before writing anything (thinking used the whole " <>
        "allowance). Raise max_output for this model, or lower its reasoning effort."

  defp truncation_summary(text),
    do: "The reply was cut off at the output token cap and did not recover:\n\n" <> text

  defp refusal_summary(%Response{} = response) do
    case Message.text(Response.to_message(response)) do
      "" -> "The model refused to answer."
      text -> "The model refused to answer: " <> text
    end
  end

  # A stop that was not the agent's choice ends it under its own reason, and a parent
  # hears what there was — labelled partial, so it can act on it and see that it is
  # partial — rather than nothing.
  defp finish_short(state, reason, summary) do
    enter_done(
      state,
      reason,
      %{"summary" => summary},
      {:partial, summary, state.turn}
    )
  end

  # The prompt no longer fits. The conversation is not lost — it is all in the log — but
  # the only recovery a client could offer was more input, which rebuilds the same
  # oversized prompt and fails identically. So compact once and send the turn again. What
  # a compaction keeps is the last few messages whole, and a turn that fetched a lot has
  # its own calls and results there, which may not fit on their own: then send it once
  # more with every large tool result left for `read_output`, the turn's own that the model
  # has not read yet included, which costs no model call. A conversation too short to
  # compact goes straight to that. Only if the prompt still does not fit, or there is
  # nothing left to do, does the turn fail, with a line that says what to do rather than
  # the provider's raw 400; the guards go with the turn.
  # `call` is what the refused call was, so a failed turn's `llm_error` names it.
  defp context_overflow(state, {:context_overflow, _detail} = overflow, call) do
    {_keep, drop} = split_for_compaction(state.conversation)
    described = Provider.describe_error(overflow)

    cond do
      state.overflow_left_out ->
        overflow_failed(state, described <> still_too_long(state), call)

      (state.overflow_retried or drop == []) and leaves_more_out?(state) ->
        start_turn(%{
          state
          | overflow_retried: true,
            overflow_left_out: true,
            compacted_through: length(state.conversation)
        })

      state.overflow_retried ->
        overflow_failed(state, described <> still_too_long(state), call)

      drop == [] ->
        overflow_failed(state, described <> " — too few messages to compact; start a new session", call)

      true ->
        enter_compaction(%{state | overflow_retried: true, compact_reason: "context_overflow"}, :thinking)
    end
  end

  defp overflow_failed(state, message, call),
    do: llm_failed(%{state | overflow_retried: false, overflow_left_out: false}, message, nil, call)

  # Whether sending every large result as a stub would change the prompt: the agent is
  # offered `read_output`, without which a stub is a result lost, and some result not
  # behind yet is over the size a stub is for.
  defp leaves_more_out?(state) do
    ctx = base_ctx(state, "")
    tools = Tools.specs(effective_definition(state), ctx)

    Enum.any?(tools, &(&1.name == ReadOutput.name())) and
      Output.stubs_any?(Enum.drop(state.conversation, state.compacted_through))
  end

  # What is too large once nothing more can be left out: the turn's own tool results when
  # they are what the conversation ends with, which only fetching less makes smaller.
  defp still_too_long(%State{conversation: conversation}) do
    if match?(%Message{}, List.last(conversation)) and tool_results?(List.last(conversation)),
      do:
        " — this turn's own tool results do not fit the model's context window, even after " <>
          "compacting; fetch less per call (fewer records, a narrower query), or start a new session",
      else:
        " — the latest message does not fit the model's context window, even after compacting; " <>
          "send less at once, or start a new session"
  end

  # A subagent ends `llm_error` and hands its parent what it has: resting, as a root does,
  # waits for a person to say try again, and nobody talks to a subagent but its parent,
  # which was left waiting on the delegation for ever.
  #
  # A call the agent gave up on goes with the error as `stopped`, what that call had
  # reported. `call` is what the failed call was, for its gateway's operator to find it by
  # (`failed_call/2`), empty where the error is not one call's.
  defp llm_failed(state, message, stopped, call) do
    if State.subagent?(state) do
      log(state, :llm_error, %{"reason" => message} |> Map.merge(call) |> put_stopped(stopped))
      finish_short(state, :llm_error, failed_summary(state, message))
    else
      # The failure goes into the conversation so the next turn can react to it, rather
      # than vanishing into a log the model cannot read, and into the log with the error,
      # so the conversation a restart rebuilds has it too. Not a `user_input` from the
      # harness: a client reads one of those as the turn going on, and this one ends it.
      note = "The previous model request failed: #{message}. Try a different approach."

      log(
        state,
        :llm_error,
        %{"reason" => message, "note" => note} |> Map.merge(call) |> put_stopped(stopped)
      )

      to_idle_or_done(%{state | conversation: state.conversation ++ [Message.user(note)]})
    end
  end

  defp failed_summary(state, message) do
    case last_assistant_text(state) do
      "" ->
        "The delegated agent's model request failed (#{message}) before it reported anything."

      text ->
        "[cut short: the delegated agent's model request failed (#{message}), so this may " <>
          "be incomplete]\n\n" <> text
    end
  end

  defp finish_turn(state, text) do
    brief_checked(state)

    cond do
      # A subagent with a child of its own still in the background, or its end not yet read,
      # waits for it rather than finishing (Decision 853): it rests as a root does, and the
      # end is its next turn.
      State.subagent?(state) and (state.background != %{} or state.child_reports != []) ->
        wait_for_children(state)

      # A subagent that answered without `finish` is reported in the same parts, what changed
      # counted all the same and the rest said to be unsaid (Decision 847).
      State.subagent?(state) ->
        report_and_finish(state, Finish.unreported(text))

      needs_compaction?(state) ->
        enter_compaction(state, :idle)

      true ->
        to_idle_or_done(state)
    end
  end

  # A librarian's run checks the brief against the repository whether or not it rewrites
  # any of it, so one that ends as it meant to, by answering or with `finish`, stamps the
  # brief. Otherwise a brief it found nothing to change in would stay stale, and every new
  # session would start another librarian on it (Decision 696).
  defp brief_checked(%State{definition: %Definition{name: "librarian"}} = state),
    do: Memory.checked(state.workspace.root_real)

  defp brief_checked(_state), do: :ok

  # And a librarian given something to do is trying the brief, recorded before it asks a
  # model anything: a run that then fails, is cancelled, or ends with nothing to stamp
  # holds off the next automatic refresh instead of being tried in every new session
  # (Decision 713).
  defp brief_attempted(%State{definition: %Definition{name: "librarian"}} = state),
    do: Memory.attempted(state.workspace.root_real, state.config.state_dir)

  defp brief_attempted(_state), do: :ok

  # Resting is free: the budget is a question about the *next* model call, asked when that
  # call is about to be made (Decision 660), so an agent whose turn ended with the budget
  # spent rests idle and asks when it is next given something to do. Where the budget is
  # a contract rather than a question it stops here, as it always did.
  defp to_idle_or_done(%State{config: %{budget_asks: false}} = state) do
    case Budget.check(state.budget) do
      {:exhausted, limit} -> enter_done(state, :budget_exhausted, limit_data(state, limit))
      :ok -> rest(state)
    end
  end

  defp to_idle_or_done(state), do: rest(state)

  # The end of a turn is written down as well as announced. `agent_state` is ephemeral and
  # may be dropped, and a client that attached after the turn ended — `troupe run
  # --headless`, whose session starts working before anything has subscribed — still has
  # to be able to tell that the agent is waiting for input (issue #127). A `reason` says the
  # harness ended the turn rather than the model (Decision 687), and `turn` what the turn
  # cost (Decision 769).
  #
  # A run that ends with a background child's end held takes it as its next turn (Decision
  # 853), unless the harness ended it: then it waits for the next input, as after a cancel.
  defp rest(state, reason \\ nil) do
    state = reclaim_run_grant(%{clock_off(state) | turn_mode: nil})
    data = if(reason, do: %{"reason" => reason}, else: %{})
    log(state, :turn_ended, Map.put(data, "turn", Spend.to_json(state.turn)))
    state = let_go(%{state | turn: %Spend{}})
    publish_state(state, :idle)
    if state.child_reports != [] and reason == nil, do: send(self(), :child_reports)
    {:next_state, :idle, state}
  end

  # A subagent waiting on a child of its own in the background (Decision 853) rests without
  # ending its task: what it has spent so far is charged to its parent with its finish, so its
  # `turn_ended` says `waiting` and carries no `turn`, and the sum goes on, folded as it was.
  defp wait_for_children(state) do
    log(state, :turn_ended, %{"reason" => "waiting"})
    state = %{clock_off(state) | turn_mode: nil}
    publish_state(state, :idle)
    if state.child_reports != [], do: send(self(), :child_reports)
    {:next_state, :idle, state}
  end

  # -- tools ------------------------------------------------------------------

  defp dispatch_tools(state, tool_uses) do
    state = %{state | pending: %{}, call_order: Enum.map(tool_uses, & &1.id)}

    state = Enum.reduce(tool_uses, state, &dispatch_tool/2)

    publish_state(state, :acting)
    maybe_next_turn(state, :thinking)
  end

  defp put_identity(data, nil), do: data

  # Both halves, always. `Principal.to_json/1` writes `subject` and `actor` even where
  # they are equal, which is what lets a reader of an old event tell "the same person"
  # from "nobody wrote the second one".
  #
  # `identity` keeps the string it has always been — whose credential goes out — and the
  # pair arrives beside it. Within a major version a field may be added and may not be
  # retyped, and a reader written against `identity` last year is a reader that must
  # still work: it would have got a map where it expected a string and had no way to say
  # so beyond crashing.
  defp put_identity(data, %Principal{} = principal) do
    data
    |> Map.put("identity", principal.subject)
    |> Map.put("principal", Principal.to_json(principal))
  end

  defp cut_call(name, state) do
    if name in [Show.name(), Patch.name()],
      do: truncated_call(state) <> @truncated_document,
      else: truncated_call(state)
  end

  # Arguments the reply's output cap cut mid-JSON. Running a tool on a
  # fragment is worse than saying so, and every `tool_use` still owes a `tool_result` or
  # the next request is refused outright — so the call is answered, not run.
  defp dispatch_tool(%ToolUse{input: %{"__malformed_arguments__" => _raw}} = tool_use, state) do
    call = %Call{id: tool_use.id, name: tool_use.name, args: %{}}
    state = %{state | pending: Map.put(state.pending, call.id, call)}
    log(state, :tool_call_started, %{"call_id" => call.id, "name" => call.name, "args" => %{}})
    send(self(), {:tool_result, call.id, Result.error(call.id, call.name, cut_call(call.name, state))})
    state
  end

  defp dispatch_tool(%ToolUse{} = tool_use, state) do
    call = %Call{id: tool_use.id, name: tool_use.name, args: normalize_args(tool_use.input)}
    state = %{state | pending: Map.put(state.pending, call.id, call)}

    definition = effective_definition(state)
    ctx = base_ctx(state, call.id)

    # `identity` only where there is a question to answer: an MCP server may act as the
    # profile's service account or as the session's owner, and a reader of this log
    # should be able to tell which without knowing what the bundle said that day.
    log(
      state,
      :tool_call_started,
      %{"call_id" => call.id, "name" => call.name, "args" => call.args}
      |> put_identity(Tools.identity_of(call.name, ctx))
    )

    case Tools.authorize(call.name, definition, ctx, call.args) do
      {:reject, result} ->
        send(self(), {:tool_result, call.id, result})
        state

      {:run, module, :inline} ->
        run_inline(state, call, module, ctx)

      {:run, module, :task} ->
        run_in_task(state, call, module, definition, ctx)
    end
  end

  defp normalize_args(input) when is_map(input), do: input
  defp normalize_args(_input), do: %{}

  # Inline tools run in this process because they are agent state transitions. They
  # must not block; `Troupe.Tool`'s docs say so and the four that exist obey it.
  defp run_inline(state, call, module, ctx) do
    result = Tools.execute(module, call.args, ctx)

    case result.meta do
      %{defer: instruction} -> defer(state, call, instruction)
      _ -> apply_inline_result(state, call, result)
    end
  end

  defp apply_inline_result(state, call, result) do
    state =
      case result.meta do
        %{updates: %{todos: todos}} ->
          log(state, :todo_updated, %{"items" => Enum.map(todos, &Todo.to_json/1)})
          %{state | todos: todos}

        _ ->
          state
      end

    send(self(), {:tool_result, call.id, %{result | meta: Map.delete(result.meta, :updates)}})
    state
  end

  defp defer(state, call, {:delegate, agent_name, brief}) do
    definition = Definitions.fetch!(state.definitions, agent_name)

    if Delegate.asks?(definition, state.config),
      do: ask_to_delegate(state, call, definition, brief),
      else: spawn_child(state, call, agent_name, brief)
  end

  defp defer(state, call, {:finish, parts}) do
    # `finish` is terminal. Its parts are stashed rather than acted on here, because
    # sibling tool calls from the same turn are still running and their results must be
    # recorded before the agent stops — and what they wrote is part of what it changed.
    send(self(), {:tool_result, call.id, Result.ok(call.id, call.name, "Finished.")})
    %{state | finish_summary: parts}
  end

  defp defer(state, call, {:stop_child, name}), do: stop_in_background(state, call, name)

  defp run_in_task(state, call, module, definition, ctx) do
    task_sup = tasks(state)

    {:ok, pid} =
      Task.Supervisor.start_child(task_sup, fn ->
        result = Tools.run_task(module, call.args, definition, ctx)
        send(ctx.agent_pid, {:tool_result, call.id, result})
      end)

    monitor = Process.monitor(pid)
    timer = Process.send_after(self(), {:tool_timeout, call.id}, tool_timeout(state))

    call = %{call | task_pid: pid, monitor: monitor, timer: timer}

    %{state | pending: Map.put(state.pending, call.id, call)}
    |> State.watch(monitor, {:tool, call.id})
  end

  defp tool_timeout(state) do
    max(state.config.shell_timeout_ms + 60_000, @default_tool_timeout)
  end

  defp base_ctx(state, call_id) do
    %Ctx{
      session_id: state.session_id,
      agent_path: state.agent_path,
      workspace: state.workspace,
      call_id: call_id,
      agent_pid: self(),
      definitions: state.definitions,
      definition: state.definition,
      watcher: state.watcher || Registry.watcher_pid(state.session_id),
      bundle: state.bundle,
      todos: state.todos,
      children: State.background_paths(state),
      depth: State.depth(state),
      max_depth: state.config.max_depth,
      budget: state.budget,
      config: state.config,
      timeout_ms: state.config.shell_timeout_ms,
      # Only on a turn a loop started, and only while that loop still runs: it is what
      # offers `goal_complete` (Decision 679), and what lets a call to it run (871).
      loop: if(state.turn_mode == :loop, do: state.loop),
      binds_thinking: binds_thinking?(state),
      turn_tools: state.turn_tools,
      turn_skills: state.turn_skills,
      turn_actor: state.turn_actor
    }
  end

  defp complete_call(state, %Call{} = call, %Result{} = result) do
    if call.timer, do: Process.cancel_timer(call.timer)
    if call.monitor, do: Process.demonitor(call.monitor, [:flush])

    # A tool's own fields go beside `ok` and never over the four every call has: how a
    # `shell` command ended (Decision 837). The model is handed `content` alone.
    log(
      state,
      :tool_call_completed,
      Map.merge(Map.get(result.meta, :fields, %{}), %{
        "call_id" => call.id,
        "name" => call.name,
        "ok" => result.ok?,
        "content" => store_payload(state, result.content)
      })
    )

    updated = %{call | result: result, timer: nil, monitor: nil}
    state = %{state | pending: Map.put(state.pending, call.id, updated)}

    if call.monitor, do: State.unwatch(state, call.monitor), else: state
  end

  # The question stays owed — `budget_ask_pending` and the log both say so — and is asked
  # again under the same id at the next turn; only the task waiting on it goes.
  defp kill_budget_ask(%State{budget_ask_task: nil} = state), do: state

  defp kill_budget_ask(%State{budget_ask_task: pid} = state) do
    Task.Supervisor.terminate_child(tasks(state), pid)
    %{state | budget_ask_task: nil}
  end

  defp kill_task(state, %Call{task_pid: nil}), do: state

  defp kill_task(state, %Call{task_pid: pid}) do
    Task.Supervisor.terminate_child(tasks(state), pid)
    state
  end

  defp maybe_next_turn(state, from_state \\ :acting) do
    cond do
      State.outstanding(state) != [] ->
        # Still collecting. Enter :acting if the dispatch came out of :thinking.
        if from_state == :acting, do: {:keep_state, state}, else: {:next_state, :acting, state}

      state.finish_summary != nil ->
        parts = state.finish_summary
        state = fold_results(state, State.ordered_results(state))
        brief_checked(state)
        report_and_finish(state, parts)

      true ->
        results = State.ordered_results(state)
        state |> fold_results(results) |> count_failures(results) |> continue_after_results()
    end
  end

  defp continue_after_results(state) do
    case gate(state) do
      :ok ->
        if needs_compaction?(state),
          do: enter_compaction(state, :thinking),
          else: start_turn(state)

      halt ->
        gate_halt(halt)
    end
  end

  # -- the failure guard ------------------------------------------------------
  #
  # A model can call the same tool, fail the same way, and call it again, for as long as
  # anything lets it: a `read_branch` of ids "1" to "352", one per model call, ran for half
  # an hour after `always` had lifted every limit (issue #117). The harness spends the
  # money, so the harness notices (Decision 687). Failures of each tool are counted in a
  # row; a success of that tool clears its count. At `tool_failures_note_at` the model is
  # told to stop and reconsider; at `tool_failures_stop_at` the turn stops before its next
  # model call and the person attached is asked whether it goes on — whatever the budget
  # says, because this is about the loop and not the money. A subagent is stopped and hands
  # its parent what it has, and a session nobody is attached to answers `stop` itself.

  defp count_failures(state, results) do
    counts =
      Enum.reduce(results, state.tool_failures, fn
        %Result{ok?: true, name: name}, acc -> Map.delete(acc, name)
        %Result{name: name}, acc -> Map.update(acc, name, 1, &(&1 + 1))
      end)

    case newly_failing(state.tool_failures, counts, state.config.tool_failures_note_at) do
      [] -> %{state | tool_failures: counts}
      failing -> note_failures(%{state | tool_failures: counts}, failing)
    end
  end

  defp newly_failing(before, counts, at) when is_integer(at) and at > 0 do
    for {tool, n} <- counts, n >= at, Map.get(before, tool, 0) < at, do: {tool, n}
  end

  defp newly_failing(_before, _counts, _at), do: []

  # A note from the harness, after the results, as the reply-shape notes are (Decision
  # 659): the model reads it, a client shows it, and a replay rebuilds it.
  defp note_failures(state, failing) do
    ask = if State.subagent?(state), do: "finish and say what is in the way", else: "ask the user"

    note =
      Enum.map_join(failing, " ", fn {tool, n} -> "#{tool} has failed #{n} times in a row." end) <>
        " Stop repeating it: read what the errors say and try a different approach, or #{ask}. " <>
        "If it keeps failing, the harness will stop this turn."

    log(state, :user_input, %{"source" => "harness", "text" => note})
    %{state | conversation: state.conversation ++ [Message.user(note)]}
  end

  defp stuck_tool(%State{config: %{tool_failures_stop_at: at}} = state) when is_integer(at) and at > 0 do
    Enum.find(state.tool_failures, fn {_tool, n} -> n >= at end)
  end

  defp stuck_tool(_state), do: nil

  # Asked as the budget is: through `Troupe.Session.Questions` under an id of its own
  # (`failures-<n>`), so any client that answers an `ask_user` answers this, and a question
  # still owed after a restart is asked again under the same id. `stop` comes first,
  # because a client with nobody to ask answers with the first option (the headless runner
  # does) and stopping is what a loop nobody is watching should do.
  defp ask_failures(state, tool, failures) do
    detail = "#{tool} has failed #{failures} times in a row"

    {call_id, state} =
      case state.failure_ask do
        {_tool, _failures} ->
          {state.budget_ask_pending, state}

        nil ->
          id = "failures-#{state.failure_asks + 1}"

          log(state, :tool_failures_ask_started, %{
            "call_id" => id,
            "tool" => tool,
            "failures" => failures,
            "detail" => detail
          })

          {id, %{state | failure_asks: state.failure_asks + 1, failure_ask: {tool, failures}}}
      end

    ask_person(state, :failure_answer, %{
      call_id: call_id,
      agent_path: state.agent_path,
      question: detail <> " — stop this turn?",
      options: [
        %{label: "stop", description: "end this turn here; the agent waits for your next message"},
        %{
          label: "continue",
          description: "let it keep trying; asked again after #{state.config.tool_failures_stop_at} more failures"
        }
      ],
      multiple: false
    })
  end

  defp failure_decision({:ok, text}) when is_binary(text) do
    case text |> String.trim() |> String.downcase() do
      go when go in ["continue", "c", "allow", "yes", "y", "go on"] -> :continue
      _other -> :stop
    end
  end

  defp failure_decision(_unattended_or_odd), do: :stop

  # Either way the tool starts counting again: `continue` is a person saying it may, and
  # after `stop` the next turn is the person's.
  defp failures_answered(%State{failure_ask: {tool, failures}} = state, decision) do
    log(state, :tool_failures_ask_answered, %{
      "call_id" => state.budget_ask_pending,
      "decision" => Atom.to_string(decision)
    })

    state = %{
      state
      | budget_ask_pending: nil,
        failure_ask: nil,
        tool_failures: Map.delete(state.tool_failures, tool)
    }

    case decision do
      :continue -> start_turn(state)
      :stop -> stop_failing(state, tool, failures)
    end
  end

  # The model is told why in its conversation, so the person's next message does not
  # arrive as though nothing had happened, and `turn_ended` says why in the log, for a
  # reader that has to tell this rest from one the model chose.
  defp stop_failing(state, tool, failures) do
    note =
      "The harness stopped this turn because #{tool} failed #{failures} times in a row. " <>
        "Wait for the person's next message before trying it again."

    log(state, :user_input, %{"source" => "harness", "text" => note})
    rest(%{state | conversation: state.conversation ++ [Message.user(note)]}, "tool_failures")
  end

  defp failing_summary(state, tool, failures) do
    why = "#{tool} failed #{failures} times in a row"

    case last_assistant_text(state) do
      "" -> "The delegated agent was stopped because #{why}, before it reported anything."
      text -> "[cut short: the delegated agent was stopped because #{why}, so this may be incomplete]\n\n" <> text
    end
  end

  # -- the wall clock ---------------------------------------------------------

  # The wall clock counts working time: it runs from a turn's start (or a compaction's) to
  # the turn's end, and stands still while the agent rests, waits on the budget's or the
  # failure guard's question, or has a call waiting on a person's approval or answer. A
  # turn's start and end also forget waits a killed task never closed.
  @working [:thinking, :acting, :compacting]

  defp clock_on(state), do: %{state | budget: Budget.work(state.budget), person_waits: MapSet.new()}

  defp clock_off(state), do: %{state | budget: Budget.pause(state.budget), person_waits: MapSet.new()}

  # A wait under this agent is the parent's too: a delegation waiting on a person is time
  # nobody works, all the way up. The parent counts it under the child's path, so two
  # agents' call ids never meet.
  defp person_wait(state, id, waiting?, state_name) do
    if is_pid(state.parent), do: send(state.parent, {:person_wait, {state.agent_path, id}, waiting?})

    if waiting? do
      %{state | person_waits: MapSet.put(state.person_waits, id), budget: Budget.pause(state.budget)}
    else
      waits = MapSet.delete(state.person_waits, id)

      budget =
        if MapSet.size(waits) == 0 and state_name in @working,
          do: Budget.work(state.budget),
          else: state.budget

      %{state | person_waits: waits, budget: budget}
    end
  end

  # -- the gate ---------------------------------------------------------------

  # What stands between an agent and its next model call: the failure guard, the money the
  # session's terms allow, then the budget. One question at a time: both wait in `:waiting`
  # under `budget_ask_pending`, and one still owed is asked again, under its own id,
  # before anything else is.
  defp gate(%State{failure_ask: {tool, failures}} = state), do: failure_halt(state, tool, failures)

  defp gate(state) do
    case stuck_tool(state) do
      nil -> with :ok <- money_gate(state), do: budget_gate(state)
      {tool, failures} -> failure_halt(state, tool, failures)
    end
  end

  # What the session's terms let it spend, a contract like any limit in them, and ahead of
  # `full_send`. The sum is the whole session's, its subagents' and summariser's calls
  # included, folded from the log, so a session that slept or restarted has not been given
  # its money again. A call is priced once it has answered, so the call in flight may pass
  # the amount.
  defp money_gate(%State{config: %{terms: %{budget_micros: cap}}} = state) when is_integer(cap) do
    if Summary.cost_micros(state.session_id) >= cap,
      do: {:stop, state, :budget_micros},
      else: :ok
  end

  defp money_gate(_state), do: :ok

  # The limit that ended an agent and its size, as the log says it.
  defp limit_data(state, :budget_micros),
    do: %{"limit" => "budget_micros", "amount" => state.config.terms.budget_micros}

  defp limit_data(state, limit) do
    %{"limit" => Atom.to_string(limit), "amount" => Map.fetch!(state.budget, Budget.field(limit))}
  end

  defp failure_halt(%State{parent: parent} = state, tool, failures) when is_pid(parent),
    do: {:failing, state, tool, failures}

  defp failure_halt(state, tool, failures), do: {:ask, ask_failures(state, tool, failures)}

  # Whether another model call may start (Decision 660). A spent budget is a question,
  # not a stop: the person attached is asked, and says how much more and for how long
  # (Decision 699) — `allow` still buys the same slice again. `full_send` passes without
  # asking, and a limit `always` lifted is never the one that stops (Decision 687); a
  # session whose budget is a contract (`budget_asks: false` — the plane's terms) stops
  # as it always did; an unattended session answers no itself, through the questions'
  # deny mode.
  defp budget_gate(%State{config: %{full_send: true}}), do: :ok

  defp budget_gate(%State{config: %{budget_asks: false}} = state), do: check_or_stop(state)

  # A subagent does not ask: its budget is a slice its parent gave it, and what it found
  # goes back to the parent labelled partial, which may delegate again if it wants more.
  # The person's question is the root's.
  defp budget_gate(%State{parent: parent} = state) when is_pid(parent), do: check_or_stop(state)

  defp budget_gate(state) do
    case Budget.check(state.budget) do
      :ok -> :ok
      {:exhausted, limit} -> {:ask, ask_budget(state, limit)}
    end
  end

  defp check_or_stop(state) do
    case Budget.check(state.budget) do
      :ok -> :ok
      {:exhausted, limit} -> {:stop, state, limit}
    end
  end

  defp gate_halt({:stop, state, limit}) do
    enter_done(state, :budget_exhausted, limit_data(state, limit))
  end

  defp gate_halt({:failing, state, tool, failures}) do
    finish_short(state, :tool_failures, failing_summary(state, tool, failures))
  end

  defp gate_halt({:ask, state}) do
    state = clock_off(state)
    publish_state(state, :waiting)
    {:next_state, :waiting, state}
  end

  @limits [:max_turns, :max_input_tokens, :max_output_tokens, :wall_clock]

  # The limit a `budget_ask_started` names by its dimension, and one a `budget_ask_answered`
  # names outright. Both from a closed set, so an odd value in a log is nothing rather than
  # a new atom.
  defp limit_of(dimension), do: Enum.find(@limits, &(Atom.to_string(Headroom.dimension(&1)) == dimension))
  defp limit_named(name), do: Enum.find(@limits, &(Atom.to_string(&1) == name))

  # The question rides on `Troupe.Session.Questions`, exactly as an `ask_user` does, so a
  # client that can answer a question can answer this one and no new method is needed.
  # A task waits on the answer, because the agent itself must not block. The id is the
  # count of asks, so a replay that finds a `budget_ask_started` without its answer asks
  # again under the same id — and the questions server, which remembers answers by id,
  # hands back one given while the agent was away rather than asking twice. An answer
  # that could not be read is asked back under the next id, with the reason first.
  defp ask_budget(state, limit, note \\ nil) do
    dim = Headroom.dimension(limit)
    ctx = budget_context(state, limit)
    entry = ctx.entry
    detail = Headroom.describe(dim, entry)

    {call_id, state} =
      case state.budget_ask_pending do
        id when is_binary(id) ->
          {id, state}

        nil ->
          id = "budget-#{state.budget_asks + 1}"

          log(state, :budget_ask_started, %{
            "call_id" => id,
            "dimension" => to_string(dim),
            "used" => entry.used,
            "limit" => entry.limit,
            "detail" => detail
          })

          {id, %{state | budget_asks: state.budget_asks + 1}}
      end

    %{state | budget_ask_limit: limit}
    |> ask_person(:budget_answer, %{
      call_id: call_id,
      agent_path: state.agent_path,
      question: BudgetQuestion.question(ctx, note),
      options: BudgetQuestion.options(ctx),
      multiple: false
    })
  end

  # What the question is about (Decision 699): the session's spend so far, from the index
  # where every priced response lands; the scopes the terms leave a session on a pod; the
  # ceiling on the limit and whose it is; the file a workspace answer writes; and
  # `iteration` for a loop's turn.
  defp budget_context(state, limit) do
    entry = headroom(state)[Headroom.dimension(limit)]
    terms = state.config.terms
    {cap, cap_by} = ceiling(state.config, limit)

    BudgetQuestion.context(limit, entry,
      spent_micros: spent_micros(state),
      scopes: if(is_map(terms), do: [:run, :session], else: [:run, :session, :workspace]),
      cap: cap,
      cap_by: cap_by,
      path: Config.project_path(state.workspace.root_real),
      run_word: if(state.turn_mode == :loop, do: "iteration", else: "run")
    )
  end

  # What a limit may not be raised past (issue #622): the lower of the ceiling a pod's
  # terms set (Decision 699) and the one the organisation enforces on this machine
  # (Decision 869), and whose it is, for the question's words. `{nil, nil}` where
  # neither says.
  defp ceiling(config, limit) do
    terms = if is_map(config.terms), do: Map.get(config.terms, limit)

    case config |> Map.get(:ceilings, %{}) |> Map.get(limit) do
      %{limit: cap, source: source} when is_nil(terms) or cap < terms ->
        {cap, {:organisation, source}}

      _none when is_integer(terms) ->
        {terms, :terms}

      _none ->
        {nil, nil}
    end
  end

  # Every limit's ceiling, which whatever an answer did is held to.
  defp ceilings(config) do
    for limit <- @limits,
        {cap, _by} <- [ceiling(config, limit)],
        cap != nil,
        into: %{},
        do: {limit, cap}
  end

  defp spent_micros(state) do
    case Index.get(state.session_id) do
      %{cost: cost} when is_number(cost) -> round(cost * 1_000_000)
      _none -> nil
    end
  catch
    :exit, _reason -> nil
  end

  # A task waits on the answer and sends it back tagged, so the agent never blocks.
  defp ask_person(state, tag, question) do
    agent = self()
    session_id = state.session_id

    {:ok, pid} =
      Task.Supervisor.start_child(tasks(state), fn ->
        send(agent, {tag, question.call_id, Questions.ask(session_id, question)})
      end)

    %{state | budget_ask_pending: question.call_id, budget_ask_task: pid}
  end

  # What the person said, read against the question that was asked (Decision 699). Nobody
  # to ask, or a question with no limit on record, is a no.
  defp budget_decision(%State{budget_ask_limit: limit} = state, {:ok, text})
       when is_binary(text) and limit != nil do
    case BudgetQuestion.parse(text, budget_context(state, limit)) do
      {:ok, decision} -> decision
      {:error, note} -> {:unclear, note}
    end
  end

  defp budget_decision(_state, _unattended_or_odd), do: :deny

  # A logged answer, as `apply_budget_decision/2` takes it. `deny` and `unclear` applied
  # nothing, and so does an odd value.
  defp folded_decision(%{"decision" => "raise", "scope" => scope, "amount" => amount})
       when is_integer(amount) and amount > 0,
       do: {:extend, scope_named(scope), amount}

  defp folded_decision(%{"decision" => "allow"}), do: :allow
  defp folded_decision(%{"decision" => "always"}), do: :always
  defp folded_decision(_other), do: :deny

  defp scope_named("run"), do: :run
  defp scope_named("workspace"), do: :workspace
  defp scope_named(_session_or_odd), do: :session

  # `allow` also forgets which limits were warned about: a fresh slice is a fresh warning.
  # Whatever an answer did is held to the ceilings (issue #622): `allow` raises every limit
  # at once, and an answer logged before a ceiling was set is replayed under it.
  defp apply_budget_decision(state, :allow) do
    budget = state.budget |> Budget.grant() |> Budget.hold(ceilings(state.config))
    %{state | budget: budget, headroom_warned: MapSet.new()}
  end

  defp apply_budget_decision(%State{budget_ask_limit: nil} = state, :always), do: state

  defp apply_budget_decision(state, :always) do
    lifted = Budget.lift(state.budget, state.budget_ask_limit)
    %{state | budget: Budget.hold(lifted, ceilings(state.config))}
  end

  defp apply_budget_decision(%State{budget_ask_limit: nil} = state, {:extend, _scope, _amount}), do: state

  # A raise re-arms the warning for its own dimension: a fresh stretch of that limit. One
  # for this run alone is remembered, as far as the ceilings let it go, to be given back
  # where the run ends.
  defp apply_budget_decision(%State{budget_ask_limit: limit} = state, {:extend, scope, amount}) do
    budget = state.budget |> Budget.extend(limit, amount) |> Budget.hold(ceilings(state.config))
    field = Budget.field(limit)
    raised = Map.fetch!(budget, field) - Map.fetch!(state.budget, field)

    grants =
      if scope == :run and raised > 0,
        do: Map.update(state.budget_run_grant, limit, raised, &(&1 + raised)),
        else: state.budget_run_grant

    %{
      state
      | budget: budget,
        budget_run_grant: grants,
        headroom_warned: MapSet.delete(state.headroom_warned, Headroom.dimension(limit))
    }
  end

  defp apply_budget_decision(state, :deny), do: state

  # What a run's raise left unused goes back when the turn ends (Decision 699), live and
  # on replay alike, so the next run meets the checkpoint again.
  defp reclaim_run_grant(%State{budget_run_grant: grants} = state) when map_size(grants) == 0, do: state

  defp reclaim_run_grant(%State{} = state) do
    budget =
      Enum.reduce(state.budget_run_grant, state.budget, fn {limit, amount}, budget ->
        Budget.reclaim(budget, limit, amount)
      end)

    %{state | budget: budget, budget_run_grant: %{}}
  end

  # An answer that could not be read is written down as such and the question asked again,
  # under the next id, with the reason first: a typo must not stop a session.
  defp budget_answered(state, {:unclear, note}) do
    log(state, :budget_ask_answered, %{
      "call_id" => state.budget_ask_pending,
      "decision" => "unclear",
      "note" => note
    })

    limit = state.budget_ask_limit
    state = %{state | budget_ask_pending: nil, budget_ask_limit: nil}
    gate_halt({:ask, ask_budget(state, limit, note)})
  end

  defp budget_answered(state, decision) do
    log(state, :budget_ask_answered, answered_data(state, decision))

    state =
      state
      |> apply_budget_decision(decision)
      |> Map.merge(%{budget_ask_pending: nil, budget_ask_limit: nil})

    if decision == :deny do
      data =
        case Budget.check(state.budget) do
          {:exhausted, limit} -> limit_data(state, limit)
          :ok -> %{"limit" => "budget"}
        end

      enter_done(state, :budget_exhausted, data)
    else
      start_turn(state)
    end
  end

  # What the answer meant, for the log: the slice `allow` bought, the limit `always`
  # lifted, or a raise's scope, limit and amount — and, for the workspace, the file it
  # went to or why it did not.
  defp answered_data(state, decision) do
    data = %{"call_id" => state.budget_ask_pending, "decision" => decision_word(decision)}

    case decision do
      :allow ->
        Map.put(data, "grant", grant_json(Budget.original(state.budget)))

      :always when state.budget_ask_limit != nil ->
        Map.put(data, "lifted", Atom.to_string(state.budget_ask_limit))

      {:extend, scope, amount} ->
        data
        |> Map.merge(%{
          "scope" => Atom.to_string(scope),
          "limit" => Atom.to_string(state.budget_ask_limit),
          "amount" => amount
        })
        |> Map.merge(written(state, scope, amount))

      _other ->
        data
    end
  end

  defp decision_word({:extend, _scope, _amount}), do: "raise"
  defp decision_word(decision), do: Atom.to_string(decision)

  # A workspace answer writes the raised limit to the project's file, so the next session
  # there starts with it (Decision 699), and names the file; the session is raised either
  # way, and a file that could not be written is said in the answer rather than lost.
  defp written(%State{budget_ask_limit: limit} = state, :workspace, amount) do
    path = Config.project_path(state.workspace.root_real)
    value = Map.fetch!(state.budget, Budget.field(limit)) + amount

    case Config.write_key(path, [BudgetQuestion.key(limit)], value) do
      {:ok, path} ->
        %{"path" => path}

      {:error, reason} ->
        Logger.warning("troupe: the budget answer was not written to #{path}: #{reason}")
        %{"note" => "not written to #{path}: #{reason}"}
    end
  end

  defp written(_state, _scope, _amount), do: %{}

  defp grant_json(slice) do
    %{
      "turns" => slice.turns,
      "input_tokens" => slice.input_tokens,
      "output_tokens" => slice.output_tokens,
      "wall_clock_ms" => slice.wall_clock_ms
    }
  end

  defp fold_results(state, results) do
    blocks =
      Enum.map(results, fn result ->
        %ToolResult{
          tool_use_id: result.call_id,
          content: result_content(result),
          error?: not result.ok?
        }
      end)

    message = Message.tool_results(blocks)

    # The logged copy carries blob references for anything large; the in-memory copy
    # keeps the text, because that is what the next request has to contain. Replay
    # resolves them back, so the conversation a restarted agent rebuilds is the one it
    # had.
    log(state, :tool_results, %{"results" => [store_results(state, message)]})

    state
    |> State.clear_calls()
    |> Map.update!(:conversation, &(&1 ++ [message]))
  end

  defp result_content(%Result{content: ""}), do: "(no output)"
  defp result_content(%Result{content: content}), do: content

  # Anything over the inline limit goes to content-addressed storage and travels as a
  # reference. A 40 MB test log belongs in the session directory, not in every
  # subscriber's socket and not in the log line that every replay reads: the session's own
  # directory, under the state directory its config names (Decision 855).
  defp store_payload(state, content) when is_binary(content) do
    Blobs.maybe_store(state.session_id, state.workspace.root_real, state.config.state_dir, content)
  end

  defp store_payload(_state, content), do: content

  defp resolve_payload(state, content),
    do: Blobs.resolve(state.session_id, state.workspace.root_real, state.config.state_dir, content)

  # Any message: its tool results are stored, every other block passes through, so a
  # `compacted` conversation goes the same way (Decision 774).
  defp store_results(state, %Message{} = message) do
    json = Message.to_json(message)
    update_in(json, ["content"], fn blocks -> Enum.map(blocks, &store_block(state, &1)) end)
  end

  defp store_block(state, %{"type" => "tool_result", "content" => content} = block) do
    %{block | "content" => store_payload(state, content)}
  end

  defp store_block(_state, block), do: block

  defp resolve_results(state, json) do
    json
    |> update_in(["content"], fn blocks -> Enum.map(blocks, &resolve_block(state, &1)) end)
    |> Message.from_json()
  end

  defp resolve_block(state, %{"type" => "tool_result", "content" => content} = block) do
    %{block | "content" => resolve_payload(state, content)}
  end

  defp resolve_block(_state, block), do: block

  # -- delegation -------------------------------------------------------------

  # A delegation the person asked to see first waits at the session's approval gate
  # (Decision 850), in a task as an asking tool's call does, so this agent goes on
  # collecting its other calls meanwhile and a cancel ends the wait with the task. No
  # timer: a child has none, and a person reading a brief may take longer than a tool.
  defp ask_to_delegate(state, call, definition, brief) do
    where = %{
      depth: State.depth(state),
      max_depth: state.config.max_depth,
      session_id: state.session_id
    }

    req = %{
      call_id: call.id,
      tool: call.name,
      args: call.args,
      agent_path: state.agent_path,
      delegation: Delegate.gate(definition, brief, state.definitions, where)
    }

    agent = self()
    session_id = state.session_id

    {:ok, pid} =
      Task.Supervisor.start_child(tasks(state), fn ->
        answer = waiting_on_person(agent, call.id, fn -> Approvals.request(session_id, req) end)
        send(agent, {:delegation_answer, call.id, answer})
      end)

    monitor = Process.monitor(pid)
    call = %{call | task_pid: pid, monitor: monitor}

    %{state | pending: Map.put(state.pending, call.id, call)}
    |> State.watch(monitor, {:tool, call.id})
  end

  # The person's answer: the child starts, as the delegate asked or as they changed it, or
  # the delegate call is answered no, with their word back when they gave one.
  defp delegation_answered(state, call, answer) do
    if call.monitor, do: Process.demonitor(call.monitor, [:flush])
    state = if call.monitor, do: State.unwatch(state, call.monitor), else: state
    call = %{call | task_pid: nil, monitor: nil}
    state = %{state | pending: Map.put(state.pending, call.id, call)}

    case answer do
      {:allow, given} -> run_as_answered(state, call, given)
      {:deny, :unattended} -> answer_call(state, call, {:denied_unattended, call.name})
      {:deny, given} -> answer_call(state, call, denied(call, given))
    end
  end

  defp run_as_answered(state, call, given) do
    {:ok, asked} = Delegate.brief(call.args)
    agent = given["agent"] || call.args["agent"]
    brief = given["brief"] || asked

    case Definitions.fetch(state.definitions, agent) do
      {:ok, %Definition{mode: :subagent}} ->
        note = answered_note(call.args["agent"], agent, given["edited"] || [])
        spawn_child(state, %{call | note: note}, agent, brief)

      _other ->
        answer_call(state, call, "#{agent} is not a subagent here, so the delegation did not run")
    end
  end

  defp answer_call(state, call, reason) do
    send(self(), {:tool_result, call.id, Result.error(call.id, call.name, reason)})
    state
  end

  defp denied(call, given) do
    case given["reason"] do
      nil -> "The person denied this delegation to #{call.args["agent"]}."
      reason -> "The person denied this delegation to #{call.args["agent"]} and said: #{reason}"
    end
  end

  # Said to the parent before the child's report, so it knows the work it judges is not
  # quite what it asked for.
  defp answered_note(asked, asked, []), do: nil

  defp answered_note(asked, agent, edited) do
    switched = if agent != asked, do: ["sent it to #{agent} rather than #{asked}"], else: []
    parts = if edited != [], do: ["edited its #{Words.and_list(edited)}"], else: []
    "[The person #{Enum.join(switched ++ parts, " and ")} before it ran.]"
  end

  # The child is handed its brief as its first message, the parts under their names, and
  # `delegation_started` carries the parts as well, for a client to show them as parts
  # (Decision 847).
  defp spawn_child(state, call, agent_name, brief) do
    definition = Definitions.fetch!(state.definitions, agent_name)
    seq = state.child_seq + 1
    child_path = state.agent_path ++ ["#{agent_name}##{seq}"]
    child_ref = make_ref()
    task = Delegate.render(brief)

    opts = [
      session_id: state.session_id,
      agent_path: child_path,
      workspace: state.workspace,
      config: state.config,
      definitions: state.definitions,
      profile: agent_name,
      parent: self(),
      parent_ref: child_ref,
      task: task,
      # A limit `always` lifted reaches the subtree inside the slice: a person who lifted
      # it for the root did not mean each delegate to stop at it.
      budget: Budget.slice(state.budget, definition.budget_share),
      watcher: state.watcher,
      bundle: state.bundle,
      fake: state.fake,
      # Its calls are for whoever the turn that delegated to it is for.
      turn_actor: state.turn_actor
    ] ++ delegated_choice(state, definition)

    # The one place the two kinds of delegate differ. Everything around it — the child path,
    # the sequence, the monitor, `delegation_started`, the budget slice — is the same,
    # because an ACP agent is a subagent that happens to be a program rather than a prompt.
    child_spec =
      if Definition.acp?(definition) do
        {Troupe.Agent.ACPAgent,
         session_id: state.session_id,
         agent_path: child_path,
         workspace: state.workspace,
         entry: definition.acp,
         task: task,
         parent: self(),
         parent_ref: child_ref}
      else
        {Troupe.Agent.Node, opts}
      end

    background? = Delegate.background?(call.args)

    case DynamicSupervisor.start_child(children_sup(state), child_spec) do
      {:ok, node_pid} ->
        monitor = Process.monitor(node_pid)

        log(
          state,
          :delegation_started,
          %{
            "call_id" => call.id,
            "agent" => agent_name,
            "child_path" => child_path,
            "task" => task,
            "brief" => brief
          }
          |> then(&if(background?, do: Map.put(&1, "wait", false), else: &1))
        )

        state = %{state | child_seq: seq} |> State.watch(monitor, {:child, child_ref})

        if background? do
          child = %{ref: child_ref, path: child_path, pid: node_pid, monitor: monitor}
          in_background(state, call, child)
        else
          waited_for(state, %{call | child_ref: child_ref, child_pid: node_pid, monitor: monitor})
        end

      {:error, reason} ->
        result = Result.error(call.id, call.name, {:child_failed, reason})
        send(self(), {:tool_result, call.id, result})
        %{state | child_seq: seq}
    end
  end

  # The call waits for the child's finish, which completes it.
  defp waited_for(state, call), do: %{state | pending: Map.put(state.pending, call.id, call)}

  # The call answers at once with the child's path (Decision 853), what the gate changed
  # first when it asked, and the child is this agent's to hear from, read and stop.
  defp in_background(state, call, child) do
    answer = noted(call, Background.started(child.path))
    send(self(), {:tool_result, call.id, Result.ok(call.id, call.name, answer)})

    %{
      state
      | pending: Map.put(state.pending, call.id, call),
        background: Map.put(state.background, child.ref, child)
    }
  end

  # -- children in the background (Decision 853) ---------------------------------

  # One reported, in whatever state this agent is in: stopped as a waited-for child is once
  # its parent has its result (#171), charged as one is, and its end held for the model.
  defp background_ended(state, ref, result, state_name) do
    case Map.fetch(state.background, ref) do
      {:ok, child} ->
        state
        |> forget_child(child)
        |> charge_child_usage(result)
        |> hold(Background.reported(child.path, result))
        |> deliver(state_name)

      :error ->
        {:keep_state_and_data, []}
    end
  end

  # One this agent ends itself: stopped, cancelled with the turn, ended with this agent, or
  # failed past its restarts. Its Node goes, and every agent under it with it, and its log
  # and theirs are closed with what it had done; that is charged, and its end held.
  defp end_background(state, child, reason) do
    state = forget_child(state, child)
    by = if reason == "stopped", do: state.agent_path
    {ended, spent} = Background.stop(state.session_id, child.path, reason, by)
    state |> charge_child(spent) |> hold(ended)
  end

  defp end_all_background(state, reason) do
    state.background
    |> Map.values()
    |> Enum.sort_by(& &1.path)
    |> Enum.reduce(state, &end_background(&2, &1, reason))
  end

  defp forget_child(state, child) do
    Process.demonitor(child.monitor, [:flush])
    DynamicSupervisor.terminate_child(children_sup(state), child.pid)
    %{State.unwatch(state, child.monitor) | background: Map.delete(state.background, child.ref)}
  end

  defp hold(state, ended), do: %{state | child_reports: state.child_reports ++ [ended]}

  # A resting agent takes an end as its next turn; a busy one is given it before its next
  # model call. An agent that is done has none running: it stopped them as it ended.
  defp deliver(state, :idle), do: start_turn(state)
  defp deliver(state, _busy), do: {:keep_state, state}

  # `stop_child`: one of this agent's own children in the background, by path or by its last
  # part. The call answers that it stopped it, and its end is the model's next message.
  defp stop_in_background(state, call, name) do
    path = Background.path(name, state.agent_path)

    case Enum.find(Map.values(state.background), &(&1.path == path)) do
      nil ->
        answer_call(state, call, not_in_background(name, state))

      child ->
        state = end_background(state, child, "stopped")
        %{ended: ended} = List.last(state.child_reports)
        send(self(), {:tool_result, call.id, Result.ok(call.id, call.name, stopped(path, ended))})
        state
    end
  end

  defp stopped(path, "stopped"),
    do: "Stopped #{Background.label(path)}. What it had done comes to you next, as its end."

  defp stopped(path, ended),
    do: "#{Background.label(path)} had already ended (#{ended}); its end comes to you next."

  defp not_in_background(name, state) do
    running =
      case State.background_paths(state) do
        [] -> "None of yours runs in the background."
        paths -> "Yours that do: " <> Enum.join(paths, ", ") <> "."
      end

    "no subagent of yours runs in the background as #{inspect(name)}. #{running} A subagent " <>
      "you wait for is not stopped here: its finish is its delegate call's result."
  end

  # A child that has reported is stopped (issue #171). What it found is its delegation's
  # result, what it did is its own log, and nothing talks to a subagent but its parent, so
  # kept up it held only its conversation, until the session's tree stopped. It wrote
  # `agent_done` before reporting, so stopping it here cuts nothing off.
  defp stop_child(state, %Call{child_pid: pid}) when is_pid(pid) do
    DynamicSupervisor.terminate_child(children_sup(state), pid)
    state
  end

  defp stop_child(state, _call), do: state

  defp find_call_by_child(state, child_ref) do
    Enum.find_value(state.pending, fn {_id, call} ->
      if call.child_ref == child_ref, do: call
    end)
  end

  defp child_result_to_result(call, {:ok, summary, spent}) do
    Result.ok(call.id, call.name, noted(call, summary), spent_fields(spent))
  end

  # Partial work still comes back as a successful tool result: the content says it was
  # cut short, and an error result would throw the findings away.
  defp child_result_to_result(call, {:partial, summary, spent}) do
    Result.ok(call.id, call.name, noted(call, summary), spent_fields(spent))
  end

  defp child_result_to_result(call, {:error, reason}) do
    Result.error(call.id, call.name, {:child_failed, reason})
  end

  defp noted(%Call{note: nil}, summary), do: summary
  defp noted(%Call{note: note}, summary), do: note <> "\n\n" <> summary

  # What the subagent reported it spent, on its delegation's `tool_call_completed`, so a
  # replay adds it to the turn as the live call did: a parent restarted, or cancelled
  # after a restart, mid-turn keeps it. An ACP agent's usage alone is no spend of a turn.
  defp spent_fields(%Spend{} = spent), do: %{fields: %{"spent" => Spend.to_json(spent)}}
  defp spent_fields(_other), do: %{}

  defp charge_child_usage(state, {kind, _summary, spent}) when kind in [:ok, :partial],
    do: charge_child(state, spent)

  defp charge_child_usage(state, _other), do: state

  # A subagent reports what it spent, its own subagents' included, and that is this turn's
  # too (Decision 769); its billed tokens are charged to the budget, as they always were.
  # An ACP agent runs a model of its own and reports none of it.
  defp charge_child(state, %Spend{} = spent) do
    %{
      state
      | budget: Budget.charge_usage(state.budget, spent.usage),
        turn: Spend.add(state.turn, spent)
    }
  end

  defp charge_child(state, %Usage{} = usage),
    do: %{state | budget: Budget.charge_usage(state.budget, usage)}

  defp charge_child(state, _other), do: state

  # A subagent that ran out of budget has usually done most of the work. Handing the
  # parent everything it managed to say, labelled as cut short, is far more useful
  # than a bare error — the parent can act on partial findings, and it can see that
  # they are partial.
  defp out_of_budget(state, limit) do
    summary =
      case last_assistant_text(state) do
        "" ->
          "The delegated agent ran out of budget (#{limit}) before reporting anything."

        text ->
          "[cut short: the delegated agent ran out of budget (#{limit}), so this may " <>
            "be incomplete]\n\n" <> text
      end

    {:partial, summary, state.turn}
  end

  defp last_assistant_text(%State{conversation: conversation}) do
    conversation
    |> Enum.reverse()
    |> Enum.find_value("", fn
      %Message{role: :assistant} = message -> emptyable(Message.text(message))
      _ -> nil
    end)
  end

  # Whitespace is not a report: some models open a turn with a bare "\n\n" before its
  # tool calls, and handed over as findings it tells the parent nothing.
  defp emptyable(text) do
    case String.trim(text) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  # What the parent is handed, `agent_done`'s `summary` and the delegate call's result, is
  # the report rendered: the summary, then each part under its name. `report` keeps the
  # parts for a client, `changed` among them as Troupe counted it once every call of the
  # turn was back (Decision 847). A summary alone, off a log from before the parts, is
  # handed over as it was.
  defp report_and_finish(state, parts) do
    report = if Finish.legacy?(parts), do: parts, else: with_changed(state, parts)
    summary = Finish.render(report)
    data = if Finish.legacy?(parts), do: %{}, else: %{"report" => report}

    enter_done(
      state,
      :finished,
      Map.put(data, "summary", summary),
      {:ok, summary, state.turn}
    )
  end

  # Read off the log file in this process rather than through the log's: it is fsynced at
  # every append, and a long session's whole log is not copied between processes.
  defp with_changed(state, parts) do
    changed =
      state.session_id
      |> Log.path()
      |> Log.read_file()
      |> Writes.changed(state.agent_path, state.session_id)

    case parts["changed"] do
      nil -> Map.put(parts, "changed", changed)
      said -> Map.put(parts, "changed", Map.put(changed, "said", said))
    end
  end

  defp report(%State{parent: parent, parent_ref: ref}, result)
       when is_pid(parent) and result != nil,
       do: send(parent, {:child_result, ref, result})

  defp report(_state, _result), do: :ok

  # -- compaction -------------------------------------------------------------

  # Against every token the last prompt contained, cached or not (Decision 657).
  # Anthropic's own `input_tokens` excludes what its cache served, so a warm 200k
  # conversation reads in the hundreds by that figure and compaction would never fire.
  #
  # The session's effort was chosen for the model the delegating agent runs on: a child on
  # another keeps its model's own, which may be all it takes.
  defp delegated_choice(state, child) do
    if Config.resolve_model(state.config, child.model || state.config.model) ==
         Config.resolve_model(state.config, state.definition.model || state.config.model),
       do: [effort: state.effort, temperature: state.temperature],
       else: []
  end

  # Not while compacting is held: with a context window close to what the prompt is before
  # any conversation, what a compaction leaves is still over the threshold, and the next call
  # would compact again, and every call after it.
  defp needs_compaction?(%State{compaction_held: true}), do: false

  defp needs_compaction?(state), do: state.last_input_tokens >= compact_threshold(state)

  defp compact_threshold(state), do: Config.compact_threshold(state.config, state.definition.model)

  # The first call after a compaction says whether it helped. One whose prompt is still over
  # the threshold holds compacting until a prompt is under it again, and the person is told
  # in a sentence, as what the configuration did to the session; the provider refusing a
  # prompt as too long is still met as before. A replay folds the same from the
  # `llm_response` and the `config_note`.
  defp compaction_relief(state, %Usage{} = usage) do
    used = Usage.total_input(usage)
    limit = compact_threshold(state)

    cond do
      used < limit ->
        %{state | compaction_held: false, compaction_check: false}

      state.compaction_check and not state.compaction_held ->
        model = state.definition.model || state.config.model

        log(state, :config_note, %{
          "key" => "compaction",
          "message" =>
            "Compaction is paused: the prompt was still #{Words.count(used, "token")} right " <>
              "after compacting, over the #{limit} at which #{model} compacts, so the agent " <>
              "goes on without compacting until a prompt is under that again.",
          "model" => model,
          "limit" => limit
        })

        %{state | compaction_held: true, compaction_check: false}

      true ->
        %{state | compaction_check: false}
    end
  end

  defp replayed_relief(state, %Usage{} = usage) do
    if Usage.total_input(usage) < compact_threshold(state),
      do: %{state | compaction_held: false, compaction_check: false},
      else: %{state | compaction_check: false}
  end

  defp enter_compaction(state, resume) do
    {_keep, drop} = state |> shown_left_out(state.conversation) |> split_for_compaction()

    if drop == [] do
      # Nothing old enough to summarise: compacting would loop.
      if resume == :thinking, do: start_turn(state), else: to_idle_or_done(state)
    else
      # The conversation stays whole until the summary arrives: one that fails leaves it as
      # it was, which is what a replay of the log rebuilds.
      state =
        state
        |> clock_on()
        |> Map.merge(%{
          compact_resume: resume,
          compact_reason: state.compact_reason || "threshold",
          compact_head: Log.head_seq(state.session_id),
          compact_asked_again: false
        })
        |> first_summary(drop)

      publish_state(state, :compacting)
      {:next_state, :compacting, state}
    end
  end

  # A summary's cap is sized from what is read: a tenth of the last prompt's tokens, at
  # least 4,000 and at most 8,000, so a long conversation is not cut off and read twice.
  # The instruction says a word limit under the cap, so the model stops on its own.
  @summary_cap_min 4_000
  @summary_cap_max 8_000

  defp first_summary(state, drop) do
    cap = state.last_input_tokens |> div(10) |> max(@summary_cap_min) |> min(@summary_cap_max)
    ask_summariser(state, drop, cap, summarizer_instruction(cap))
  end

  defp ask_summariser(state, drop, cap, instruction) do
    request =
      %Request{
        model: nil,
        messages: written_out(drop) ++ [Message.user(instruction)],
        system: summarizer_system(),
        max_tokens: cap,
        attribution: attribution(state),
        extra: request_extra(state)
      }
      |> aim(state, state.config.small_model)

    :ok = note_held(state, request)
    :ok = note_effort_held(state, request)

    state =
      state
      |> send_request(request)
      |> Map.merge(%{
        llm_summariser: true,
        compact_prompt: Spend.prompt_bytes(request, ""),
        compact_cap: request.max_tokens,
        llm_text: ""
      })

    info(state, "#{call_label(state)} asking #{request.model} at #{state.llm_host}")
    state
  end

  # A summary the output cap cut off ends mid-thought, and it would stand for everything
  # before it, so it is never applied. It is asked again once, briefer and with room: twice
  # the first call's cap, at most 16,000 (and never past the model's own cap or an
  # organisation's ceiling, as any call), and an instruction that says the last one was cut
  # off and asks for fewer words than the first did. The first call is written as a summary
  # given up on, `compaction_failed` with `truncated` and `asked_again`, so it is counted,
  # and has its own ledger row, as any call; a second one cut off fails the compaction as a
  # refused summary does.
  @retry_cap_max 16_000

  defp summary_cut(%State{compact_asked_again: false} = state, %Response{} = response) do
    cut_at = state.compact_cap
    cap = min(cut_at * 2, @retry_cap_max)

    info(
      state,
      "#{call_label(state)} cut off at its cap of #{cut_at} tokens: asking again, briefer, " <>
        "with a cap of #{cap}"
    )

    error =
      "the summary was cut off at its cap of #{Words.count(cut_at, "token")}; it is asked again, " <>
        "briefer and with a cap of #{Words.count(cap, "token")}"

    log_summary_given_up(state, error, summary_call(state, response), %{"truncated" => true, "asked_again" => true})

    {_keep, drop} = state |> shown_left_out(state.conversation) |> split_for_compaction()

    state =
      state
      |> count_call(response.usage, cut_gateway(state, response))
      |> Map.put(:compact_asked_again, true)
      |> ask_summariser(drop, cap, briefer_instruction(cut_at))

    {:keep_state, state}
  end

  defp summary_cut(state, %Response{} = response) do
    cut_at = state.compact_cap

    info(
      state,
      "#{call_label(state)} cut off again at its cap of #{cut_at} tokens: not compacted, " <>
        "the conversation is as it was"
    )

    error = "the summary was cut off at its cap of #{Words.count(cut_at, "token")} twice"
    state = count_call(state, response.usage, cut_gateway(state, response))
    given_up(state, error, summary_call(state, response), %{"truncated" => true})
  end

  # The cut-off call in the words `stopped` uses for a call given up on.
  defp summary_call(state, %Response{} = response) do
    %{
      "model" => response.model || state.llm_model,
      "usage" => Usage.to_json(response.usage),
      "gateway" => cut_gateway(state, response)
    }
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  defp cut_gateway(state, response), do: gateway_json(response.gateway, state, response, "cheap")

  defp briefer_instruction(cut_at) do
    "Your last summary of this was cut off at its length limit. Summarise everything above " <>
      "as described, more briefly, in well under #{Words.count(div(cut_at * 2, 5), "word")}. " <>
      "Output only the summary."
  end

  # Keep the most recent turns and anything with an unresolved tool call, summarise
  # the rest. The kept part starts at the person's message a reply answers, as it always
  # did, but never at tool results, which providers refuse without their call (Decision
  # 774): results are a `:user` message too, and a cut moved back to one kept results
  # whose call had gone into the summary. Results at the head go into the summary with
  # their call instead, so a turn of nothing but calls can still be compacted.
  defp split_for_compaction(conversation) do
    keep_count = 6

    if length(conversation) <= keep_count do
      {conversation, []}
    else
      split_at = length(conversation) - keep_count
      {drop, keep} = Enum.split(conversation, split_at)
      {adjusted_drop, adjusted_keep} = align_to_call(drop, keep)
      {adjusted_keep, adjusted_drop}
    end
  end

  defp align_to_call(drop, [%Message{role: :assistant} | _] = keep) do
    case List.pop_at(drop, -1) do
      {%Message{role: :user} = said, rest} ->
        if tool_results?(said), do: {drop, keep}, else: {rest, [said | keep]}

      _nothing_before ->
        {drop, keep}
    end
  end

  defp align_to_call(drop, [%Message{} = first | rest] = keep) do
    if tool_results?(first) and rest != [],
      do: align_to_call(drop ++ [first], rest),
      else: {drop, keep}
  end

  defp tool_results?(%Message{content: blocks}), do: Enum.any?(blocks, &match?(%ToolResult{}, &1))

  # What the summariser reads: the stretch it replaces, with each tool call and result
  # written out as text (Decision 779). Its request defines no tools, and Anthropic's API
  # refuses a tool block in a request that defines none (#404). A result's tool is named
  # by the calls in the message before it, as `Output.stub_behind/3` names it. Anthropic's
  # thinking is not sent: it says nothing a summary can read, and on a model that binds it
  # to the conversation it was made in, the summariser's is not that one (Decision 867).
  # Nor, where the agent can read them back, a shown document's words: the stretch is cut
  # from the conversation with their pointers in their place (Decision 878).
  defp written_out(messages) do
    {written, _calls} =
      messages
      |> Enum.map(&without_thinking/1)
      |> Enum.map_reduce(%{}, fn %Message{content: blocks} = message, calls ->
        {%{message | content: Enum.map(blocks, &as_text(&1, calls))},
         Map.new(Message.tool_uses(message), &{&1.id, &1.name})}
      end)

    written
  end

  defp as_text(%ToolUse{name: name, input: input}, _calls),
    do: %Text{text: "[called #{name} #{call_input(input)}]"}

  defp as_text(%ToolResult{tool_use_id: id, content: content, error?: error?}, calls) do
    tool = Map.get(calls, id, "an earlier tool call")
    %Text{text: "[#{tool} #{if error?, do: "failed", else: "returned"}]\n#{content}"}
  end

  defp as_text(block, _calls), do: block

  defp call_input(input) do
    case Jason.encode(input) do
      {:ok, json} -> json
      {:error, _reason} -> inspect(input)
    end
  end

  defp summarizer_system do
    """
    You compress a coding session's history so work can continue without it.

    Write a dense summary that preserves: what the user asked for, what was
    discovered about the codebase (files, functions, shapes, gotchas), what was
    changed and where, what failed and why, and what remains. Keep file paths and
    identifiers exact. Tool calls are written as [called <tool> <arguments>], each
    followed by what it returned or why it failed: say what the calls that matter
    did (the tool, the arguments that matter, the gist of the result), not their
    output. A document shown with show, or revised with patch, stays on the
    session's scratchpad and is written here as a pointer: keep its name and the
    read_file call that reads it back. Drop pleasantries and anything already
    reflected in the current state of the files.
    """
    |> String.trim()
  end

  defp summarizer_instruction(cap) do
    "Summarise everything above as described, in at most #{Words.count(div(cap, 2), "word")}. " <>
      "Output only the summary."
  end

  # The summariser's call is a model call like any other to whoever pays for it, so the
  # `compacted` that takes its answer says what `llm_request` and `llm_response` say of one
  # (Decision 769): its model, what its prompt was made of, its usage and what the gateway
  # said. Not an `llm_response` of its own, which a replay reads as the agent's reply.
  #
  # The split is the one the summariser was sent: nothing is added to the conversation
  # while an agent is compacting. What it keeps is logged as `tool_results` logs results,
  # a large one as a blob (Decision 774).
  defp apply_compaction(state, %Response{} = response) do
    summary = Message.text(Response.to_message(response))
    gateway = gateway_json(response.gateway, state, response, "cheap")
    {keep, _drop} = state |> shown_left_out(state.conversation) |> split_for_compaction()
    keep = if binds_thinking?(state), do: Enum.map(keep, &without_thinking/1), else: keep

    said = "Summary of earlier work in this session:\n\n" <> summary <> on_the_pad(state)
    conversation = [Message.user(said) | keep]

    {actor, command_id} = state.compact_command || {nil, nil}

    data =
      Map.merge(command_data(command_id), %{
        "summary" => summary,
        "reason" => state.compact_reason || "threshold",
        "conversation" => Enum.map(conversation, &store_results(state, &1)),
        "model" => response.model || state.llm_model,
        "prompt_bytes" => state.compact_prompt,
        "usage" => Usage.to_json(response.usage),
        "gateway" => gateway
      })
      |> put_folded(state.compact_head)
      |> put_thinking_kept(response)

    log(state, :compacted, data, actor)

    state = count_call(state, response.usage, gateway)

    # The call that wrote the task list may be in the summary now, and the conversation
    # behind the system prompt is new anyway, so the prompt shows the list as it is, and
    # the instruction files as they are; a stable system prompt's turn context goes again
    # with the conversation that is left (Decision 815).
    %{
      state
      | conversation: conversation,
        compacted_through: compacted_through(conversation),
        last_input_tokens: 0,
        turn_context: %{},
        context_sent: %{},
        compaction_check: true
    }
    |> show_todos()
    |> instructions_due()
  end

  # The range the compaction folded: the agent's events through the log's head when the
  # summariser was asked, its earlier summaries among them.
  defp put_folded(data, head) when is_integer(head), do: Map.put(data, "folded_through", head)
  defp put_folded(data, _head), do: data

  # What a compaction keeps was said after the messages the summary replaces, so each
  # thinking block in it is bound to a conversation no later request has: on a model that
  # binds its thinking, an account the check is enforced for would refuse every call after
  # the compaction once, until a later one summarised the blocks away. Kept without them,
  # as the API asks of a compaction's tail. On any other model a block
  # still holds, and an Anthropic model thinking with an effort set may need its last one.
  # Its config's `binds_thinking` before its name (Decision 871).
  defp binds_thinking?(state), do: Config.binds_thinking?(state.config, state.definition.model)

  # A document `show` put on the scratchpad is there whole, so what a compaction keeps,
  # and what its summariser reads, has a pointer in place of its words (Decision 878): the
  # prefix changes here anyway, and only here. Not where the agent has no `read_file`,
  # which is what reads one back: a pointer it cannot follow is a document lost.
  defp shown_left_out(state, messages),
    do: if(reads_back?(state), do: Show.left_out(messages), else: messages)

  # And the summary names every document on the scratchpad after it, so one whose call
  # went into this summary or an earlier one is still known by name, whatever the
  # summariser kept of it.
  defp on_the_pad(state),
    do: if(reads_back?(state), do: Show.listing(Scratch.list(state.session_id)), else: "")

  defp reads_back?(state) do
    state
    |> effective_definition()
    |> Tools.for_definition(state.session_id)
    |> Enum.any?(&(Tool.name(&1) == ReadFile.name()))
  end

  # A message that was nothing but thinking is left as it was rather than sent empty.
  defp without_thinking(%Message{role: :assistant, content: blocks} = message) do
    case Enum.reject(blocks, &match?(%Reasoning{provider: :anthropic}, &1)) do
      [] -> message
      kept -> %{message | content: kept}
    end
  end

  defp without_thinking(message), do: message

  # What a compaction leaves behind it ends at the model's last reply in what it kept
  # (Decision 771). A result after that reply, the one a compaction in the middle of a turn
  # was waiting to send, has not been read yet, so it goes whole until a later compaction.
  defp compacted_through(conversation) do
    case conversation |> Enum.reverse() |> Enum.find_index(&(&1.role == :assistant)) do
      nil -> 0
      from_end -> length(conversation) - from_end
    end
  end

  # A failed summarisation is not fatal: keep the conversation as it stands and go on. The
  # next turn may exceed the window, and the provider will say so. Failed is refused, timed
  # out, crashed, or cut off by the output cap a second time.
  #
  # It is written all the same, as `compaction_failed`: why it compacted and what the
  # summariser was sent, as `compacted` says them, and the call as `stopped`, in the words
  # `llm_error` uses, so a replay, the listing, the ledger and the session's summary count
  # it as the agent did live. Not an `llm_error`, which a client and the plane read as the
  # turn ending on a failed call, where this one goes on.
  #
  # One a person asked for says so as well, since they are waiting to hear: an `llm_error`
  # with no note, which leaves the conversation as it is on a replay too.
  defp summary_failed(state, reason, stopped, limit) do
    Logger.warning("troupe: compaction failed: #{inspect(reason)}")
    given_up(state, Provider.describe_error(reason), stopped, %{"limit" => limit})
  end

  defp given_up(state, described, stopped, extra) do
    log_summary_given_up(state, described, stopped, extra)

    if state.compact_reason == "manual" do
      log(state, :llm_error, %{
        "reason" => "the compaction failed: #{described}; the conversation is as it was"
      })
    end

    resume_after_compaction(state)
  end

  defp log_summary_given_up(state, described, stopped, extra) do
    {actor, command_id} = state.compact_command || {nil, nil}

    data =
      command_data(command_id)
      |> Map.merge(%{
        "reason" => state.compact_reason || "threshold",
        "error" => described,
        "model" => state.llm_model,
        "prompt_bytes" => state.compact_prompt
      })
      |> Map.merge(failed_call(state, nil))
      |> Map.merge(extra)
      |> Map.reject(fn {_key, value} -> is_nil(value) end)
      |> put_stopped(stopped)

    log(state, :compaction_failed, data, actor)
  end

  defp resume_after_compaction(state) do
    state = %{
      state
      | compact_reason: nil,
        compact_prompt: nil,
        compact_command: nil,
        compact_head: nil,
        compact_cap: nil,
        compact_asked_again: false
    }

    case state.compact_resume do
      :thinking -> start_turn(%{state | compact_resume: :idle})
      _ -> to_idle_or_done(state)
    end
  end

  # -- cancellation and termination -------------------------------------------

  # A child in the background is stopped with the rest, its log closed `cancelled` and its end
  # held for the next input (Decision 853).
  defp cancel_everything(state) do
    {state, stopped} = stop_llm(state)
    Enum.each(Map.values(state.pending), &kill_task(state, &1))
    state = end_all_background(state, "cancelled")
    terminate_children(state)
    state = kill_budget_ask(state)

    state = close_cancelled_calls(state)

    log(
      state,
      :cancelled,
      put_stopped(%{"turn" => Spend.to_json(state.turn)}, stopped),
      state.cancelled_by
    )

    # A compaction it stopped leaves nothing behind for the next one to write as its own.
    compaction = %{
      compact_reason: nil,
      compact_prompt: nil,
      compact_command: nil,
      compact_head: nil,
      compact_cap: nil,
      compact_asked_again: false,
      compact_resume: :idle
    }

    state =
      state
      |> clock_off()
      |> Map.merge(%{turn_mode: nil, turn: %Spend{}, cancelled_by: nil})
      |> Map.merge(compaction)
      |> let_go()

    publish_state(state, :idle)
    {:next_state, :idle, state}
  end

  # The calls a cancel stopped are closed off in the log, as a restart closes interrupted
  # ones. A `tool_call_started` with nothing after it is work a restarted agent still owes:
  # it would dispatch the call again, asking once more for an approval nobody is going to
  # give, or running again what somebody just stopped. The results go into the
  # conversation too, because the model needs a `tool_result` for every `tool_use` it
  # emitted, and the conversation a restart rebuilds from the log has to be this one.
  defp close_cancelled_calls(%State{pending: pending} = state) when map_size(pending) == 0,
    do: state

  defp close_cancelled_calls(state) do
    state =
      Enum.reduce(State.outstanding(state), state, fn call, acc ->
        complete_call(
          acc,
          call,
          Result.closed(call.id, call.name, "cancelled: the turn was cancelled before this finished", "cancelled")
        )
      end)

    fold_results(state, State.ordered_results(state))
  end

  # A model call the agent gives up on is stopped, whatever gave it up: its timeout, in a
  # turn or in a compaction, or a cancel (Decision 788). Req's `receive_timeout` bounds only
  # the gap between packets, so a reply that kept coming went on being generated, and
  # billed, up to `max_tokens` after the agent had moved on. Ending the task that streams
  # it closes its HTTP request. What the provider had reported of it is counted as any
  # call's figures are, and returned as the `stopped` the event that says so carries.
  defp stop_llm(%State{llm_ref: nil} = state), do: {state, nil}

  defp stop_llm(%State{llm_ref: ref} = state) do
    kill_llm(state)
    usage = reported_usage(ref, state.llm_usage)
    stopped = stopped_json(state, usage)

    state = count_call(clear_llm(state), usage || %Usage{}, stopped["gateway"])
    {state, stopped}
  end

  # While a call is in flight its stream is the only task the agent runs.
  defp kill_llm(state) do
    Enum.each(Task.Supervisor.children(tasks(state)), fn pid ->
      Task.Supervisor.terminate_child(tasks(state), pid)
    end)
  end

  # What the stream said before it was stopped that the agent had not read yet: a later
  # report, or the whole answer, which came just as the agent gave up on it.
  defp reported_usage(ref, usage) do
    receive do
      {:llm_usage, ^ref, %Usage{} = later} -> reported_usage(ref, later)
      {:llm_done, ^ref, %Response{usage: final}} -> reported_usage(ref, final)
    after
      0 -> usage
    end
  end

  # In the words `llm_response` uses for a call. One that had reported nothing has no usage
  # and no price: it counts as a call nobody priced, not as a free one.
  defp stopped_json(state, nil), do: %{"model" => state.llm_model}

  defp stopped_json(state, %Usage{} = usage) do
    addressed = if state.llm_summariser, do: "cheap"
    gateway = gateway_json(%Gateway{}, state, %Response{content: [], usage: usage}, addressed)

    %{"model" => state.llm_model, "usage" => Usage.to_json(usage), "gateway" => gateway}
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  defp put_stopped(data, nil), do: data
  defp put_stopped(data, stopped), do: Map.put(data, "stopped", stopped)

  defp clear_llm(state) do
    if state.llm_timer, do: Process.cancel_timer(state.llm_timer)
    if state.llm_first_byte_timer, do: Process.cancel_timer(state.llm_first_byte_timer)
    if state.llm_monitor, do: Process.demonitor(state.llm_monitor, [:flush])

    state = if state.llm_monitor, do: State.unwatch(state, state.llm_monitor), else: state
    %{state | llm_ref: nil, llm_timer: nil, llm_first_byte_timer: nil, llm_monitor: nil, llm_usage: nil}
  end

  # -- a call in flight, as the daemon's log follows it --------------------------------

  # The request goes out with two timers: the whole call's, and the first byte's, which a
  # reply that has begun is not held to. Where it went is kept for the sentence a call
  # nothing came from ends with; its name, and where its task keeps how far the answer came,
  # for what a failed call says of itself.
  defp send_request(state, %Request{} = request) do
    request = %{Request.identified(request) | progress: Progress.new()}
    ref = Provider.start_stream(tasks(state), request.provider || state.provider, request, self())
    timer = Process.send_after(self(), {:llm_timeout, ref}, request.timeout_ms)
    first_byte = Process.send_after(self(), {:llm_first_byte_timeout, ref}, request.first_byte_ms)

    %{
      state
      | llm_ref: ref,
        llm_timer: timer,
        llm_first_byte_timer: first_byte,
        llm_sent_at: System.monotonic_time(:millisecond),
        llm_host: Request.host(request),
        llm_model: request.model,
        llm_request_id: request.request_id,
        llm_gateway_id: nil,
        llm_progress: request.progress
    }
  end

  # The first byte of the reply, whatever it carried: the first-byte limit is met, and
  # the log says how long the host took. Said once; the rest of the stream is not.
  defp first_byte(%State{llm_first_byte_timer: nil} = state), do: state

  defp first_byte(%State{llm_first_byte_timer: timer} = state) do
    Process.cancel_timer(timer)
    info(state, "#{call_label(state)} first byte after #{elapsed_ms(state)} ms")
    %{state | llm_first_byte_timer: nil}
  end

  # A call the agent gave up on, at either limit: stopped, counted, and the turn failed
  # with the sentence and the limit that ended it. How far the answer came is read once
  # the task is ended, when nothing more can come.
  defp given_up(state, described, limit) do
    state = stream_ended(state, "failed", described)
    {state, stopped} = stop_llm(state)
    llm_failed(state, described, stopped, failed_call(state, limit))
  end

  defp first_byte_sentence(state),
    do: Provider.describe_error({:first_byte, state.llm_host, state.config.llm_first_byte_ms})

  # What a failed call was, as its `llm_error` says it and nothing of its content: the
  # name it was sent with, the gateway's where the answer's headers gave one, the limit
  # that ended it, and how far its answer had come (`Troupe.LLM.Progress.read/1`). The
  # limits are the agent's two timers: the transport's gap between packets is the whole
  # call's `timeout_ms` too, so the agent's timer, started first, always ends it first.
  defp failed_call(state, limit) do
    received = Progress.read(state.llm_progress)

    received
    |> Map.put("request_id", state.llm_request_id)
    |> Map.put("limit", limit)
    |> Map.put("gateway", gateway_named(state, received))
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  # The gateway's id, from the headers of the attempt that got furthest: one whose answer
  # sent nothing had no headers to give one, whatever an earlier attempt's said.
  defp gateway_named(%State{llm_gateway_id: id}, %{"received" => received})
       when is_binary(id) and received != "none",
       do: %{"request_id" => id}

  defp gateway_named(_state, _received), do: nil

  # A failed call's line names it as its gateway's operator would look it up: the
  # gateway's id where its headers gave one, else the name it was sent with, said to be
  # this system's own.
  defp stream_ended(state, "failed" = how, why) do
    info(state, "#{call_label(state)} #{how} after #{elapsed_ms(state)} ms: #{why}#{lookup(state)}")
    state
  end

  defp stream_ended(state, how, why) do
    info(state, "#{call_label(state)} #{how} after #{elapsed_ms(state)} ms: #{why}")
    state
  end

  defp lookup(state) do
    case failed_call(state, nil) do
      %{"gateway" => %{"request_id" => id}} -> "; gateway request id #{id}"
      %{"request_id" => id} -> "; our request id #{id}"
      _none -> ""
    end
  end

  defp elapsed_ms(%State{llm_sent_at: nil}), do: 0
  defp elapsed_ms(%State{llm_sent_at: sent_at}), do: System.monotonic_time(:millisecond) - sent_at

  # The call as the log names it: the budget's turn it is or will be, and whether it is
  # the summariser's rather than the agent's own. A turn preparing is named by the turn
  # alone: the flag is the last call's until the next goes out.
  defp call_label(%State{llm_summariser: true} = state), do: turn_label(state) <> " summary"
  defp call_label(state), do: turn_label(state)

  defp turn_label(state), do: "turn #{state.budget.turns + 1}"

  # Four lines a person can find in daemon.log for a turn that shows nothing: preparing,
  # asking, the first byte, and the end. At `info`, which is the daemon's level, where
  # `debug` would be dropped.
  defp info(state, words), do: Logger.info("troupe: #{state.session_id} #{State.label(state)} #{words}")

  defp terminate_children(state) do
    sup = children_sup(state)

    DynamicSupervisor.which_children(sup)
    |> Enum.each(fn {_, pid, _, _} ->
      if is_pid(pid), do: DynamicSupervisor.terminate_child(sup, pid)
    end)
  end

  # A subagent reports last, once everything it has to say is written and its state
  # announced: its parent stops it as soon as it has the result (#171).
  #
  # A child it still runs in the background is stopped first, recorded as stopped by it
  # (Decision 853): its parent stops this agent on its report, which would take the child
  # with it unrecorded.
  defp enter_done(state, reason, data, result \\ nil) do
    state = state |> clock_off() |> clear_llm() |> reclaim_run_grant() |> end_all_background("stopped")

    log(
      state,
      :agent_done,
      Map.merge(data, %{"reason" => Atom.to_string(reason), "turn" => Spend.to_json(state.turn)})
    )

    result =
      if reason == :budget_exhausted do
        log(state, :budget_exhausted, data)
        out_of_budget(state, data["limit"])
      else
        result
      end

    state = %{state | done_reason: reason, turn: %Spend{}}
    publish_state(state, :done)
    report(state, result)
    {:next_state, :done, state}
  end

  # -- profile ----------------------------------------------------------------

  # The conversation stays; the definition, its tools and its permissions are the new one's
  # from the next model call (Decision 841). `profile_switched` says what changed, for a
  # transcript to show, and who changed it; the session's listing says what it runs now.
  defp do_switch_profile(state, name, definitions, meta) do
    case Definitions.fetch(definitions, name) do
      {:ok, %Definition{} = definition} ->
        log(state, :profile_switched, switched(state, definition, meta), meta.actor)
        if state.parent == nil, do: Index.update(state.session_id, %{profile: name})
        apply_definition_budget(%{state | definitions: definitions, definition: definition})

      {:error, reason} ->
        Logger.warning("troupe: cannot switch profile: #{inspect(reason)}")
        state
    end
  end

  defp switched(state, definition, meta) do
    before = tool_names(state.definition, state.session_id)
    now = tool_names(definition, state.session_id)

    %{
      "from" => state.definition.name,
      "to" => definition.name,
      "layer" => Local.layer(definition),
      "tools_added" => now -- before,
      "tools_removed" => before -- now
    }
    |> Map.merge(command_data(meta.command_id))
  end

  defp tool_names(definition, session_id) do
    definition |> Tools.for_definition(session_id) |> Enum.map(&Tool.name/1) |> Enum.sort()
  end

  # What a switch in the log comes back to on a replay: the definition read again from its
  # file, as the switch read it, so one written after the session started is there; the
  # snapshot's own when nothing loads it any more.
  defp switch_definition(state, name) do
    fresh = Definitions.reload(state.definitions)

    case {Definitions.fetch(fresh, name), Definitions.fetch(state.definitions, name)} do
      {{:ok, definition}, _} ->
        apply_definition_budget(%{state | definitions: fresh, definition: definition})

      {_none, {:ok, definition}} ->
        apply_definition_budget(%{state | definition: definition})

      _neither ->
        state
    end
  end

  # -- goal -------------------------------------------------------------------

  # Setting the goal the session already has, or clearing one it does not, writes
  # nothing: the log records changes, and a client saying the same thing twice is not one.
  defp put_goal(%State{goal: goal} = state, goal, _actor, _command_id), do: state

  defp put_goal(state, nil, actor, command_id) do
    log(state, :goal_cleared, command_data(command_id), actor)
    %{state | goal: nil}
  end

  defp put_goal(state, text, actor, command_id) when is_binary(text) do
    log(state, :goal_set, Map.put(command_data(command_id), "text", text), actor)
    %{state | goal: text}
  end

  defp command_data(nil), do: %{}
  defp command_data(command_id), do: %{"command_id" => command_id}

  # -- effort -----------------------------------------------------------------

  # The same choice again writes nothing, as a goal set twice does.
  defp put_effort(state, change, meta) do
    before = chosen_effort(state)
    now = Map.merge(before, change)

    if now == before do
      state
    else
      data =
        for {key, value} <- now, value != nil, into: command_data(meta.command_id), do: {Atom.to_string(key), value}

      log(state, :session_effort_changed, data, meta.actor)
      %{state | effort: now.effort, temperature: now.temperature}
    end
  end

  # -- reruns -----------------------------------------------------------------

  # Beside the turn's calls that were back before the restart, which `open_batch/2` put
  # back, rather than in place of them.
  defp dispatch_reruns(state, calls) do
    ids = Enum.map(calls, fn {id, _name, _args} -> id end)

    state =
      calls
      |> Enum.map(fn {id, name, args} -> %ToolUse{id: id, name: name, input: args || %{}} end)
      |> Enum.reduce(close_children(state, calls), &dispatch_tool/2)
      |> Map.update!(:call_order, &Enum.uniq(&1 ++ ids))

    publish_state(state, :acting)
    maybe_next_turn(state, :thinking)
  end

  defp close_interrupted(state, calls) do
    state = close_children(state, calls)

    Enum.reduce(calls, state, fn {call_id, name, args}, acc ->
      result =
        Result.closed(call_id, name, "interrupted: the session stopped before this finished", "interrupted")

      log(acc, :tool_call_completed, %{
        "call_id" => call_id,
        "name" => name,
        "ok" => false,
        "closed" => "interrupted",
        "content" => result.content
      })

      call = %Call{id: call_id, name: name, args: args || %{}, result: result}

      %{
        acc
        | pending: Map.put(acc.pending, call_id, call),
          call_order: Enum.uniq(acc.call_order ++ [call_id])
      }
    end)
  end

  # A delegation a restart closes or takes up again has a child nothing starts again: its
  # path names that child alone (Decision 688), and its Node went with the tree or with
  # this agent's. It never reports and never closes what it had open, so its part of the
  # log is closed here, and the part of every agent under it: each call still open, which
  # is how every reader closes an approval or a question the call waited on, and
  # `agent_done` (Decision 693).
  defp close_children(state, calls) do
    case for({id, "delegate", _args} <- calls, do: id) do
      [] ->
        state

      delegations ->
        events = Log.replay(state.session_id)

        children =
          for %Event{type: "delegation_started", agent: agent, data: data} <- events,
              agent == state.agent_path and data["call_id"] in delegations,
              match?([_ | _], data["child_path"]),
              do: data["child_path"]

        events
        |> Enum.filter(&under?(&1.agent, children))
        |> Enum.group_by(& &1.agent)
        |> Enum.sort_by(fn {path, _events} -> -length(path) end)
        |> Enum.each(fn {path, own} -> close_child(state, path, own) end)

        state
    end
  end

  defp under?(path, children) when is_list(path),
    do: Enum.any?(children, &List.starts_with?(path, &1))

  defp under?(_path, _children), do: false

  defp close_child(state, path, events) do
    for {call_id, name, _args} <- incomplete_calls(events) do
      Log.append(state.session_id, path, :tool_call_completed, %{
        "call_id" => call_id,
        "name" => name,
        "ok" => false,
        "closed" => "interrupted",
        "content" => "interrupted: the agent that delegated this restarted before it finished"
      })
    end

    if not done?(events),
      do: Log.append(state.session_id, path, :agent_done, %{"reason" => "interrupted"})
  end

  defp done?(events) do
    last = events |> Enum.filter(&(&1.type in ["agent_done", "agent_woken"])) |> List.last()
    match?(%Event{type: "agent_done"}, last)
  end

  # -- plumbing ---------------------------------------------------------------

  defp accumulate_delta(state, %{kind: :text, text: text}) when is_binary(text) do
    %{state | llm_text: state.llm_text <> text}
  end

  defp accumulate_delta(state, %{kind: :tool_use_start, id: id, name: name}) do
    %{state | llm_tool_names: Map.put(state.llm_tool_names, id, name)}
  end

  defp accumulate_delta(state, _delta), do: state

  defp tasks(state), do: Registry.tasks(state.session_id, state.agent_path)
  defp children_sup(state), do: Registry.children_sup(state.session_id, state.agent_path)

  defp log(state, type, data, actor \\ nil) do
    {:ok, _seq} = Log.append(state.session_id, state.agent_path, type, data, actor)
    :ok
  end

  # Only ephemeral events are published from here. Everything persisted is published
  # by `Session.Log` as it is written, so subscribers see one copy of each fact, in
  # the same shape a client rebuilding from the log will see.
  defp publish(state, %{type: type, data: data}) do
    Events.publish_ephemeral(state.session_id, to_string(type), state.agent_path, data)
  end

  defp publish_state(state, state_name) do
    publish(state, %{type: :agent_state, data: summary(state, state_name)})
  end

  @doc """
  The compact projection of an agent, as a `summary` subscriber sees it.

  Plain JSON on purpose: this crosses the wire, so it carries no structs and no
  Elixir terms a third-party client would have to understand.
  """
  @spec summary(State.t(), atom()) :: map()
  def summary(%State{} = state, state_name) do
    %{
      "state" => Atom.to_string(state_name),
      "profile" => state.definition.name,
      "agent" => state.agent_path,
      "todos" => Enum.map(state.todos, &Todo.to_json/1),
      "budget" => %{
        "turns" => state.budget.turns,
        "max_turns" => state.budget.max_turns,
        "input_tokens" => state.budget.input_tokens,
        "output_tokens" => state.budget.output_tokens,
        # Every ceiling as a fraction (Decision 655), so a client can draw a gauge
        # without knowing how a limit is counted.
        "headroom" => state |> headroom() |> Headroom.to_json()
      },
      "done_reason" => state.done_reason && Atom.to_string(state.done_reason)
    }
  end

  defp reply_snapshot(from, state_name, state) do
    snapshot = %{
      state: state_name,
      agent_path: state.agent_path,
      profile: state.definition.name,
      conversation: state.conversation,
      todos: state.todos,
      goal: state.goal,
      budget: state.budget,
      done_reason: state.done_reason,
      outstanding: Enum.map(State.outstanding(state), & &1.name)
    }

    {:keep_state_and_data, [{:reply, from, snapshot}]}
  end

  # -- a root that keeps crashing ---------------------------------------------

  # The Node's limits, with the window a start again is counted in: a second longer than
  # the Node's, since a supervisor counts its restarts in whole seconds and so looks up to
  # a second further back. Longer is the side to err on: a word a start early beats none.
  defp restart_limit(opts) do
    {max_restarts, max_seconds} = Troupe.Agent.Node.intensity(opts)
    {max_restarts, (max_seconds + 1) * 1_000}
  end

  # A start after as many others as the Node allows in the window: if this one fails too,
  # the Node gives up. And a session on this machine's first start of its root, which is
  # inside the session's own start: a failure there fails that start, and nothing starts
  # it again. A pod's session is woken as its plane says, and says so its own way.
  defp last_start?({:warm, n}, {max_restarts, _window}, _opts), do: n >= max_restarts
  defp last_start?(:cold, _limit, opts), do: Keyword.get(opts, :kind, :local) == :local

  # The root's last word when it has crashed as often as its Node allows (Decision 727):
  # its turn is over and its session goes down. Straight to the log, since a start that
  # failed has no state to log through; a log that is going too loses nothing the crash
  # does not already report.
  # Said once: a root whose last word is already this failure, as every failed wake of a log
  # it cannot read would make it, is not made to say it again.
  defp crash_ended(session_id, agent_path, detail) do
    data = %{"reason" => "agent_failed", "detail" => detail}

    case List.last(Log.replay(session_id, agent_path)) do
      %Event{type: "turn_ended", data: ^data} -> :ok
      _other -> {:ok, _seq} = Log.append(session_id, agent_path, :turn_ended, data)
    end

    :ok
  catch
    :exit, _ -> :ok
  end

  defp crash_detail(kind, reason, stacktrace) do
    kind
    |> Exception.format_banner(reason, stacktrace)
    |> String.split("\n", parts: 2)
    |> hd()
    |> String.slice(0, 500)
  end

  @impl :gen_statem
  def terminate(reason, _state_name, _state) when reason in [:normal, :shutdown], do: :ok
  def terminate({:shutdown, _reason}, _state_name, _state), do: :ok

  # A root crashing in a state callback on the last start its Node allows ends the session
  # as a failed start does, and says so the same way (Decision 727): a turn it takes up
  # again after each restart crashes it again, which is the loop this ends. Counted now,
  # not at the start, since a restart older than the window no longer counts to the Node.
  def terminate(reason, _state_name, %State{parent: nil} = state) do
    {max_restarts, window} = state.restart_limit

    # `gen_statem` hands over the reason without its class, and nearly every crash is an
    # error: read as one, an Erlang error reads as its Elixir exception.
    if Log.restarts(state.session_id, state.agent_path, window) >= max_restarts,
      do: crash_ended(state.session_id, state.agent_path, crash_detail(:error, reason, []))

    :ok
  catch
    :exit, _ -> :ok
  end

  def terminate(_reason, _state_name, _state), do: :ok
end
