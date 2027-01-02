defmodule Troupe.Worker.Session.Manager do
  @moduledoc """
  One process per *active* session on this pod. Nothing at all per dormant one.

  That asymmetry is the design. A worker is expected to be responsible for tens of
  thousands of sessions and to have almost all of them dormant at any moment, so a
  dormant session must cost no process, no timer and no cached bytes — only a row in the
  plane. Everything a dormant session is lives in object storage, and activation is the
  only path back.

  The manager is also where a session's serialisation comes from. Two clients activating
  the same session at the same moment reach the same registered process, and the second
  gets the tree the first started rather than a second tree over the same log. Across
  pods that is the plane's job; within one it is this.

  ## Order of operations, and why

  Dormancy is: record it, seal, stop the tree, archive, upload, report, erase. Sealing
  before stopping is what keeps the last turn; stopping before archiving is what keeps
  the archive from being torn halfway through a file write; erasing last is what makes
  the erase safe, because by then every byte of it is in object storage under a key the
  plane cannot read.

  ## What the plane is told while a session runs

  Five facts that are lifecycle rather than content: `status` (`idle`, `thinking`,
  `acting`, `waiting` when an approval or a question is pending or the root has stopped
  to ask one, `done`, `interrupted`),
  the `done_reason`, the `failed_reason` when the harness stopped the root's last turn
  (`turn_ended`'s `reason`: `tool_failures`, `agent_failed`) until another one starts,
  how many approvals and questions are pending, and the cost so far.
  They go out as `session.status` notifications on change, at most twice a second per
  session, the cost alone as calls are folded at most once every five seconds, so a row
  does not say what a session cost before a subagent's calls until its root moves, and
  again in the dormancy report — which is what lets the plane list a review
  queue without ever reading a log. Nothing about *what* the agent is doing crosses: not
  the tool, not the todo, not a word of any message. One thing a trigger's run says, and no
  other session: its root's finish in parts (`summary`, `ran`, `passed`, `unverified`,
  `needs`) once it reports one, never for a sensitive session, which the plane keeps on the
  run's record because the run's session is temporary and the finish is what the session
  the trigger came from is handed.

  Three moments go out as they happen, one `session.lifecycle` report each, for the plane
  to tell the session's person (#1345): `waiting` when an approval or a question is asked
  (`reason` `approval` or `question`), `turn_ended` when the root's turn ends (`reason` the
  harness's, or none), and `loop_stopped` (`reason` the loop's). Not debounced, since a
  status report can fold a turn that ended and began again into none. Each carries a `key`
  naming the occurrence, the call's id or the event's sequence, so an ask asked again under
  the same id when the session wakes is one occurrence to the plane. A turn the root ends
  inside a loop is not reported, the loop's end is; one that failed is, since the loop
  stops with it.
  """

  use GenServer, restart: :temporary

  alias Troupe.ObjectStore
  alias Troupe.Protocol.{Event, Text, Words}
  alias Troupe.Session.{Actions, Log, Sensitive}
  alias Troupe.Session.Summary
  alias Troupe.Sessions.{Cipher, Storage}
  alias Troupe.Sessions.{Context, Sealer}
  alias Troupe.Worker.Cache
  alias Troupe.Worker.Connections
  alias Troupe.Worker.{GitCredentials, GitHub}
  alias Troupe.Worker.MCPCalls
  alias Troupe.Worker.Session.{ArtifactStates, Clone, Repositories, Restore, Workspace}
  alias Troupe.Worker.Sessions
  alias Troupe.Worker.Usage

  require Logger

  # How long a session rests with nothing to do before it sleeps, where the activation
  # names no `:dormant_after_ms`: the plane sends the team's idle timeout with every
  # activation, so this is for a plane from before it did, and for a pod with no plane.
  # Long enough that a person who stepped away finds their session where they left it,
  # short enough that a pod full of abandoned sessions empties itself.
  @dormant_after_ms 10 * 60 * 1000
  # How often a running session's workspace is archived. The event log is sealed every
  # sixty seconds, which bounds what a lost volume costs in *history*; this bounds what
  # it costs in *files*. Less often than sealing because a workspace archive is the whole
  # tree rather than the events since the last one, and skipped entirely when nothing has
  # changed.
  @archive_every_ms 5 * 60 * 1000
  # How many of the symlinks a restore left out the session is told of by name.
  @left_out_named 5
  # The least time between two status notifications for one session. An agent moves
  # `thinking -> acting -> thinking` several times a second on a fast tool, and the
  # plane's row does not need to see each of them.
  @status_debounce_ms 500
  # The least time between two reports that say only what the session has cost since. A
  # subagent's calls, or a long turn's, move the cost while the root's lifecycle stands
  # still, and the row said what the session cost before them until it moved; per call
  # would be a report for every model call of a busy session.
  @cost_report_ms 5_000
  @spends ~w(llm_response compacted llm_error compaction_failed)
  # The parts of a finish a trigger's run reports, a delegation's finish's.
  @finish_parts ~w(summary ran passed unverified needs)

  defstruct [
    :session_id,
    :context,
    :workspace,
    :sealer,
    :session_pid,
    :session_ref,
    # A raise of the session's configuration asked while its agents worked: the options
    # its tree is started again with when the root next comes to rest.
    :pending_raise,
    :report,
    :opts,
    :idle_timer,
    :error,
    :restored,
    :archive_timer,
    :archived_fingerprint,
    :status_timer,
    :cost_timer,
    :last_status,
    status: :new,
    activated_at: nil,
    dormant_after_ms: @dormant_after_ms,
    status_dirty: false,
    lifecycle: %{
      state: "idle",
      done_reason: nil,
      # The limit that ended the root and its size, `agent_done`'s `limit` and `amount`.
      done_limit: nil,
      failed_reason: nil,
      interrupted: false,
      approvals: %{},
      questions: %{},
      agent: nil,
      # The session's mark once it is sensitive, `session_marked_sensitive`'s data.
      sensitive: nil,
      # Whether a loop runs, whose turns are its own business: its end is the news.
      looping: false,
      # The root's last finish in parts, `agent_done`'s `report`, where it reported one.
      finish: nil
    },
    # Every agent's calls, counted by server and tool, which a trigger's run reports.
    actions: Actions.new()
  ]

  # -- api --------------------------------------------------------------------

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    session_id = Keyword.fetch!(opts, :session_id)
    GenServer.start_link(__MODULE__, opts, name: Sessions.via(session_id))
  end

  @doc "Block until the session is up, or say why it is not."
  @spec await(pid(), timeout()) :: {:ok, map()} | {:error, term()}
  def await(pid, timeout \\ 120_000), do: GenServer.call(pid, :await, timeout)

  @doc "Seal, archive, report, erase, and go away."
  @spec go_dormant(pid(), timeout()) :: {:ok, map()} | {:error, term()}
  def go_dormant(pid, timeout \\ 120_000), do: GenServer.call(pid, :go_dormant, timeout)

  @doc "What this session is doing, for the heartbeat and for tests."
  @spec status(pid()) :: map()
  def status(pid), do: GenServer.call(pid, :status)

  @doc """
  The seq of an archive holding the files as they were at `from` or after: the oldest one
  stored there, or one stored now where there is none.
  """
  @spec keep(pid(), non_neg_integer()) :: {:ok, non_neg_integer()} | {:error, term()}
  def keep(pid, from), do: GenServer.call(pid, {:keep, from}, 120_000)

  @doc """
  Tell a session it has been fenced.

  A pod that was presumed lost comes back believing it still owns a session the plane
  has already moved. It must stop: no more events, no more seals, and the local cache
  gone, because that cache is plaintext session content for a session this pod is no
  longer allowed to hold.
  """
  @spec fence(pid(), pos_integer()) :: :ok
  def fence(pid, epoch), do: GenServer.call(pid, {:fence, epoch}, 60_000)

  @doc """
  Start the session's tree again here, over the same log and workspace, with `opts` over
  the ones it was activated with: its owner raised its configuration to another bundle
  version (`:bundle`, with the rules and memory the plane read again).

  At once when no agent of the tree is working (`interrupted` is at rest): `{:ok,
  :restarted}`. Otherwise the raise is kept and applied when the root next comes to rest,
  and the answer is `{:ok, {:pending, status}}`. A tree that does not come back takes the
  session to sleep, so its next wake applies the raise the plane still owes.
  """
  @spec restart(pid(), keyword(), timeout()) ::
          {:ok, :restarted | {:pending, String.t()}} | {:error, term()}
  def restart(pid, opts, timeout \\ 120_000), do: GenServer.call(pid, {:restart, opts}, timeout)

  @doc """
  What to tell the plane about an activation that failed, or `nil` for one it should
  simply try again (Decision 661).

  A tree that cannot be put back because the directory the session was recorded in is
  gone is not a storage blip: said once, so the plane parks the session read-only rather
  than every client that opens it meeting the same failure. Every other failure — a
  stale epoch, storage or a key manager that did not answer — is the plane's to retry or
  refuse as it already does, and gets no report.
  """
  @spec unrestorable_report(String.t(), term()) :: map() | nil
  def unrestorable_report(session_id, {:not_a_directory, path}) do
    %{
      "type" => "session.unrestorable",
      "session_id" => session_id,
      "reason" => "workspace_gone",
      "detail" => to_string(path)
    }
  end

  def unrestorable_report(_session_id, _reason), do: nil

  # A file the pod could not write: its volume is full, read-only, or not its own.
  @unwritable [:eacces, :eperm, :erofs, :enospc, :edquot]

  @doc """
  What kind of failure an activation met, and a sentence that says it to a person.

  The plane keeps a session it could not wake waiting with this on its row, waits longer
  between each try, and parks one after a few tries where the class says another try
  cannot go differently: `restore_refused` (the workspace archive would not unpack) and
  `decrypt_failed` (a sealed object would not open under the session's key). The others
  may: `object_missing` (an object the session needs is not in storage, which an outage of
  storage can also look like), `workspace_unwritable` (the pod could not write the
  workspace), and `other`, which is every failure not named here, an unreachable store or
  key manager among them.
  """
  @spec failure(term()) :: {String.t(), String.t()}
  def failure({:unreadable_segment, _key, reason}) when reason in [:invalid, :unknown_format],
    do: {"decrypt_failed", "a part of its history would not decrypt"}

  def failure({:unreadable_segment, _key, :not_found}),
    do: {"object_missing", "a part of its history is missing from storage"}

  def failure(reason) when reason in [:invalid, :unknown_format],
    do: {"decrypt_failed", "its workspace archive would not decrypt"}

  def failure(:not_found), do: {"object_missing", "its workspace archive is missing from storage"}

  def failure({:not_a_directory, path}),
    do: {"workspace_unwritable", "the directory it was recorded in, #{path}, is gone"}

  def failure(%File.Error{reason: reason, path: path}) when reason in @unwritable,
    do: {"workspace_unwritable", "the pod could not write #{path}: #{:file.format_error(reason)}"}

  # What `:erl_tar` answers for an entry it could not unpack: a path it could not write, or
  # an entry it refuses.
  def failure({name, reason}) when is_list(name) and reason in @unwritable,
    do: {"workspace_unwritable", "the pod could not write #{name}: #{:file.format_error(reason)}"}

  def failure({name, _reason} = refused) when is_list(name),
    do:
      {"restore_refused",
       "its workspace archive could not be unpacked: #{:erl_tar.format_error(refused)}"}

  def failure({:object_store_unreachable, endpoint, _reason}),
    do: {"other", "the pod could not reach object storage at #{endpoint}"}

  def failure({:kms_unreachable, address, _reason}),
    do: {"other", "the pod could not reach the key manager at #{address}"}

  # A manager that crashed on the way: the exception it raised, where it raised one.
  def failure({:activation_failed, {{%{__exception__: true} = exception, _stack}, _call}}),
    do: failure(exception)

  def failure(%{__exception__: true} = exception),
    do: {"other", Text.cut(Exception.message(exception), 400)}

  def failure(reason),
    do: {"other", Text.cut("the pod could not start it: #{inspect(reason)}", 400)}

  # -- server -----------------------------------------------------------------

  @impl GenServer
  def init(opts) do
    session_id = Keyword.fetch!(opts, :session_id)
    Process.set_label("troupe session #{session_id}")
    Process.flag(:trap_exit, true)

    state = %__MODULE__{
      session_id: session_id,
      report: Keyword.get(opts, :report, fn _ -> :ok end),
      opts: opts,
      dormant_after_ms: Keyword.get(opts, :dormant_after_ms, @dormant_after_ms)
    }

    {:ok, state}
  end

  @impl GenServer
  # The restore happens on the first `await` rather than in `init/1` or a continue, so
  # that the caller who asked for it is the one who hears how it went. A manager that
  # failed before anyone called it could only report `:noproc`, which says nothing about
  # why — and "why" is the difference between a storage blip worth retrying and a stale
  # epoch that must never be retried.
  def handle_call(:await, _from, %__MODULE__{status: :new} = state) do
    case restore(state) do
      {:ok, state} ->
        Troupe.subscribe(state.session_id)
        usage_follow(state)
        state = state |> seed_lifecycle() |> status_changed() |> touch() |> schedule_archive()
        {:reply, {:ok, summary(state)}, state}

      {:error, reason} ->
        {class, _sentence} = failure(reason)

        Logger.error(
          "troupe worker: could not activate #{state.session_id} (#{class}): #{inspect(reason)}"
        )

        if report = unrestorable_report(state.session_id, reason), do: state.report.(report)
        {:stop, :normal, {:error, reason}, %{state | status: :failed, error: reason}}
    end
  end

  def handle_call(:await, _from, %__MODULE__{status: :active} = state) do
    {:reply, {:ok, summary(state)}, state}
  end

  def handle_call(:await, _from, %__MODULE__{status: :failed} = state) do
    {:reply, {:error, state.error}, state}
  end

  def handle_call(:status, _from, state), do: {:reply, summary(state), state}

  def handle_call({:keep, from}, _from, %__MODULE__{status: :active} = state) do
    {answer, state} = kept_from(state, from)
    {:reply, answer, state}
  end

  def handle_call({:keep, _from}, _caller, state),
    do: {:reply, {:error, {:not_active, state.status}}, state}

  def handle_call(:go_dormant, _from, %__MODULE__{status: :active} = state) do
    {:stop, :normal, dormancy(state), state}
  end

  def handle_call(:go_dormant, _from, state),
    do: {:reply, {:error, {:not_active, state.status}}, state}

  # Never inside a turn: a tree stopped while an agent thinks or runs a tool would lose
  # what it was doing. A command an attached client sends meanwhile waits for this call,
  # as it waits for a wake (`Sessions.running/1` awaits the manager), and then reaches
  # the new tree.
  def handle_call({:restart, opts}, _from, %__MODULE__{status: :active} = state) do
    if busy?(state.session_id) do
      status = lifecycle_status(state.lifecycle)
      {:reply, {:ok, {:pending, status}}, %{state | pending_raise: opts}}
    else
      case restart_tree(state, opts) do
        {:ok, state} ->
          {:reply, {:ok, :restarted}, state}

        {:error, reason, state} ->
          dormancy(state)
          {:stop, :normal, {:error, reason}, state}
      end
    end
  end

  def handle_call({:restart, _opts}, _from, state),
    do: {:reply, {:error, {:not_active, state.status}}, state}

  def handle_call({:fence, epoch}, _from, state) do
    if state.context && epoch > state.context.epoch do
      Logger.warning(
        "troupe worker: #{state.session_id} fenced at epoch #{epoch}, was #{state.context.epoch}"
      )

      discard(state)
      {:stop, :normal, :ok, state}
    else
      {:reply, :ok, state}
    end
  end

  @impl GenServer
  def handle_info(:idle, %__MODULE__{status: :active} = state) do
    if busy?(state.session_id) do
      {:noreply, touch(state)}
    else
      dormancy(state, never_ran(state))
      {:stop, :normal, state}
    end
  end

  # A card that could start a rerun is in the session: its files are stored now, so the yes
  # finds them without waiting for the next periodic archive.
  def handle_info(:keep, %__MODULE__{status: :active} = state) do
    {_stored, state} = keep_files(state)
    {:noreply, state}
  end

  def handle_info(:keep, state), do: {:noreply, state}

  def handle_info({:troupe_event, _session_id, event}, state) do
    {:noreply, state |> observe(event) |> raise_at_rest() |> touch()}
  end

  # The raise kept while the tree worked, now that its root came to rest. Asked again,
  # because an input may have started another turn since: then it waits for that one.
  def handle_info(:raise_now, %__MODULE__{status: :active, pending_raise: opts} = state)
      when is_list(opts) do
    if busy?(state.session_id) do
      {:noreply, state}
    else
      case restart_tree(state, opts) do
        {:ok, state} ->
          {:noreply, touch(state)}

        {:error, reason, state} ->
          Logger.error("troupe worker: could not raise #{state.session_id}: #{inspect(reason)}")
          dormancy(state)
          {:stop, :normal, state}
      end
    end
  end

  def handle_info(:raise_now, state), do: {:noreply, state}

  # What the session has cost since the last report, said if it moved: a lifecycle report
  # in between said it already, and then this says nothing.
  def handle_info(:cost_tick, state), do: {:noreply, status_changed(%{state | cost_timer: nil})}

  def handle_info(:status_tick, state) do
    state = %{state | status_timer: nil}
    {:noreply, if(state.status_dirty, do: flush_status(state), else: state)}
  end

  # A periodic workspace archive, so losing the volume costs at most one interval of
  # files rather than every file. Skipped when the tree has not changed, which is the
  # common case for a session somebody is reading rather than working in.
  def handle_info(:archive, %__MODULE__{status: :active} = state) do
    fingerprint = fingerprint(state.workspace)

    state =
      if fingerprint == state.archived_fingerprint do
        state
      else
        sealed = Sealer.status(state.sealer)
        archive(state, sealed.sealed_through)
        %{state | archived_fingerprint: fingerprint}
      end

    {:noreply, schedule_archive(state)}
  end

  def handle_info(:archive, state), do: {:noreply, state}

  def handle_info({:EXIT, pid, _reason}, %__MODULE__{sealer: pid} = state) do
    {:noreply, %{state | sealer: nil}}
  end

  # The tree stopped without being asked to: a root that crashed as often as its Node
  # allows takes its session down, to come back dormant from its log (Decision 727). On a
  # pod that is this going dormant, now rather than when the idle timer next looks, so the
  # slot and the budget slice go back and nobody is told the session is up. A report the
  # debounce still holds goes first: it says how the turn ended, and a trigger's target is
  # told from a status report, not from the dormancy one.
  def handle_info(
        {:DOWN, _ref, :process, pid, _reason},
        %__MODULE__{status: :active, session_pid: pid} = state
      ) do
    state = if state.status_dirty, do: flush_status(%{state | status_timer: nil}), else: state
    dormancy(state)
    {:stop, :normal, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, state) do
    # Give up the registered name here rather than leaving it to the registry's monitor,
    # so that a caller who waited for this process to go can trust the registry.
    Sessions.unregister(state.session_id)

    # No agent runs on without a sealer: a tree this manager still holds as it goes, which
    # only a crash leaves (every stop it is asked for takes the tree down first), goes with
    # it, before the sealer, so what the tree wrote on its way down is sealed. Nothing
    # restarts a manager once its session is up, so there is nobody to take the tree up.
    if state.session_pid && Process.alive?(state.session_pid), do: stop_tree(state.session_id)

    # A linked process does not die of a normal exit, so the sealer is stopped by name
    # rather than left to a link signal that would never arrive.
    if state.sealer && Process.alive?(state.sealer) do
      GenServer.stop(state.sealer, :normal, 60_000)
    end

    # The key-manager token this session's person-mode servers were reaching through.
    # Held for the life of the session and no longer, exactly as the data key is.
    Connections.forget(state.session_id)
    # And its GitHub tokens and tools, for the same reason.
    GitCredentials.forget(state.session_id)
    GitHub.forget(state.session_id)

    :ok
  end

  # A crash report prints the state and the last message. The state holds the session's
  # context, data key and all, and the options the session was started with, which can hold
  # a context or a key manager's sign-in: the key is redacted and the options are named.
  @impl GenServer
  def format_status(status) do
    status
    |> Map.replace_lazy(:state, fn
      %__MODULE__{} = state ->
        %{state | context: redacted(state.context), opts: names(state.opts)}

      state ->
        state
    end)
    |> Map.replace_lazy(:message, fn
      {:restart, opts} -> {:restart, names(opts)}
      message -> message
    end)
  end

  defp redacted(%Context{} = context), do: Context.redacted(context)
  defp redacted(context), do: context

  defp names(opts) when is_list(opts), do: for({key, _value} <- opts, do: key)
  defp names(opts), do: opts

  @doc """
  Stop the tree of a session no manager holds, without the dormancy marker: the session
  did not sleep, and its log and workspace stay for its next activation.
  """
  @spec stop_tree(String.t()) :: :ok
  def stop_tree(session_id) do
    _ = Troupe.stop_session(session_id, dormant: false)
    :ok
  catch
    :exit, _gone -> :ok
  end

  # -- activation -------------------------------------------------------------

  defp restore(state) do
    opts = state.opts

    with {:ok, context} <- context(opts),
         :ok <- check_epoch(context),
         root = Restore.workspace_root(context, opts),
         {:ok, log, sealer, session, tree} <- put_back(state, context, root) do
      # The session records that it came back. A reader who was subscribed the whole
      # time sees a gap in wall-clock time and nothing else without this.
      Log.append(context.session_id, ["root"], :session_activated, %{
        "epoch" => Integer.to_string(context.epoch),
        "pod" => System.get_env("HOSTNAME")
      })

      left_out_note(context.session_id, tree.left_out)

      record_upgrade(context.session_id, Keyword.get(opts, :bundle))

      # The repositories beside the one at the root, cloned where their directories are
      # missing and taken away where the list no longer has them, and the root told.
      :ok = Repositories.settle(context.session_id, root, Repositories.of_opts(opts))

      # What the session's artifacts' pages saved, as the plane holds it now.
      :ok = ArtifactStates.lay_down(root, Keyword.get(opts, :artifact_states))

      # Watched, because the tree can stop under this process as well as by its hand.
      ref = Process.monitor(session.pid)

      {:ok,
       %{
         state
         | context: context,
           workspace: root,
           sealer: sealer,
           session_pid: session.pid,
           session_ref: ref,
           status: :active,
           restored: log,
           activated_at: System.system_time(:millisecond)
       }}
    end
  end

  # The part of an activation that writes to the pod: the log, then the workspace, then
  # the sealer and the actor tree over them. The log and the workspace are plaintext, and
  # when a later step failed they stayed until the session was next activated here or
  # went dormant here, which for a session that goes on to run on another pod is never.
  # So a failure from here on, returned or raised, takes away what this activation put
  # there. What it found is left: a log a reader restored and may still be serving, or a
  # workspace a pod that stopped without putting the session to sleep left behind, which
  # may hold files no archive has. The pod's cache is sealed bytes the activation only
  # read, and stays.
  defp put_back(state, context, root) do
    # Under the lock a reader writes its log under, and this manager holds the session's
    # name by now: a reader that was writing the log as it registered has finished, and its
    # log is found; one that looks after it finds the name taken and writes nothing.
    found = Restore.with_log(context.session_id, fn -> found(context, root) end)

    # A token a previous activation here held is not this one's: the next use asks the
    # plane for a new one, which is how an activation refreshes it.
    GitCredentials.forget(context.session_id)
    # A session holding a repository has the fix loop's tools, and one without has none.
    GitHub.hold(context.session_id, Repositories.of_opts(state.opts))

    try do
      with {:ok, log} <- Restore.events(context, root),
           {:ok, tree} <- Restore.workspace(context, root),
           # A session created with a repository, waking to an empty tree, starts from it.
           :ok <- Clone.ensure(context.session_id, root, tree, state.opts),
           {:ok, sealer} <- start_sealer(state, context, log),
           {:ok, session} <- start_tree(context, root, state.opts) do
        {:ok, log, sealer, session, tree}
      end
    else
      {:ok, _log, _sealer, _session, _tree} = restored ->
        restored

      failed ->
        forget(context, root, found)
        failed
    catch
      kind, reason ->
        forget(context, root, found)
        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  # The session's tree, started over the log and the workspace; or, where a tree of it runs
  # here already, that one: one whose manager went before its activation was answered (a
  # crash, a kill) leaves the tree up and the session's name taken, and the next activation
  # is answered with it, as `Troupe.activate/2` answers a session another command woke
  # first.
  defp start_tree(context, root, opts) do
    case Restore.start(context, root, opts) do
      {:error, {:already_started, pid}} = taken ->
        if Process.alive?(pid),
          do: {:ok, %{id: context.session_id, pid: pid, workspace: nil}},
          else: taken

      started ->
        started
    end
  end

  # The tree stopped and started again on this pod over the log and the workspace it left,
  # which stay where they are; so do the sealer and every subscription, which follow the
  # session by its id rather than its tree. Unwatched first, so its stop is not read as a
  # crash; stopped without the dormancy marker, since the session never slept. The move is
  # written once the new tree is up, as an activation writes it.
  defp restart_tree(state, opts) do
    if state.session_ref, do: Process.demonitor(state.session_ref, [:flush])
    _ = Troupe.stop_session(state.session_id, dormant: false)
    opts = Keyword.merge(state.opts, opts)
    state = %{state | opts: opts, pending_raise: nil, session_pid: nil, session_ref: nil}

    case Restore.start(state.context, state.workspace, opts) do
      {:ok, session} ->
        record_upgrade(state.session_id, Keyword.get(opts, :bundle))
        ref = Process.monitor(session.pid)
        state = %{state | session_pid: session.pid, session_ref: ref}
        {:ok, state |> seed_lifecycle() |> status_changed()}

      {:error, reason} ->
        {:error, reason, state}
    end
  catch
    kind, reason -> {:error, {kind, reason}, state}
  end

  # A raise is owed and the root has just come to rest: it is applied from the mailbox,
  # after this event, so the turn's last events are written first.
  defp raise_at_rest(%__MODULE__{pending_raise: opts} = state) when is_list(opts) do
    if lifecycle_status(state.lifecycle) in ["idle", "done", "interrupted"],
      do: send(self(), :raise_now)

    state
  end

  defp raise_at_rest(state), do: state

  # An empty directory holds nothing to keep.
  defp found(context, root) do
    %{
      log: File.exists?(log_dir(context, root)),
      workspace: File.exists?(root) and File.ls(root) != {:ok, []}
    }
  end

  defp forget(context, root, found) do
    unless found.log do
      Restore.with_log(context.session_id, fn -> File.rm_rf(log_dir(context, root)) end)
    end

    unless found.workspace, do: Workspace.erase(root)
    :ok
  end

  # The symlinks the restore left out, said in the session as what its workspace came back
  # without. Once: a link left out is not in the tree, so the next archive does not hold
  # it and no later wake says it again.
  defp left_out_note(_session_id, []), do: :ok

  defp left_out_note(session_id, left_out) do
    {named, rest} = Enum.split(left_out, @left_out_named)
    others = if rest == [], do: [], else: [Words.count(length(rest), "other")]

    Log.append(session_id, ["root"], :config_note, %{
      "key" => "workspace",
      "message" =>
        "The workspace came back without #{Words.count(length(left_out), "symlink")}: " <>
          "#{Words.and_list(named ++ others)}. A symlink is put back only where it " <>
          "points inside the workspace."
    })

    :ok
  end

  # Only when the version it was pinned to has been retired, or its owner raised it
  # (`reason`, and who: `by`, `by_name`). A session whose bundle did not move says nothing,
  # because a `config_upgraded` on every activation would be noise that hid the one that
  # mattered.
  #
  # The entitlement set rides along, re-resolved by the plane at this activation: a
  # publish can add an entry the team is not entitled to, and the event that says the
  # configuration moved is the right place to say what the session may now see.
  defp record_upgrade(_session_id, nil), do: :ok

  defp record_upgrade(_session_id, %{upgraded_from: nil}), do: :ok

  defp record_upgrade(session_id, bundle) do
    data =
      %{
        "channel" => bundle.channel,
        "from" => bundle.upgraded_from,
        "to" => bundle.version,
        "hash" => bundle.hash
      }
      |> put_present("reason", Map.get(bundle, :upgrade_reason))
      |> put_present("by", Map.get(bundle, :upgraded_by))
      |> put_present("by_name", Map.get(bundle, :upgraded_by_name))

    data =
      case Map.get(bundle, :entitlements) do
        nil -> data
        set -> Map.put(data, "entitlements", set)
      end

    Log.append(session_id, ["root"], :config_upgraded, data)
  end

  defp put_present(data, _key, nil), do: data
  defp put_present(data, key, value), do: Map.put(data, key, value)

  # Started before the tree, so that everything the tree appends on the way up is sealed
  # like any other durable event.
  defp start_sealer(state, context, log) do
    Sealer.start_link(
      context: context,
      # How the sealer hears about events. It lives in `troupe_protocol` now, which
      # cannot reach into core, so the host says where events come from.
      subscribe: &Troupe.subscribe/1,
      report: state.report,
      sealed_through: log.last_seq,
      seal_interval_ms: Keyword.get(state.opts, :seal_interval_ms, 60_000),
      snapshot_every: Keyword.get(state.opts, :snapshot_every, 500),
      snapshot: fn -> {:ok, Summary.snapshot(context.session_id)} end
    )
  end

  # A key manager the pod cannot reach is named with its address
  # (`Restore.open_context/2`), and is still a failure the plane retries, not one that
  # parks the session.
  defp context(opts) do
    case Keyword.fetch(opts, :context) do
      {:ok, %Context{} = context} -> {:ok, context}
      :error -> Restore.open_context(Keyword.fetch!(opts, :session_id), opts)
    end
  end

  # The manifest is plaintext and needs no key, which is what lets this check happen
  # before anything is decrypted. A session whose stored epoch is ahead of ours has been
  # moved, and this pod is the ghost.
  #
  # Storage that does not answer here will not answer the restore after it either, and
  # each try waits out a connect timeout: it is said now, by name, rather than after a
  # second wait.
  defp check_epoch(context) do
    case Storage.get_manifest(context.store, context.session_id) do
      {:ok, %{"epoch" => stored}} when is_integer(stored) and stored > context.epoch ->
        {:error, {:stale_epoch, stored, context.epoch}}

      {:error, %Req.TransportError{} = error} ->
        {:error, Restore.unreachable(context.store, error)}

      _ ->
        :ok
    end
  end

  # -- dormancy ---------------------------------------------------------------

  defp dormancy(state, extra \\ %{}) do
    context = state.context
    head = Troupe.head_seq(state.session_id)

    # While the log process is still up, because folding it forward is how anything the
    # collector dropped or never saw is recovered — and a session going dormant is the
    # last chance to charge for it before the log stops answering.
    usage_flush(state)
    # Read while the tree is still up: the projection that knows the cost goes down
    # with it, and the dormancy report is the last word the plane gets on this session
    # until it wakes again.
    lifecycle = status_fields(state)

    # Records `session_dormant` and then takes the tree down. The sealer is not part of
    # that tree and is subscribed, so the event is already in its mailbox by the time
    # this returns — which is why sealing afterwards still catches it. Nothing may write
    # to the workspace after this point, which is what makes the archive a consistent
    # picture rather than a racing one.
    Troupe.stop_session(context.session_id)

    sealed =
      case state.sealer && Sealer.seal_now(state.sealer) do
        {:ok, sealed} -> sealed
        _ -> %{sealed_through: head, head_hash: nil}
      end

    archive = archive(state, sealed.sealed_through)

    payload =
      lifecycle
      |> Map.merge(actions_field(state))
      |> Map.merge(extra)
      |> Map.merge(%{
        "session_id" => context.session_id,
        "epoch" => context.epoch,
        "last_seq" => sealed.sealed_through,
        "head_hash" => sealed.head_hash,
        "workspace_seq" => archive[:seq],
        "reason" => "dormant",
        "type" => "session.dormant"
      })

    state.report.(payload)

    # Last, and only once every byte of it is in object storage under a key the plane
    # cannot read. A plaintext workspace left on a PVC is the thing the Forbidden list
    # names first.
    erased = erase_local(state)

    {:ok,
     Map.merge(sealed, %{workspace: archive, erased: erased, session_id: context.session_id})}
  end

  # Everything durable sealed, then the files, under the seq sealed through.
  # The archive that holds the files as they were at `from`: the first stored since, or one
  # stored now.
  defp kept_from(state, from) do
    case Storage.workspace_archives(state.context.store, state.context.session_id) do
      {:ok, archives} ->
        archives
        |> Enum.find(fn {seq, _extension} -> seq >= from end)
        |> found_or_kept(state)

      {:error, reason} ->
        {{:error, reason}, state}
    end
  end

  defp found_or_kept({seq, _extension}, state), do: {{:ok, seq}, state}
  defp found_or_kept(nil, state), do: keep_now(state)

  defp keep_now(state) do
    case keep_files(state) do
      {%{seq: seq}, state} when is_integer(seq) -> {{:ok, seq}, state}
      {%{error: reason}, state} -> {{:error, reason}, state}
    end
  end

  defp keep_files(state) do
    sealed =
      case state.sealer && Sealer.seal_now(state.sealer) do
        {:ok, sealed} -> sealed
        _ -> %{sealed_through: Troupe.head_seq(state.session_id)}
      end

    fingerprint = fingerprint(state.workspace)

    case archive(state, sealed.sealed_through) do
      %{seq: seq} = stored when is_integer(seq) ->
        {stored, %{state | archived_fingerprint: fingerprint}}

      failed ->
        {failed, state}
    end
  end

  defp archive(state, seq) do
    context = state.context

    case Workspace.archive(state.workspace) do
      {:ok, compressed, plain_bytes} ->
        sealed = Cipher.seal(context.data_key, context.session_id, compressed)
        upload(state, seq, sealed, plain_bytes)

      {:error, reason} ->
        %{seq: nil, error: reason}
    end
  end

  # Uploaded first, cached second. The cache is a convenience and the upload is the
  # durability, so a pod that ran out of disk while caching has still made the session
  # safe; one that cached and failed to upload would only look as if it had.
  defp upload(state, seq, sealed, plain_bytes) do
    context = state.context
    key = Storage.workspace_key(context.session_id, seq, "tar.zst")

    case ObjectStore.put(context.store, key, sealed) do
      {:ok, _} ->
        Cache.put_workspace(context.session_id, context.state_dir, seq, sealed)
        %{seq: seq, bytes: byte_size(sealed), plain_bytes: plain_bytes, cached: true}

      {:error, reason} ->
        %{seq: nil, error: reason}
    end
  end

  # Both the workspace and the local event log: the log is plaintext session content on
  # the same PVC, and the durable copy of it is encrypted in object storage.
  defp erase_local(state) do
    workspace = Workspace.erase(state.workspace)
    log_dir = log_dir(state.context, state.workspace)
    File.rm_rf(log_dir)
    %{workspace: workspace, log: not File.exists?(log_dir)}
  end

  defp log_dir(context, root),
    do: Path.dirname(Restore.log_path(context.session_id, root, context.state_dir))

  # A fenced pod uploads nothing: its events belong to an epoch the session has moved
  # past, and its workspace is a copy of a tree somebody else now owns. It throws them
  # away.
  defp discard(state) do
    if state.sealer && Process.alive?(state.sealer), do: Process.exit(state.sealer, :kill)
    Troupe.stop_session(state.session_id)
    erase_local(state)
  end

  # -- status -----------------------------------------------------------------

  # Where the root agent stands the moment the tree is up, read once rather than
  # inferred from events that arrived before this process subscribed. A session that
  # came back interrupted, or with an approval or a question outstanding from before it
  # slept, is reported that way from its first heartbeat.
  defp seed_lifecycle(state) do
    snapshot = Troupe.snapshot(state.session_id)

    lifecycle =
      case snapshot do
        %{state: agent_state, done_reason: reason} ->
          %{
            state.lifecycle
            | state: Atom.to_string(agent_state),
              done_reason: reason && Atom.to_string(reason)
          }

        _ ->
          state.lifecycle
      end

    summary = Summary.snapshot(state.session_id)
    approvals = open_asks(summary, "approvals", "approval_agents")
    questions = open_asks(summary, "questions", "question_agents")
    events = logged_events(state.session_id)
    root = Enum.filter(events, &(&1.agent == ["root"]))

    %{
      state
      | actions: Actions.fold(events),
        lifecycle: %{
          lifecycle
          | approvals: approvals,
            questions: questions,
            interrupted: interrupted_on_restore?(root),
            failed_reason: failed_on_restore(root),
            done_limit: limit_on_restore(root),
            agent: switched_on_restore(root, snapshot),
            sensitive: Sensitive.mark_of(state.session_id),
            looping: looping_on_restore?(events)
        }
    }
  end

  # Whether a loop was running when the session slept: its last start has no stop after it.
  defp looping_on_restore?(events) do
    last =
      events
      |> Enum.filter(&(&1.type in ["loop_started", "loop_stopped"]))
      |> List.last()

    match?(%Event{type: "loop_started"}, last)
  end

  # Each open approval or question with the path of the agent that asked, which is what a
  # cancel after activation needs to find the ones under it. The projection keeps both;
  # one it has no path for is the root's, which only a cancel of the root reaches.
  defp open_asks(summary, key, agents) do
    asked = Map.get(summary, agents, %{})
    Map.new(Map.get(summary, key, []), &{&1, Map.get(asked, &1, "root")})
  end

  # The session's events, for the facts below. Read from the log rather than remembered,
  # because they were written before this process was listening.
  defp logged_events(session_id) do
    session_id |> Troupe.replay_from(0) |> Enum.to_list()
  catch
    :exit, _ -> []
  end

  # The root's most recent restart, if it was interrupted and nothing has happened
  # since.
  defp interrupted_on_restore?(events) do
    events
    |> Enum.filter(&(&1.type in ["agent_restarted", "user_input"]))
    |> List.last()
    |> case do
      %Event{type: "agent_restarted", data: %{"interrupted" => true}} -> true
      _ -> false
    end
  end

  # The limit the root last ended on, so a session woken after one still names it.
  defp limit_on_restore(events) do
    events
    |> Enum.filter(&(&1.type == "agent_done"))
    |> List.last()
    |> case do
      %Event{data: %{"reason" => "budget_exhausted"} = data} -> done_limit(data)
      _ -> nil
    end
  end

  defp done_limit(data), do: Map.take(data, ["limit", "amount"])

  # Why the harness stopped the root's last turn, if it did and no turn has started since:
  # a session that went to sleep on a failed turn wakes saying so.
  defp failed_on_restore(events) do
    events
    |> Enum.filter(&(&1.type in ["turn_ended", "user_input"]))
    |> List.last()
    |> case do
      %Event{type: "turn_ended", data: %{"reason" => reason}} -> reason
      _ -> nil
    end
  end

  # The agent the root was last switched to, which a session woken on another pod still
  # runs as and its row still says. Not where the root runs as another: the switch named an
  # agent the tree no longer has, and the session was started as the one the plane sent,
  # which the row already says. Said, it would put the gone agent back on the row.
  defp switched_on_restore(events, snapshot) do
    events
    |> Enum.filter(&(&1.type == "profile_switched"))
    |> List.last()
    |> case do
      %Event{data: %{"to" => to}} when is_binary(to) -> held(to, snapshot)
      _ -> nil
    end
  end

  defp held(to, %{profile: running}) when is_binary(running) and running != to, do: nil
  defp held(to, _snapshot), do: to

  # The fold that turns the session's events into the five lifecycle facts. Only the
  # root agent's transitions count: a subagent thinking under an idle root is a root
  # that is acting, and the root's own state says so.
  defp observe(state, %Event{type: "agent_state", agent: ["root"], data: data}) do
    lifecycle = %{
      state.lifecycle
      | state: data["state"],
        done_reason: data["done_reason"],
        interrupted: state.lifecycle.interrupted and data["state"] == "idle"
    }

    status_changed(%{state | lifecycle: lifecycle})
  end

  # A switch of the root's agent is the row's to say, so a listing names what it runs as.
  defp observe(state, %Event{type: "profile_switched", agent: ["root"], data: %{"to" => to}})
       when is_binary(to) do
    status_changed(put_in(state.lifecycle.agent, to))
  end

  defp observe(state, %Event{type: "agent_restarted", agent: ["root"], data: data}) do
    status_changed(put_in(state.lifecycle.interrupted, data["interrupted"] == true))
  end

  # Input starts a turn, so the last one's ending is no longer the session's news.
  defp observe(state, %Event{type: "user_input", agent: ["root"]}) do
    status_changed(%{
      state
      | lifecycle: %{state.lifecycle | interrupted: false, failed_reason: nil}
    })
  end

  # The root's turn is over, and `reason` says whether the harness ended it: the failure
  # guard's `tool_failures`, or `agent_failed`, a root that crashed as often as it may be
  # restarted. That root says nothing more, no `agent_state` to say it is at rest, before
  # its session stops, so the turn's end says it. The plane is told the turn ended, unless a
  # loop runs, whose end is the news; a turn that failed is told in a loop too, since the
  # loop stops with it. The turn's MCP tool calls, as the gate decided them, go to the
  # plane's audit now, in one report for the turn, a loop's turns each their own.
  defp observe(state, %Event{type: "turn_ended", agent: ["root"], data: data} = event) do
    MCPCalls.turn_ended(state.session_id)
    lifecycle = %{state.lifecycle | state: "idle", failed_reason: data["reason"]}
    state = status_changed(%{state | lifecycle: lifecycle})

    if state.lifecycle.looping and data["reason"] != "agent_failed",
      do: state,
      else: moment(state, "turn_ended", data["reason"], "seq:#{event.seq}")
  end

  defp observe(state, %Event{type: "proposal_made", data: %{"mode" => mode}})
       when mode != "unavailable" do
    send(self(), :keep)
    state
  end

  defp observe(state, %Event{type: "loop_started"}), do: put_in(state.lifecycle.looping, true)

  defp observe(state, %Event{type: "loop_stopped", data: data} = event) do
    state
    |> put_in([Access.key(:lifecycle), :looping], false)
    |> moment("loop_stopped", data["reason"], "seq:#{event.seq}")
  end

  # Which limit ended the root, for the plane to say on a run's record.
  defp observe(state, %Event{type: "agent_done", agent: ["root"], data: %{"reason" => "budget_exhausted"} = data}),
    do: status_changed(put_in(state.lifecycle.done_limit, done_limit(data)))

  # The root's finish in parts, where it reported one: what a trigger's run hands back to
  # the session the trigger came from, kept on the run's record (`finish_field/1`).
  defp observe(state, %Event{type: "agent_done", agent: ["root"], data: %{"report" => %{} = report}}),
    do: status_changed(put_in(state.lifecycle.finish, Map.take(report, @finish_parts)))

  # Sensitive from now on, which the row says and the plane audits; the first mark holds.
  defp observe(%{lifecycle: %{sensitive: nil}} = state, %Event{type: "session_marked_sensitive", data: data}),
    do: status_changed(put_in(state.lifecycle.sensitive, data))

  defp observe(state, %Event{type: "approval_requested", agent: path, data: %{"call_id" => id}}) do
    state
    |> open_ask(:approvals, id, path)
    |> moment("waiting", "approval", "call:#{id}")
  end

  # The agent's `ask_user`, or the budget's or the failure guard's question at the gate,
  # which is asked again under the same id when a cancel ended it and it is still owed.
  defp observe(state, %Event{type: "question_asked", agent: path, data: %{"call_id" => id}}) do
    state
    |> open_ask(:questions, id, path)
    |> moment("waiting", "question", "call:#{id}")
  end

  # An approval ends with its decision, a question with its answer, which for the gate's
  # question the harness gives itself when nobody is there to ask.
  defp observe(state, %Event{type: type, data: %{"call_id" => id}})
       when type in ["approval_decided", "approval_resolved"] do
    close_asks(state, :approvals, [id])
  end

  defp observe(state, %Event{type: type, data: %{"call_id" => id}})
       when type in ["question_answered", "budget_ask_answered", "tool_failures_ask_answered"] do
    close_asks(state, :questions, [id])
  end

  # Or either ends with its call: a cancel closes each call it stops with a
  # `tool_call_completed`, and so does a tool that timed out waiting.
  defp observe(state, %Event{type: "tool_call_completed", data: %{"call_id" => id}} = event) do
    state = %{state | actions: Actions.count(state.actions, event)}
    state |> close_asks(:approvals, [id]) |> close_asks(:questions, [id])
  end

  # Or with a cancel on the agent that asked or on one above it, which takes down every
  # agent under it without a word from them — the rule `Summary` and the TUI keep. A call
  # it stopped is the session's cost too.
  defp observe(state, %Event{type: "cancelled", agent: path, data: data}) do
    state
    |> close_asks(:approvals, asked_below(state.lifecycle.approvals, path))
    |> close_asks(:questions, asked_below(state.lifecycle.questions, path))
    |> then(&if(spends?("cancelled", data), do: cost_moved(&1), else: &1))
  end

  defp observe(state, %Event{type: type, data: data}) when type in @spends do
    if spends?(type, data), do: cost_moved(state), else: state
  end

  defp observe(state, _event), do: state

  # The events a model call's cost is folded from, any agent's: a reply, a compaction's
  # summariser, and a call the agent stopped, as `Summary` folds them. The cost goes out
  # at most once a `@cost_report_ms`, whatever else the session does meanwhile.
  defp spends?("llm_response", _data), do: true
  defp spends?("compacted", data), do: is_map(data["usage"])
  defp spends?(_stopped, data), do: is_map(data["stopped"])

  defp cost_moved(%{cost_timer: nil} = state),
    do: %{state | cost_timer: Process.send_after(self(), :cost_tick, @cost_report_ms)}

  defp cost_moved(state), do: state

  # One of the three moments the plane tells the session's person of, said at once: the
  # status after it, why, and the occurrence's key.
  defp moment(%__MODULE__{status: :active} = state, event, reason, key) do
    report = %{
      "type" => "session.lifecycle",
      "session_id" => state.session_id,
      "epoch" => state.context && state.context.epoch,
      "event" => event,
      "key" => key,
      "state" => lifecycle_status(state.lifecycle),
      "reason" => reason
    }

    # A loop's end and the session's last status can reach the plane in either order, and
    # each writes the run's record, so both name the limit.
    report =
      if event == "loop_stopped",
        do: Map.put(report, "done_limit", state.lifecycle.done_limit),
        else: report

    state.report.(report)

    state
  end

  defp moment(state, _event, _reason, _key), do: state

  defp open_ask(state, key, id, path) do
    status_changed(update_in(state.lifecycle[key], &Map.put(&1, id, Enum.join(path, "/"))))
  end

  defp asked_below(open, path) do
    cancelled = Enum.join(path, "/")

    for {id, asked} <- open,
        asked == cancelled or String.starts_with?(asked, cancelled <> "/"),
        do: id
  end

  # Reported only when one actually closed: every tool call ends with a
  # `tool_call_completed`, and nearly none of them was waiting on anybody.
  defp close_asks(state, key, ids) do
    open = Map.drop(state.lifecycle[key], ids)

    if map_size(open) == map_size(state.lifecycle[key]),
      do: state,
      else: status_changed(put_in(state.lifecycle[key], open))
  end

  # `waiting` outranks everything: a session with an approval or a question outstanding is
  # waiting on a person whatever its agent is doing meanwhile. `interrupted` is an idle
  # root that came back mid-turn and has not been asked to carry on. A root in `waiting`
  # has stopped to ask the budget's or the failure guard's question, and is waiting from
  # the moment it stops rather than from the moment the question is logged, as the daemon
  # reads it.
  defp lifecycle_status(%{approvals: approvals, questions: questions} = lifecycle) do
    cond do
      map_size(approvals) > 0 or map_size(questions) > 0 -> "waiting"
      lifecycle.state == "done" -> "done"
      lifecycle.interrupted -> "interrupted"
      lifecycle.state in ["thinking", "compacting"] -> "thinking"
      lifecycle.state == "acting" -> "acting"
      lifecycle.state == "waiting" -> "waiting"
      true -> "idle"
    end
  end

  defp status_fields(state) do
    %{
      "status" => lifecycle_status(state.lifecycle),
      "done_reason" => state.lifecycle.done_reason,
      "done_limit" => if(state.lifecycle.done_reason == "budget_exhausted", do: state.lifecycle.done_limit),
      "failed_reason" => state.lifecycle.failed_reason,
      "pending_approvals" => map_size(state.lifecycle.approvals),
      "pending_questions" => map_size(state.lifecycle.questions),
      "cost_micros" => cost_micros(state.session_id),
      "agent" => state.lifecycle.agent,
      # The bundle version the tree runs on, which moves when a raise kept for the root's
      # rest is applied: the plane's pin follows it.
      "bundle_version" => bundle_version(state.opts)
    }
    |> Map.merge(sensitive_fields(state.lifecycle.sensitive))
    |> Map.merge(finish_field(state))
  end

  # The root's finish, said to the plane for a trigger's run alone and never for a sensitive
  # session: the one place the words of a session cross, kept on the run's record because
  # the run's session is temporary and its finish is what the session the trigger came from
  # is handed. Any other session says nothing of what its agent did.
  defp finish_field(%{lifecycle: %{finish: %{} = finish, sensitive: nil}, opts: opts}) do
    case Keyword.get(opts || [], :origin) do
      %{"kind" => "trigger"} -> %{"finish" => finish}
      _other -> %{}
    end
  end

  defp finish_field(_state), do: %{}

  # The calls the session made, said to the plane for a trigger's run alone, sensitive or
  # not: a server's and a tool's name, which the audit holds already, and numbers. Added to
  # a report rather than compared with the last, so a call alone sends none.
  defp actions_field(%{actions: actions, opts: opts}) do
    case Keyword.get(opts || [], :origin) do
      %{"kind" => "trigger"} -> %{"actions" => Actions.rows(actions)}
      _other -> %{}
    end
  end

  # A run whose root neither asked its model nor ended a turn by the time its session went
  # to sleep on its idle timer: its prompt was never run.
  defp never_ran(state) do
    ran? =
      state.session_id
      |> logged_events()
      |> Enum.any?(&(&1.agent == ["root"] and &1.type in ["llm_request", "turn_ended"]))

    case Keyword.get(state.opts || [], :origin) do
      %{"kind" => "trigger"} when not ran? -> %{"never_ran" => true}
      _other -> %{}
    end
  end

  # Since when and by what the session is sensitive, only once it is: the row's columns,
  # which the plane writes once. A mark by hand is the person's, as `person:<subject>`.
  defp sensitive_fields(%{"at" => at, "by" => by} = mark) do
    by = if mark["how"] == "person", do: "person:" <> by, else: by
    %{"sensitive_at" => at, "sensitive_by" => by, "sensitive_rule" => mark["rule"]}
  end

  defp sensitive_fields(_none), do: %{}

  defp bundle_version(opts) do
    case Keyword.get(opts || [], :bundle) do
      %{version: version} -> version
      _ -> nil
    end
  end

  # The pod's usage collector, where there is one. There is none on a laptop and none
  # in most tests, and a session must run identically either way — so both of these are
  # a lookup and a no-op rather than a dependency.
  defp usage_follow(state) do
    if Process.whereis(Usage) do
      Usage.follow(Usage, state.session_id, Keyword.get(state.opts, :usage_seq, 0))
    end

    :ok
  end

  defp usage_flush(state) do
    if Process.whereis(Usage) do
      Usage.follow(Usage, state.session_id, Keyword.get(state.opts, :usage_seq, 0))
      Usage.flush(Usage, state.session_id)
    end

    :ok
  end

  # The summary's cost, in micro-units of the ledger's currency, or nothing when the
  # projection stops answering mid-call — which is what a session mid-shutdown looks like.
  # Micro-units are read from the projection's own integer; the whole-unit `cost` is a
  # fallback for a snapshot folded by an older build that had only the float.
  #
  # A tree that stopped by itself has no projection to ask (Decision 727), and its last
  # reports said it cost nothing: the same fold is run over the log it left on the pod.
  defp cost_micros(session_id) do
    summary =
      if GenServer.whereis(Troupe.Registry.summary(session_id)),
        do: Summary.snapshot(session_id),
        else:
          Enum.reduce(Troupe.replay_from(session_id, 0), Summary.empty(), &Summary.fold(&2, &1))

    case summary do
      %{"cost_micros" => micros} when is_integer(micros) -> micros
      %{"cost" => cost} when is_number(cost) -> round(cost * 1_000_000)
      _ -> 0
    end
  end

  # Sent when the fields changed, and no more than once per debounce window: the first
  # change goes out at once, and anything that changes before the window closes is
  # sent as one notification when it does. A session that stopped changing is not
  # reported again.
  defp status_changed(%__MODULE__{status: status} = state) when status != :active, do: state

  defp status_changed(state) do
    if status_fields(state) == state.last_status,
      do: state,
      else: flush_status(%{state | status_dirty: true})
  end

  defp flush_status(%{status_timer: nil} = state) do
    fields = status_fields(state)

    payload =
      fields
      |> Map.merge(actions_field(state))
      |> Map.merge(%{
        "type" => "session.status",
        "session_id" => state.session_id,
        "epoch" => state.context && state.context.epoch
      })

    state.report.(payload)

    %{
      state
      | last_status: fields,
        status_dirty: false,
        status_timer: Process.send_after(self(), :status_tick, @status_debounce_ms)
    }
  end

  defp flush_status(state), do: state

  # -- plumbing ---------------------------------------------------------------

  # A session with an agent still thinking or running a tool is not idle no matter how
  # long it has been since anyone typed: going dormant mid-turn would seal a turn that
  # never finished and lose whatever the tool was doing. One `waiting` on the budget's or
  # the failure guard's question is not working: nothing runs until a person answers, the
  # question is in the log, and the agent that wakes asks it again under the same id, so
  # it sleeps on the usual schedule as an idle one does.
  defp busy?(session_id) do
    session_id
    |> Troupe.agent_tree()
    |> Enum.any?(fn path ->
      case Troupe.snapshot(session_id, path) do
        %{state: agent_state} -> agent_state not in [:idle, :waiting, :done]
        _ -> false
      end
    end)
  end

  defp schedule_archive(state) do
    if state.archive_timer, do: Process.cancel_timer(state.archive_timer)
    interval = Keyword.get(state.opts, :archive_every_ms, @archive_every_ms)
    %{state | archive_timer: Process.send_after(self(), :archive, interval)}
  end

  # Cheap enough to run every few minutes on a large tree, and it moves whenever a file
  # is written, added or removed — which is all this needs to decide.
  defp fingerprint(nil), do: nil

  defp fingerprint(root) do
    root
    |> Path.join("**/*")
    |> Path.wildcard(match_dot: true)
    |> Enum.reduce({0, 0, 0}, fn path, {count, bytes, newest} ->
      case File.stat(path, time: :posix) do
        {:ok, %File.Stat{size: size, mtime: mtime}} ->
          {count + 1, bytes + size, max(newest, mtime)}

        _ ->
          {count, bytes, newest}
      end
    end)
  end

  defp touch(state) do
    if state.idle_timer, do: Process.cancel_timer(state.idle_timer)
    %{state | idle_timer: Process.send_after(self(), :idle, state.dormant_after_ms)}
  end

  defp summary(state) do
    %{
      session_id: state.session_id,
      status: state.status,
      epoch: state.context && state.context.epoch,
      workspace: state.workspace,
      pid: state.session_pid,
      sealer: state.sealer,
      activated_at: state.activated_at,
      dormant_after_ms: state.dormant_after_ms,
      restored: state.restored,
      error: state.error,
      # The bundle the tree runs on, version and hash, which a turn names to the plane as it
      # begins; nil for a session pinned to nothing.
      bundle: bundle_pin(state.opts)
    }
  end

  defp bundle_pin(opts) do
    case Keyword.get(opts || [], :bundle) do
      %{version: version, hash: hash} when is_integer(version) -> %{version: version, hash: hash}
      _none -> nil
    end
  end
end
