defmodule Troupe.Agent.Call do
  @moduledoc "One outstanding tool call, from dispatch to result."

  @enforce_keys [:id, :name, :args]
  # `note`: what a person's answer at the delegation gate changed, said to the parent
  # before its child's report (Decision 850).
  defstruct [
    :id,
    :name,
    :args,
    :task_pid,
    :monitor,
    :timer,
    :child_ref,
    :child_pid,
    :note,
    result: nil
  ]

  @type t :: %__MODULE__{
          id: String.t(),
          name: String.t(),
          args: map(),
          task_pid: pid() | nil,
          monitor: reference() | nil,
          timer: reference() | nil,
          child_ref: reference() | nil,
          child_pid: pid() | nil,
          note: String.t() | nil,
          result: Troupe.Tool.Result.t() | nil
        }
end

defmodule Troupe.Agent.State do
  @moduledoc """
  Everything one agent knows.

  This is `:gen_statem` data, not a process registry: an agent reaches other actors
  through `Troupe.Registry` and through pids it was handed, and it shares no mutable
  structure with anyone. All of it except the process-local bookkeeping
  (`pending`, `monitors`, timers) is reconstructible by replaying the agent's own
  events, which is what makes a crash recoverable.
  """

  alias Troupe.Agent.{Call, Definition, Definitions, Spend}
  alias Troupe.{Budget, Config, Workspace}
  alias Troupe.LLM.Message

  # `budget` and `turn` are given where the state is made, not defaulted here: a struct as
  # a default is built while this module compiles, which would recompile it with every
  # change to `Troupe.Budget` or `Troupe.Agent.Spend` and to everything those reach.
  @enforce_keys [
    :session_id,
    :agent_path,
    :workspace,
    :config,
    :definitions,
    :definition,
    :budget,
    :turn
  ]
  # credo:disable-for-next-line Credo.Check.Warning.StructFieldAmount
  defstruct [
    :session_id,
    :agent_path,
    :workspace,
    :config,
    :definitions,
    :definition,
    :provider,
    :parent,
    :parent_ref,
    :watcher,
    :llm_ref,
    :llm_monitor,
    :llm_timer,
    # The first-byte timer of the call in flight, `nil` once a byte came; when the call
    # went out (monotonic ms), for the log's lines; and the host it went to, for the
    # sentence a call nothing came from ends with.
    :llm_first_byte_timer,
    :llm_sent_at,
    :llm_host,
    # The model this turn asked for, kept so the response can be logged against it.
    # The answer does not always name the model that produced it, and the ledger's
    # question — what did this call cost, on what — needs both halves.
    :llm_model,
    # What a failed call says it was, for a gateway's operator to look it up by: the name
    # it was sent with, the gateway's request id where its headers gave one, and how far
    # its answer had come (`Troupe.LLM.Progress`).
    :llm_request_id,
    :llm_gateway_id,
    :llm_progress,
    :done_reason,
    :turn_mode,
    # The config bundle this session is pinned to, or `nil`. Read by the skill tool and
    # the prompt's skill lines; written into `agent_started` so a transcript says which
    # definition ran.
    :bundle,
    :budget,
    # What the turn this agent is on has cost so far: its own calls, folded, and what its
    # subagents reported, which a restart forgets as the budget does. Written on the event
    # that ends the turn, and started again after it.
    :turn,
    conversation: [],
    todos: [],
    # The task list the system prompt shows (Decision 792): `todos` as it stood when the
    # turn's input was taken or the conversation last compacted, held for the rest of the
    # turn so a rewrite changes nothing in front of the cached conversation. A
    # `todo_write`'s result says the list from then on. Folded.
    prompt_todos: [],
    # What the session is for, in a person's words (`goal_set`, `goal_cleared`). Folded,
    # and read into every prompt the root agent makes; a subagent is handed a task
    # instead and never carries one.
    goal: nil,
    # The session's own reasoning effort and temperature, as asked: held to the ceiling and
    # to what the model takes at each call (`session_effort_changed`).
    effort: nil,
    temperature: nil,
    # The last move of the session's configuration from one bundle version to another
    # (`config_upgraded`: `from`, `to`, `reason`, `by_name`), which the root's turn context
    # says once. Folded, so a restart after it still knows what it said.
    configuration: nil,
    # The GitHub repositories a pod session holds, as its last `session_repository_changed`
    # said (`repositories`, each `{repository, path, ref}`, and the change: `action`,
    # `repository`, `by_name`), which the root's turn context says. Folded; `nil` for a
    # session that never held one this way.
    repositories: nil,
    # The `/loop` whose iterations this agent takes (Decision 679), as the loop process
    # last said. Not folded: that process says it again whenever either of them restarts.
    loop: nil,
    # Who asked for the cancel being carried out, written on its `cancelled` event; set by
    # each cancel as it arrives, so one nobody named is the system's. Not folded.
    cancelled_by: nil,
    # The instruction files and the brief the last prompt was read from (Decision 706),
    # as `Troupe.Instructions.load/3` gave them: read again as each turn begins and held
    # for the rest of it (Decision 798), and the digest in here is what says whether that
    # read is news worth an `instructions_loaded` event. Not replayed: a restart reads
    # afresh and says so once. `instructions_due` says the next call reads them again: an
    # input was taken or the conversation compacted since they were read.
    instructions: nil,
    instructions_due: true,
    # Whether the root's `instructions_loaded` has said the session is under its client's
    # Local only (`Troupe.LocalOnly`): said once, and again only after it left it and came
    # back. Not replayed.
    local_only_said: false,
    # The triggers the owner turned on from this session's proposals, as the root's
    # instructions last said them (`Troupe.Session.Proposals.reruns/1`): another one makes
    # the next turn read its instructions again. Not replayed.
    reruns: [],
    # The subject of the person whose input the agent took last, which is who its turn is
    # for (`Troupe.Tool.Ctx`'s `turn_actor`): set by each input taken, `nil` for one no
    # person typed, and a subagent's given by the agent that delegated to it. Folded from
    # `user_input`, so a restarted agent names the same person.
    turn_actor: nil,
    # The MCP servers' and the person's clients' tools as this turn's first model call
    # found them (Decision 871), offered for the rest of the turn, so a server that comes
    # back with another list, a sign-in or a person's tools leaving change the tools at the
    # next turn and not in the middle of this one. `nil` until that call takes them; a turn
    # that ends, is cancelled, or an input taken, empties it.
    turn_tools: nil,
    # The skills as that call found them (`Troupe.Skills.found/3`, Decision 876), taken and
    # emptied with `turn_tools`: what the `skill` tool and the system prompt list to the
    # turn's end. Both are folded from that call's `llm_request` (`turn_hold`), so an agent
    # restarted in the middle of a turn offers what the turn began with.
    turn_skills: nil,
    # The last hold this agent wrote whole on an `llm_request` (`Troupe.Agent.Hold`), which
    # a later one that is the same names by its digest alone. Folded.
    hold_written: nil,
    # Which configuration a change to the organisation's document gave the session this
    # agent took, as its `revision` (`Troupe.Session.Organisation`), taken at a turn's start;
    # 0 for none. Not folded: a restarted agent takes what was given at its next turn.
    organisation_taken: 0,
    # Digests of the system prompt and the tools this agent's last call sent, which its
    # next call's `llm_request` is compared with (issue #465, Decision 815). Not folded: an
    # agent restarted says nothing about its first call.
    prefix: nil,
    # With `system_prompt: stable` (Decisions 815 and 863): the turn context put on the
    # conversation, by the index of the user message it goes after, and the digest of each
    # section as the conversation last carried it. Folded from each `llm_request`'s
    # `turn_context_block`, and emptied by a compaction.
    turn_context: %{},
    context_sent: %{},
    llm_text: "",
    llm_tool_names: %{},
    # What the provider has reported so far of the call in flight, and whether that call is
    # the compaction summariser's: what a call the agent gives up on is counted and priced
    # as (Decision 788).
    llm_usage: nil,
    llm_summariser: false,
    pending: %{},
    call_order: [],
    monitors: %{},
    # The subagents this agent started in the background that still run (Decision 853), by
    # the ref they report under: `%{path, pid, monitor}`. Not folded: a restart takes them
    # down with this agent's Node, and closes them.
    background: %{},
    # Their ends not yet given to the model, oldest first, each `Background.ended()`: given
    # before the next model call, as a `user_input` from `subagent`. A restart holds again
    # the ends the log has no such `user_input` for.
    child_reports: [],
    child_seq: 0,
    last_input_tokens: 0,
    # The model the last `context_status` was about: a turn on another one (or the first
    # turn of this process) says its window before it calls. Not folded: ephemeral.
    context_model: nil,
    # Dimensions already warned about (Decision 655): one `budget_warning` each.
    headroom_warned: MapSet.new(),
    # At-most-once guards for the recoveries a turn makes on its own: one more request
    # after a reply the output cap cut or that said nothing; after a prompt the provider
    # refused as too long, one compaction, and then once more with every large tool result
    # left out for `read_output`, the turn's own included. Not replayed — a restart
    # forgets them and grants the retry again, which errs towards finishing.
    truncation_retried: false,
    # The output cap the call in flight asked for, which a note about a reply it cut names
    # so the next attempt fits. Not folded: ephemeral.
    output_cap: nil,
    overflow_retried: false,
    overflow_left_out: false,
    # Why the compaction in flight was started, and what the summariser's prompt was made
    # of, for the `compacted` event; and for one a person asked for, who and under which
    # `command_id`.
    compact_reason: nil,
    compact_prompt: nil,
    compact_command: nil,
    # The log's head when the summariser was asked: nothing joins the conversation while it
    # compacts, so the summary and what it keeps stand for the agent's events through it.
    compact_head: nil,
    # The output cap the summariser's call in flight was sent with, and whether it is the
    # second ask after a summary the cap cut off: a summary is asked again once.
    compact_cap: nil,
    compact_asked_again: false,
    # Whether the next call's prompt says if the last compaction helped, and whether
    # compacting is held because it did not: what it left was still over the threshold, so
    # it would have compacted again before every call. Let go once a prompt is under it.
    # Folded from `compacted`, `llm_response` and the `config_note` that said so.
    compaction_check: false,
    compaction_held: false,
    # How many messages at the head of the conversation are behind: up to the model's last
    # reply in what the last compaction kept, so a result it had not answered yet is not
    # among them, or the whole conversation once a prompt too long for the window was sent
    # again with the turn's own large results left out. A large tool result among them is
    # sent as a stub naming its `read_output` call. Folded from `compacted`, and from the
    # `llm_request` whose `behind` moved it.
    compacted_through: 0,
    # The budget question (Decision 660): the `call_id` of the one outstanding, the task
    # waiting on its answer, how many have been asked (the id is that count, so a replay
    # asks again under the same id), and which limit it is about, which is the one
    # `always` lifts (Decision 687). All but the task are folded. The failure guard's
    # question (below) waits in the same place, since only one question at a time
    # stands between an agent and its next model call.
    budget_ask_pending: nil,
    budget_ask_task: nil,
    budget_asks: 0,
    budget_ask_limit: nil,
    # What the budget question was answered with for this run alone (Decision 699), by
    # limit: given back at the turn's end, so the next one asks again. Folded.
    budget_run_grant: %{},
    # The calls of this agent, and of the agents under it, waiting on a person right now:
    # an approval or a question. The wall clock counts working time, so it stands still
    # while any of these waits and runs again when the last is answered. Not folded: a
    # restart starts the clock afresh, and a turn's start and end clear what a killed
    # task left behind.
    person_waits: MapSet.new(),
    # The failure guard (Decision 687): failures in a row of each tool, by name, which a
    # success of that tool clears; and the questions it has asked, and what the one
    # outstanding is about, `{tool, failures}`. The counts are not replayed — a restart
    # forgets them, as it does the retry guards above — but a question still owed is.
    tool_failures: %{},
    failure_asks: 0,
    failure_ask: nil,
    compact_resume: :idle,
    # The parts a `finish` of this turn gave (Decision 847), reported once the turn's other
    # calls are back; a summary alone when it came off a log from before the parts.
    finish_summary: nil,
    fake: nil,
    # Inputs that arrived mid-turn and have been announced as `input_queued`. Needed
    # because `gen_statem` re-delivers a postponed event on *every* state change, and
    # `thinking -> acting` is a state change: without this, one queued input would be
    # announced once per transition until the agent finally took it.
    queued: MapSet.new(),
    # The person's own commands (`user_shell`, Decision 813) the root has not yet given
    # its model, as the notes it will give it before its next call. Folded: a `user_shell`
    # adds one, the `user_input` from `shell` that carried them clears them.
    shell_notes: [],
    # The run ids of the person's commands this agent has a `user_shell` for, live or
    # replayed: a runner that calls again after a restart is answered, not logged twice.
    shell_runs: MapSet.new(),
    # How often this agent may start again within how many milliseconds before its Node
    # gives up (Decision 727), for a crash to tell whether it is the one that ends it.
    restart_limit: {3, 6_000}
  ]

  @type t :: %__MODULE__{
          session_id: String.t(),
          agent_path: [String.t()],
          workspace: Workspace.t(),
          config: Config.t(),
          definitions: Definitions.t(),
          definition: Definition.t(),
          provider: module() | nil,
          parent: pid() | nil,
          parent_ref: reference() | nil,
          watcher: pid() | nil,
          llm_ref: reference() | nil,
          llm_monitor: reference() | nil,
          llm_timer: reference() | nil,
          llm_first_byte_timer: reference() | nil,
          llm_sent_at: integer() | nil,
          llm_host: String.t() | nil,
          llm_model: String.t() | nil,
          llm_request_id: String.t() | nil,
          llm_gateway_id: String.t() | nil,
          llm_progress: Troupe.LLM.Progress.t() | nil,
          done_reason: atom() | nil,
          turn_mode: :normal | :question | :loop | nil,
          bundle: map() | nil,
          budget: Budget.t(),
          conversation: [Message.t()],
          todos: [Troupe.Todo.t()],
          prompt_todos: [Troupe.Todo.t()],
          goal: String.t() | nil,
          configuration: map() | nil,
          repositories: map() | nil,
          loop: String.t() | nil,
          cancelled_by: Troupe.Protocol.Event.Actor.t() | nil,
          turn_actor: String.t() | nil,
          turn_tools: [Troupe.Tool.handle()] | nil,
          turn_skills: Troupe.Skills.found() | nil,
          hold_written: Troupe.Agent.Hold.json() | nil,
          prefix: %{system: binary(), tools: binary()} | nil,
          turn_context: %{optional(non_neg_integer()) => String.t()},
          context_sent: %{optional(String.t()) => String.t()},
          llm_text: String.t(),
          llm_tool_names: %{optional(String.t()) => String.t()},
          llm_usage: Troupe.LLM.Usage.t() | nil,
          llm_summariser: boolean(),
          pending: %{optional(String.t()) => Call.t()},
          call_order: [String.t()],
          monitors: %{optional(reference()) => term()},
          background: %{optional(reference()) => map()},
          child_reports: [Troupe.Agent.Background.ended()],
          child_seq: non_neg_integer(),
          last_input_tokens: non_neg_integer(),
          context_model: String.t() | nil,
          turn: Spend.t(),
          truncation_retried: boolean(),
          output_cap: pos_integer() | nil,
          overflow_retried: boolean(),
          overflow_left_out: boolean(),
          compact_reason: String.t() | nil,
          compact_prompt: map() | nil,
          compact_command: {Troupe.Protocol.Event.Actor.t() | nil, String.t() | nil} | nil,
          compact_head: non_neg_integer() | nil,
          compact_cap: pos_integer() | nil,
          compact_asked_again: boolean(),
          compaction_check: boolean(),
          compaction_held: boolean(),
          compacted_through: non_neg_integer(),
          budget_ask_pending: String.t() | nil,
          budget_ask_task: pid() | nil,
          budget_asks: non_neg_integer(),
          budget_ask_limit: Budget.exhaustion() | nil,
          budget_run_grant: %{optional(Budget.exhaustion()) => pos_integer()},
          person_waits: MapSet.t(),
          tool_failures: %{optional(String.t()) => pos_integer()},
          failure_asks: non_neg_integer(),
          failure_ask: {String.t(), pos_integer()} | nil,
          compact_resume: :idle | :thinking,
          finish_summary: %{String.t() => String.t()} | nil,
          fake: pid() | atom() | nil,
          queued: MapSet.t(String.t()),
          shell_notes: [String.t()],
          shell_runs: MapSet.t(String.t()),
          restart_limit: {pos_integer(), pos_integer()}
        }

  @doc "This agent's name for logs and labels: `root` or `root/explore#1`."
  @spec label(t()) :: String.t()
  def label(%__MODULE__{agent_path: path}), do: Enum.join(path, "/")

  @doc "Depth below the root. The root is 0."
  @spec depth(t()) :: non_neg_integer()
  def depth(%__MODULE__{agent_path: path}), do: length(path) - 1

  @doc "Whether this agent reports to a parent rather than to the user."
  @spec subagent?(t()) :: boolean()
  def subagent?(%__MODULE__{parent: parent}), do: is_pid(parent)

  @doc "The subagents this agent runs in the background, as `root/general#1`, in order."
  @spec background_paths(t()) :: [String.t()]
  def background_paths(%__MODULE__{background: background}),
    do: background |> Map.values() |> Enum.map(&Enum.join(&1.path, "/")) |> Enum.sort()

  @doc "Every call whose result has not arrived."
  @spec outstanding(t()) :: [Call.t()]
  def outstanding(%__MODULE__{pending: pending}) do
    pending |> Map.values() |> Enum.filter(&is_nil(&1.result))
  end

  @doc "Results for the finished turn, in the order the model asked for them."
  @spec ordered_results(t()) :: [Troupe.Tool.Result.t()]
  def ordered_results(%__MODULE__{pending: pending, call_order: order}) do
    Enum.flat_map(order, fn id ->
      case Map.get(pending, id) do
        %Call{result: %{} = result} -> [result]
        _ -> []
      end
    end)
  end

  @doc """
  Clear per-turn tool bookkeeping once the results have been folded in.

  `finish_summary` is part of it: the summary a `finish` gave belongs to the calls it was
  made among. Left behind by a turn that finished, or by one a cancel stopped, it ended the
  next tool turn at once, before the model saw its results.
  """
  @spec clear_calls(t()) :: t()
  def clear_calls(%__MODULE__{} = state) do
    monitors =
      Enum.reduce(state.pending, state.monitors, fn {_id, call}, acc ->
        if call.monitor, do: Map.delete(acc, call.monitor), else: acc
      end)

    %{state | pending: %{}, call_order: [], monitors: monitors, finish_summary: nil}
  end

  @doc "Register a monitor so a `:DOWN` can be attributed to what it was watching."
  @spec watch(t(), reference(), term()) :: t()
  def watch(%__MODULE__{} = state, monitor, tag) do
    %{state | monitors: Map.put(state.monitors, monitor, tag)}
  end

  @spec unwatch(t(), reference()) :: t()
  def unwatch(%__MODULE__{} = state, monitor) do
    %{state | monitors: Map.delete(state.monitors, monitor)}
  end
end
