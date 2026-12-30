defmodule Troupe.Remote.Worker do
  @moduledoc """
  One connection to one worker, as one process: the socket, the subscription,
  and every command for one session.

  What it guarantees:

    * the durable stream is gap-free — the subscription always resumes at
      the last `seq` it holds (`from_seq`; the servers replay what is after it), and
      the journal drops anything it has already seen, so a reconnect, a
      `resync_required` and a move to another pod all produce the same transcript
      as an unbroken connection;
    * nothing pushes back on the stream — durable events are published the
      moment they arrive, `llm_delta` is coalesced into one event per frame
      interval with a byte cap, and a TUI that cannot keep up costs this
      process nothing;
    * an activating action on a session that is not active opens it through the
      plane first (exactly once) and follows the endpoint it is given, which may
      be a different worker than last time;
    * a session that leaves its pod is followed (Decision 118): after a connection
      that failed, the plane is asked where the session is before the next attempt;
      a pod's `not_found` for the session sends an activating command once more, with
      the same command id, wherever the plane opens it; and after ten tries in a row
      the worker stops and says so, until the next command;
    * a plane session's own window offers it the person's signed-in MCP servers (root
      Decision 748, `Troupe.Remote.Offer`): on every socket that reaches it active and
      with `control`, asking the person once for the attachment, and serving the pod's
      `tool.invoke` for them through the daemon.

  It is supervised, so a crash reconnects and resumes from the journal's cursor.
  """

  use GenServer

  alias Troupe.Client.Events
  alias Troupe.Client.NotWoken

  alias Troupe.Remote.{
    Backoff,
    Branch,
    Capability,
    Credentials,
    Journal,
    Offer,
    Plane,
    RPC,
    Socket,
    Tokens,
    Translate
  }

  require Logger

  @call_timeout 30_000
  @flush_ms 33
  # Ephemeral text buffered between flushes. Deltas may be dropped; a reader who
  # cannot keep up gets the completed message as a durable event anyway.
  @delta_cap 64 * 1024
  @max_waiting 64
  # Events asked for in one page of history, the most `session.events` gives.
  @page 500
  # Attempts in a row that reach no session before a plane session is given up on: about
  # a minute of backoff, long enough for a pod to be replaced.
  @max_tries 10
  # What is sent through `activating/4`: the commands that wake a session, and the only
  # ones sent again after a pod said it does not hold the session.
  @activating ~w(input.send commands.run approval.respond question.answer todo.edit
                 profile.switch session.goal.set session.goal.clear session.loop.start
                 session.compact session.effort.set
                 fs.upload shell.run)
  # What a person is asked, by call id, and what answers it: a branch's are answered from
  # its parent's screen (`remember_call/2`).
  @asks [:approval_requested, :question_asked, :budget_ask_started]
  @answers [
    :approval_answered,
    :question_answered,
    :budget_ask_answered,
    :tool_failures_ask_answered
  ]

  @type mode :: :read | :activate

  ## API

  def start_link(opts) do
    sid = Keyword.fetch!(opts, :session_id)
    GenServer.start_link(__MODULE__, opts, name: via(sid))
  end

  def child_spec(opts) do
    %{
      id: {__MODULE__, Keyword.fetch!(opts, :session_id)},
      start: {__MODULE__, :start_link, [opts]},
      restart: :transient
    }
  end

  @spec via(String.t()) :: GenServer.name()
  def via(session_id), do: {:via, Registry, {Troupe.Client.Registry, {:remote_worker, session_id}}}

  @spec whereis(String.t()) :: pid() | nil
  def whereis(session_id) do
    case Registry.lookup(Troupe.Client.Registry, {:remote_worker, session_id}) do
      [{pid, _}] -> pid
      [] -> nil
    end
  end

  @doc "Sends user input, rendering it optimistically before the server has seen it."
  @spec input(String.t(), String.t()) :: :ok | {:error, term()}
  def input(session_id, text), do: call(session_id, {:input, text})

  @doc """
  Runs a command a markdown file defines (`commands.run`): the harness sends the file's
  prompt as input, and the line arrives as the session's own events. Activating.
  """
  @spec run_command(String.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def run_command(session_id, name, arguments),
    do: call(session_id, {:run_command, name, arguments})

  @doc """
  Runs a command the person typed in the session's workspace (`shell.run`, root Decision
  813), answering `{:ok, %{"run_id" => id}}`; `agent?` false keeps it from the agent.
  Activating, as input is.
  """
  @spec shell_run(String.t(), String.t(), boolean()) :: {:ok, map()} | {:error, term()}
  def shell_run(session_id, command, agent?), do: call(session_id, {:shell, command, agent?})

  @doc "Kills a command `shell_run/3` started (`shell.cancel`)."
  @spec shell_cancel(String.t(), String.t()) :: :ok | {:error, term()}
  def shell_cancel(session_id, run_id),
    do: call(session_id, {:rpc, "shell.cancel", %{run_id: run_id, command_id: RPC.command_id()}})

  @doc "Cancels the current turn."
  @spec cancel(String.t()) :: :ok | {:error, term()}
  def cancel(session_id), do: call(session_id, :cancel)

  @spec approve(String.t(), String.t(), :allow | :deny | :allow_session | :allow_always, map()) ::
          :ok | {:error, term()}
  def approve(session_id, call_id, decision, answer \\ %{}),
    do: call(session_id, {:approve, call_id, decision, answer})

  @doc "Answers a question the agent asked with `ask_user`."
  @spec answer(String.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def answer(session_id, call_id, text), do: call(session_id, {:answer, call_id, text})

  @doc "Adds an item to the task list by its text, or cancels or completes one by its id."
  @spec edit_todo(String.t(), {:add | :cancel | :complete, String.t()}) :: :ok | {:error, term()}
  def edit_todo(session_id, {action, _text_or_id} = change)
      when action in [:add, :cancel, :complete],
      do: call(session_id, {:todo, change})

  @spec switch_profile(String.t(), String.t()) :: :ok | {:error, term()}
  def switch_profile(session_id, name), do: call(session_id, {:profile, name})

  @doc """
  Wakes a session the plane has put back to sleep after it was moved to another agent
  (`session.agent.set`), as the agent it was moved to: `session.open` with `activate`, which
  the read-only state this worker holds would otherwise refuse before asking. `{:waiting, line}`
  where the profile has no free place yet, as any wake waits.
  """
  @spec wake(String.t()) :: :ok | {:waiting, String.t()} | {:error, term()}
  def wake(session_id), do: call(session_id, :wake)

  @doc "The session's goal as the server reads it from the log; wakes nothing."
  @spec goal(String.t()) :: {:ok, term()} | {:error, term()}
  def goal(session_id), do: call(session_id, {:rpc, "session.goal.get", %{}})

  @doc "Sets the session's goal, or clears it with `nil`. Activating, like a profile switch."
  @spec set_goal(String.t(), String.t() | nil) :: :ok | {:error, term()}
  def set_goal(session_id, text), do: call(session_id, {:goal, text})

  @doc "The session's reasoning effort and temperature (`session.effort.get`); wakes nothing."
  @spec effort(String.t()) :: {:ok, term()} | {:error, term()}
  def effort(session_id), do: call(session_id, {:rpc, "session.effort.get", %{}})

  @doc "Sets `:effort`, `:temperature` or both; `nil` drops one. Activating, like the goal."
  @spec set_effort(String.t(), map()) :: :ok | {:error, term()}
  def set_effort(session_id, change), do: call(session_id, {:effort, change})

  @doc """
  Compacts the session's conversation now, between turns (`session.compact`). Activating,
  like the goal; `compacted` with `reason: "manual"` is the effect.
  """
  @spec compact(String.t()) :: :ok | {:error, term()}
  def compact(session_id), do: call(session_id, :compact)

  @doc """
  Wakes the session past each event its agent cannot read (`session.repair`), answering
  with what the server said: `skipped`, the `seq` of each.
  """
  @spec repair(String.t()) :: {:ok, map()} | {:error, term()}
  def repair(session_id), do: call(session_id, :repair)

  @doc "The session's latest loop as the server reads it from the log; wakes nothing."
  @spec loop(String.t()) :: {:ok, term()} | {:error, term()}
  def loop(session_id), do: call(session_id, {:rpc, "session.loop.get", %{}})

  @doc "Starts a loop towards the goal, of `n` iterations or the session's own cap."
  @spec start_loop(String.t(), pos_integer() | nil) :: :ok | {:error, term()}
  def start_loop(session_id, n), do: call(session_id, {:loop, n})

  @doc "Stops the session's loop. Not activating: a dormant session's loop is not running."
  @spec stop_loop(String.t()) :: :ok | {:error, term()}
  def stop_loop(session_id), do: call(session_id, :stop_loop)

  @spec fs_list(String.t(), String.t()) :: {:ok, term()} | {:error, term()}
  def fs_list(session_id, path), do: call(session_id, {:rpc, "fs.list", %{path: path}})

  @spec fs_read(String.t(), String.t()) :: {:ok, term()} | {:error, term()}
  def fs_read(session_id, path), do: call(session_id, {:rpc, "fs.read", %{path: path}})

  @spec fs_upload(String.t(), String.t(), binary()) :: :ok | {:error, term()}
  def fs_upload(session_id, path, content), do: call(session_id, {:upload, path, content})

  @doc """
  Attaches an artifact: `fs.upload` naming it, the session's server
  fetching its files from the plane. `{:ok, answer}` with where each file landed.
  """
  @spec fs_upload_artifact(String.t(), String.t(), integer() | nil) ::
          {:ok, map()} | {:error, term()}
  def fs_upload_artifact(session_id, artifact, version),
    do: call(session_id, {:upload_artifact, artifact, version})

  @doc """
  Whether a file of `size` bytes can go in one `fs.upload`: the sentence `fs_upload/3`
  would answer once it had been read, when it is larger than the server's message. A frame
  is larger than the file, so one that fits here may still be refused as sent. `:ok` as well
  where nothing can say yet: before `initialize`, or with no connection to ask.
  """
  @spec upload_fits(String.t(), non_neg_integer()) :: :ok | {:error, String.t()}
  def upload_fits(session_id, size) do
    case call(session_id, {:upload_fits, size}) do
      {:error, sentence} when is_binary(sentence) -> {:error, sentence}
      _fits_or_unknown -> :ok
    end
  end

  @doc "Any command on the session's socket, for what has no method of its own here."
  @spec rpc(String.t(), String.t(), map()) :: {:ok, term()} | :ok | {:error, term()}
  def rpc(session_id, method, params), do: call(session_id, {:rpc, method, params})

  @doc """
  A line of this client's own in the session's window, drawn as the transcript's other
  notes are and kept in the journal with them. Until the session's first event has
  opened the window it waits, so it lands after that event.
  """
  @spec note(String.t(), String.t()) :: :ok | {:error, term()}
  def note(session_id, text), do: post(session_id, :remote_note, %{text: text})

  @doc """
  An event of this client's own in the session's root window, `note/2`'s way: kept in the
  journal, and waiting for the window to open. A question the start asks (`:local_question`,
  TUI Decision 154) is one.
  """
  @spec post(String.t(), atom(), map()) :: :ok | {:error, term()}
  def post(session_id, type, data), do: call(session_id, {:note, {type, data}})

  @doc "Whose the session is now, as the plane answered it (`team` or `private`): the status line's mark follows."
  @spec visibility(String.t(), String.t()) :: :ok | {:error, term()}
  def visibility(session_id, visibility), do: call(session_id, {:visibility, visibility})

  @doc "The session is sensitive now, as the plane answered a mark by hand: the status line's mark follows."
  @spec sensitive(String.t()) :: :ok | {:error, term()}
  def sensitive(session_id), do: call(session_id, :sensitive)

  @doc "The latest proposal of the harness's nobody answered yet, as `proposal_made` said it, or nil."
  @spec open_proposal(String.t()) :: map() | nil
  def open_proposal(session_id) do
    case call(session_id, :open_proposal) do
      {:error, _} -> nil
      proposal -> proposal
    end
  end

  @doc "The owner's `later` or `never` to the proposal `id`."
  @spec answer_proposal(String.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def answer_proposal(session_id, id, decision), do: call(session_id, {:proposal, id, decision})

  @spec blob(String.t(), String.t(), non_neg_integer(), non_neg_integer()) ::
          {:ok, term()} | {:error, term()}
  def blob(session_id, blob, offset \\ 0, length \\ 1_000_000),
    do: call(session_id, {:rpc, "blob.get", %{blob: blob, range: [offset, offset + length - 1]}})

  @doc """
  A page of the session's history before `before`, for a window opened from a checkpoint:
  `session.events`, translated as the stream is but with a memory of its own, since the
  page comes before everything the stream's memory has seen. A branch shown inside another
  session's screen answers its page under that screen's session and window, as it
  publishes the stream. Answers the page's events, whether the server has earlier ones,
  and the lowest seq in it.
  """
  @spec earlier(String.t(), pos_integer()) ::
          {:ok, %{events: [Troupe.Event.t()], more: boolean(), first: pos_integer() | nil}}
          | {:error, term()}
  def earlier(session_id, before) do
    with {:ok, %{"events" => events} = page} when is_list(events) <-
           call(session_id, {:rpc, "session.events", %{before: before, limit: @page}}),
         {:ok, memory, as} <- call(session_id, :page_memory) do
      {translated, _memory} =
        Enum.flat_map_reduce(events, memory, &Translate.durable(session_id, &1, &2))

      translated = Enum.map(translated, &paged_as(&1, as))

      first =
        events |> Enum.map(&Translate.seq/1) |> Enum.reject(&is_nil/1) |> Enum.min(fn -> nil end)

      {:ok, %{events: translated, more: page["more"] == true, first: first}}
    else
      {:ok, _other} -> {:error, "the server's answer had no events"}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "What the connection and the session look like right now."
  @spec status(String.t()) :: map()
  def status(session_id) do
    case whereis(session_id) do
      nil -> %{up?: false, state: :unknown, scopes: [], endpoint: nil, error: :not_attached}
      pid -> GenServer.call(pid, :status, 5_000)
    end
  catch
    :exit, _ -> %{up?: false, state: :unknown, scopes: [], endpoint: nil, error: :down}
  end

  @doc """
  The question this client has out to the person in the session's window, as the event
  that put it there, or nothing: a window rebuilt from the journal while it waits shows
  it too, since the question is the worker's and never written down.
  """
  @spec asking(String.t()) :: [Troupe.Event.t()]
  def asking(session_id) do
    case whereis(session_id) do
      nil -> []
      pid -> GenServer.call(pid, :asking, 5_000)
    end
  catch
    :exit, _ -> []
  end

  @doc "What this session is attached to: plane, endpoint, team and profile."
  @spec attachment(String.t()) :: map() | nil
  def attachment(session_id) do
    case whereis(session_id) do
      nil -> nil
      pid -> GenServer.call(pid, :attachment, 5_000)
    end
  catch
    :exit, _ -> nil
  end

  @doc "Detaches: unsubscribes and closes the socket."
  @spec detach(String.t()) :: :ok
  def detach(session_id) do
    case whereis(session_id) do
      nil -> :ok
      pid -> GenServer.stop(pid, :normal)
    end
  catch
    :exit, _ -> :ok
  end

  defp call(session_id, message) do
    case whereis(session_id) do
      nil -> {:error, :not_attached}
      pid -> GenServer.call(pid, message, @call_timeout + 5_000)
    end
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, _ -> {:error, :not_attached}
  end

  ## Server

  @impl true
  def init(opts) do
    sid = Keyword.fetch!(opts, :session_id)
    :ok = Troupe.Client.register(sid, Keyword.get(opts, :impl, Troupe.Client.Remote))

    state = %{
      session_id: sid,
      # `nil` for a daemon session: no plane mints its tokens or reopens it. The daemon's
      # own token comes in `:token`, and a dormant daemon session wakes on its first
      # activating command by itself.
      plane_url: Keyword.get(opts, :plane_url),
      token: Keyword.get(opts, :token),
      # A daemon session's: where the daemon says it is now, `{:ok, %{endpoint, token}}`,
      # asked before each attempt after a failure. A daemon that restarted listens on a new
      # port with a new token, so the pair given at the attach names nothing once it has.
      relocate: Keyword.get(opts, :relocate),
      # A laptop's session steered through the plane: a fresh token for the open socket,
      # `{:ok, token}`, asked when the plane says the one held is about to run out.
      renew: Keyword.get(opts, :renew),
      workspace: Keyword.get(opts, :workspace),
      # `{parent_session_id, window}` when this session is a branch shown inside another
      # session's screen: what it publishes is renamed for that screen (`Troupe.Remote.Branch`).
      as: Keyword.get(opts, :as),
      endpoint: Keyword.fetch!(opts, :endpoint),
      session_state: Keyword.get(opts, :state, :active),
      # What the plane said its pods could not wake the session with (`activation_error`),
      # while it waits for its next try or since it was parked for it; nil once it woke.
      not_woken: Keyword.get(opts, :not_woken),
      tokens: Keyword.get(opts, :tokens, Tokens),
      socket: nil,
      status: :down,
      error: nil,
      next_id: 1,
      pending: %{},
      waiting: [],
      cursor: Journal.cursor(sid),
      head_seq: nil,
      subscribed?: false,
      # Whether a first subscribe may start from the session's checkpoint: until one came
      # in a shape this client does not read.
      from_checkpoint?: true,
      scopes: [],
      capabilities: %{},
      # What this terminal last read or wrote of each of the session's files, path to hash:
      # `fs.read`'s answers and its own uploads'. An upload of the same path carries it as
      # `expected_hash`, so one made over somebody else's change since is refused.
      read_hashes: %{},
      # The largest message the server takes, as `initialize` says (`limits`); nil before.
      max_message: nil,
      memory: Translate.memory(Keyword.get(opts, :isolation, :remote), Keyword.get(opts, :profile)),
      profile: Keyword.get(opts, :profile) || "session",
      # What the root window says the session works in: a worker on the plane unless the
      # caller knows better, as the daemon's client does of its own sessions.
      isolation: Keyword.get(opts, :isolation, :remote),
      team: Keyword.get(opts, :team),
      # A pod session of the person's own the team cannot open, which the status line says.
      only_me: Keyword.get(opts, :only_me, false),
      title: Keyword.get(opts, :title),
      # Whose a pod session is, as the plane said at the open and the log says since (root
      # #1169): `team` or `private`, nil where nobody said; and whether it is this person's.
      visibility: Keyword.get(opts, :visibility),
      owner?: Keyword.get(opts, :owner?, false),
      # Whether it is sensitive (root #1239): as the create asked, then as the log or its
      # checkpoint says; nothing here clears it, as nothing anywhere does.
      sensitive?: Keyword.get(opts, :sensitive, false),
      # What the harness proposed and nobody answered yet (root #1208), oldest first, each
      # `proposal_made`'s data: what `/proposal` answers.
      proposals: [],
      # The GitHub repositories a pod session holds, by `owner/name`, as the plane said at
      # the open and the log's `session_repository_changed` says since (root #1207); nil
      # where nobody said.
      repositories: Keyword.get(opts, :repositories),
      agent: nil,
      # Events of this client's own waiting for the window to open (`post/3`), each
      # `{type, data}`.
      notes: [],
      deltas: %{},
      delta_bytes: 0,
      flush_ref: nil,
      backoff: Backoff.new(Application.get_env(:troupe, :reconnect_backoff, [])),
      # Failures since the session was last reached: the drop that started them, then
      # each attempt. Above zero, the next attempt asks the plane where the session is.
      misses: 0,
      # Command ids already sent a second time after a pod did not hold the session.
      resent: MapSet.new(),
      # One per socket, so what a task finds out for an earlier one is not used on this.
      conn: nil,
      # The person's own servers offered to the session, for this attachment.
      offer: Offer.new()
    }

    :ok = remember_asked(state)
    {:ok, state, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, state), do: {:noreply, connect(state)}

  ## Commands

  @impl true
  def handle_call(:status, _from, state) do
    {:reply,
     %{
       up?: state.status == :up,
       state: state.session_state,
       scopes: state.scopes,
       endpoint: state.endpoint,
       error: state.error,
       not_woken: state.not_woken,
       relayed?: relayed?(state),
       only_me?: only_me?(state),
       sensitive?: state.sensitive?,
       always_allow?: state.capabilities["approval_allow_always"] == true,
       attach_artifact?: state.capabilities["fs_upload_artifact"] == true
     }, state}
  end

  def handle_call({:visibility, visibility}, _from, state) do
    state = %{state | visibility: visibility}
    publish_status(state)
    {:reply, :ok, state}
  end

  def handle_call(:sensitive, _from, state) do
    state = %{state | sensitive?: true}
    publish_status(state)
    {:reply, :ok, state}
  end

  def handle_call(:asking, _from, state), do: {:reply, asking_events(state), state}

  # A fresh memory for a page of history, knowing only who this connection is and what the
  # session's window is called.
  def handle_call(:page_memory, _from, %{memory: memory} = state),
    do:
      {:reply,
       {:ok, Translate.me(Translate.memory(memory.isolation, memory.profile), memory.me), state.as},
       state}

  def handle_call(:attachment, _from, state) do
    {:reply,
     %{
       plane_url: state.plane_url,
       endpoint: state.endpoint,
       workspace: state.workspace,
       team: state.team,
       profile: state.profile,
       title: state.title,
       as: state.as,
       state: state.session_state
     }, state}
  end

  def handle_call({:input, _text}, _from, %{session_state: :read_only} = state),
    do: {:reply, {:error, :read_only}, state}

  def handle_call({:input, text}, from, state) do
    command = RPC.command_id()
    state = ensure_window(state)

    # The line goes on screen now, tagged with the command id the server will
    # echo back; `input_accepted` is what clears the tag, and the window draws
    # none of the durable copies of the line, which carry the same id.
    notify(state, state.agent, :input, %{
      content: text,
      source: :user,
      command_id: command,
      optimistic: true
    })

    activating(state, from, "input.send", %{text: text, command_id: command})
  end

  def handle_call({:run_command, _name, _arguments}, _from, %{session_state: :read_only} = state),
    do: {:reply, {:error, :read_only}, state}

  # Nothing is drawn ahead of the server here: the prompt is the file's, which only the
  # harness reads, and its `user_input` draws the line when it comes back.
  def handle_call({:run_command, name, arguments}, from, state) do
    state = ensure_window(state)

    activating(state, from, "commands.run", %{
      name: name,
      arguments: arguments,
      command_id: RPC.command_id()
    })
  end

  def handle_call({:shell, _command, _agent?}, _from, %{session_state: :read_only} = state),
    do: {:reply, {:error, :read_only}, state}

  # Nothing is drawn ahead of the server: the run's `shell_started` opens its block, and
  # the answer names the run a kill is sent for.
  def handle_call({:shell, command, agent?}, from, state) do
    state = ensure_window(state)

    activating(state, from, "shell.run", %{
      command: command,
      agent: agent?,
      command_id: RPC.command_id()
    })
  end

  def handle_call(:cancel, from, state),
    do: command(state, from, "turn.cancel", %{command_id: RPC.command_id()})

  # The person's answer to this client's own question: it goes nowhere else.
  def handle_call(
        {:approve, call_id, decision, _answer},
        _from,
        %{offer: %{asking: %{call_id: call_id}}} = state
      ),
      do: {:reply, :ok, decide(state, decision != :deny)}

  # and `reason`, sent as they are given; a new publication's carries who reads it and whose
  # (`visibility`, `teams`, `owner`) the same way, beside the decision; an Always allow carries
  # where its rule is written (`scope`).
  def handle_call({:approve, call_id, decision, answer}, from, state) do
    keys = %{
      "agent" => :agent,
      "brief" => :brief,
      "reason" => :reason,
      "visibility" => :visibility,
      "teams" => :teams,
      "owner" => :owner,
      "scope" => :scope
    }

    given = for {key, value} <- answer, Map.has_key?(keys, key), into: %{}, do: {keys[key], value}

    activating(
      state,
      from,
      "approval.respond",
      Map.merge(given, %{
        call_id: call_id,
        decision: to_string(decision),
        command_id: RPC.command_id()
      })
    )
  end

  def handle_call(:open_proposal, _from, state), do: {:reply, List.last(state.proposals), state}

  def handle_call({:proposal, id, decision}, from, state) do
    activating(state, from, "session.proposal.answer", %{
      id: id,
      decision: decision,
      command_id: RPC.command_id()
    })
  end

  def handle_call({:answer, call_id, answer}, from, state) do
    given = if is_map(answer), do: %{text: "", answers: answer}, else: %{text: answer}

    activating(
      state,
      from,
      "question.answer",
      Map.merge(given, %{call_id: call_id, command_id: RPC.command_id()})
    )
  end

  def handle_call({:todo, change}, from, state),
    do:
      activating(
        state,
        from,
        "todo.edit",
        Map.put(todo_change(change), :command_id, RPC.command_id())
      )

  def handle_call({:profile, name}, from, state),
    do: activating(state, from, "profile.switch", %{profile: name, command_id: RPC.command_id()})

  def handle_call(:wake, _from, state) do
    case reopen(state, :activate) do
      {:ok, state} ->
        {:reply, :ok, state}

      {:error, waiting, state} when is_binary(waiting) ->
        {:reply, {:waiting, String.replace_suffix(waiting, "; send this again then", "")}, state}

      {:error, reason, state} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:goal, nil}, from, state),
    do: activating(state, from, "session.goal.clear", %{command_id: RPC.command_id()})

  def handle_call({:goal, text}, from, state),
    do: activating(state, from, "session.goal.set", %{text: text, command_id: RPC.command_id()})

  def handle_call({:effort, change}, from, state),
    do:
      activating(state, from, "session.effort.set", Map.put(change, :command_id, RPC.command_id()))

  def handle_call(:compact, from, state),
    do: activating(state, from, "session.compact", %{command_id: RPC.command_id()})

  # A loop sends the session input, so starting one activates it; stopping one does not.
  def handle_call({:loop, n}, from, state) do
    params = %{command_id: RPC.command_id()}
    params = if n, do: Map.put(params, :max_iterations, n), else: params
    activating(state, from, "session.loop.start", params)
  end

  def handle_call(:stop_loop, from, state),
    do: command(state, from, "session.loop.stop", %{command_id: RPC.command_id()})

  def handle_call(:repair, from, state),
    do: command(state, from, "session.repair", %{command_id: RPC.command_id()})

  # The contract carries the file as a JSON string (PROTOCOL.md §6): `content`, its text,
  # where it is UTF-8, else `bytes`, its base64, to a server that names `fs_upload_bytes`.
  # An older server has no spelling for bytes that are not UTF-8, and they are refused here
  # rather than crashing this process on the frame that could not encode them. Base64 is a
  # third larger than the file, so a file that is not text fits in three quarters of the
  # message's room, and one past that is refused with the file's limit, not the message's.
  # A file that is not text goes as its bytes where the server names `fs_upload_bytes`,
  # within three quarters of the message's room less the frame. Before `initialize`
  # answered neither is known: the file waits in the queue as it is and is decided once the
  # server has said, so its answer does not turn on whether it arrived before or after the
  # handshake (troupe #1598: a start's upload, racing the handshake, was taken as bytes
  # before it and refused after it).
  def handle_call({:upload, path, content}, from, state),
    do: upload_any(state, from, path, content)

  # An artifact in place of bytes: the session's server fetches its
  # files from the plane itself, and answers where each landed.
  def handle_call({:upload_artifact, artifact, version}, from, state) do
    params = %{artifact: artifact, command_id: RPC.command_id()}
    params = if version, do: Map.put(params, :version, version), else: params
    activating(state, from, "fs.upload", params)
  end

  def handle_call({:upload_fits, size}, _from, %{max_message: limit} = state)
      when is_integer(limit) and size > limit do
    {:reply,
     {:error,
      "too large to send: #{mib(size)} on disk, and the #{server(state)} takes at most " <>
        "#{mib(limit)} in one message; nothing was sent"}, state}
  end

  def handle_call({:upload_fits, _size}, _from, state), do: {:reply, :ok, state}

  def handle_call({:rpc, method, params}, from, state), do: command(state, from, method, params)

  def handle_call({:note, event}, _from, state),
    do: {:reply, :ok, write_notes(%{state | notes: state.notes ++ [event]})}

  ## Messages

  # A reconnect scheduled before something else connected, as opening the session for an
  # activating command does, is stale: one socket per session.
  @impl true
  def handle_info(:connect, %{socket: nil} = state), do: {:noreply, connect(state)}
  def handle_info(:connect, state), do: {:noreply, state}

  def handle_info(:placed?, %{session_state: :pending} = state), do: {:noreply, placed?(state)}
  def handle_info(:placed?, state), do: {:noreply, state}

  def handle_info(:flush_deltas, state), do: {:noreply, flush_deltas(%{state | flush_ref: nil})}

  # What a task found out for this socket; one for an earlier socket is dropped.
  def handle_info({:offer_collected, conn, result}, %{conn: conn, status: :up} = state),
    do: {:noreply, collected(state, result)}

  def handle_info({:offer_collected, _conn, _result}, state), do: {:noreply, state}

  # The pod asks again after a drop, and the daemon answers that from its first call.
  def handle_info({:tool_answered, conn, id, answer}, %{conn: conn, socket: socket} = state)
      when socket != nil,
      do: {:noreply, send_reply(state, tool_answer(id, answer))}

  def handle_info({:tool_answered, _conn, _id, _answer}, state), do: {:noreply, state}

  def handle_info({:rpc_timeout, id}, state) do
    case Map.pop(state.pending, id) do
      {nil, _pending} ->
        {:noreply, state}

      {{from, _method, _params}, pending} ->
        {:noreply, reply_and(%{state | pending: pending}, from, {:error, :timeout})}
    end
  end

  def handle_info(message, %{socket: socket} = state) when socket != nil do
    case Socket.stream(socket, message) do
      {:ok, socket, frames} ->
        {:noreply, Enum.reduce(frames, %{state | socket: socket}, &handle_frame/2)}

      {:error, reason} ->
        {:noreply, state |> put_error(reason) |> drop_socket() |> schedule_reconnect()}

      :unknown ->
        {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    _ = state.socket && Socket.close(state.socket)
    :ok
  end

  ## Sending

  # Every command names its session. One socket serves one session here, but the
  # worker's schema requires `session_id` on each command all the same, and
  # answers `invalid_params` without it (Decision 96).
  defp activating(state, from, method, params),
    do: do_activating(state, from, method, addressed(state, params))

  defp command(state, from, method, params),
    do: do_command(state, from, method, addressed(state, params))

  defp addressed(state, params), do: Map.put_new(params, :session_id, state.session_id)

  # An activating action on a session that is not active opens it through the
  # plane first; that is the only place `session.open {mode: "activate"}` is
  # ever called, so browsing costs nothing.
  defp do_activating(%{session_state: :active} = state, from, method, params),
    do: do_command(state, from, method, params)

  defp do_activating(%{session_state: :read_only} = state, _from, _method, _params) do
    {:reply, {:error, :read_only}, state}
  end

  defp do_activating(state, from, method, params) do
    case reopen(state, :activate) do
      {:ok, state} -> {:noreply, queue(state, from, method, params)}
      {:error, reason, state} -> {:reply, {:error, reason}, state}
    end
  end

  defp do_command(%{status: :up} = state, from, method, params),
    do: {:noreply, send_request(state, from, method, params)}

  # Given up on: the command is refused, since nothing is there to take it, and it is the
  # signal to start trying again, from the plane.
  defp do_command(%{error: {:lost, _reason}} = state, _from, _method, _params) do
    send(self(), :connect)
    state = %{state | misses: 1, error: nil, backoff: Backoff.reset(state.backoff)}
    publish_status(state)
    {:reply, {:error, :lost}, state}
  end

  defp do_command(%{status: :down} = state, _from, _method, _params),
    do: {:reply, {:error, :disconnected}, state}

  defp do_command(state, from, method, params),
    do: {:noreply, queue(state, from, method, params)}

  defp queue(state, from, method, params) do
    if length(state.waiting) >= @max_waiting do
      reply_and(state, from, {:error, :disconnected})
    else
      %{state | waiting: state.waiting ++ [{from, method, params}]}
    end
  end

  defp send_request(state, from, method, params) do
    id = state.next_id
    frame = RPC.request(id, method, params)

    case too_large(state, frame) do
      nil -> send_frame(state, from, id, frame, method, params)
      sentence -> reply_and(state, from, {:error, sentence})
    end
  end

  # An upload's frame: the file as `content` or `bytes`, and where the server holds a write
  # to what was read, the hash of what this terminal read or wrote last of the path.
  defp upload_any(state, from, path, content) do
    cond do
      String.valid?(content) ->
        upload(state, from, path, %{content: content})

      state.status != :up ->
        activating(state, from, :upload_later, %{path: path, content: content})

      state.capabilities["fs_upload_bytes"] != true ->
        {:reply, {:error, "the file for #{path} is not UTF-8 text; an upload carries text only"},
         state}

      is_integer(state.max_message) and byte_size(content) > bytes_room(state.max_message) ->
        {:reply,
         {:error,
          "too large to send: #{mib(byte_size(content))} on disk, and the #{server(state)} " <>
            "takes a file that is not text of at most #{mib(bytes_room(state.max_message))} " <>
            "in one upload; nothing was sent"}, state}

      true ->
        upload(state, from, path, %{bytes: Base.encode64(content)})
    end
  end

  defp upload(state, from, path, body) do
    params = Map.merge(body, %{path: path, command_id: RPC.command_id()})

    params =
      case state.capabilities["fs_upload_expected_hash"] == true &&
             state.read_hashes[file_key(path)] do
        hash when is_binary(hash) -> Map.put(params, :expected_hash, hash)
        _none -> params
      end

    activating(state, from, "fs.upload", params)
  end

  # What a message carries around the file, kept clear of the server's limit.
  @frame_bytes 4096

  # The largest file that is not text one message carries: three quarters of the room, as
  # base64 spells four characters for three bytes.
  defp bytes_room(limit), do: div((limit - @frame_bytes) * 3, 4)

  # A message larger than the server said it takes would be cut off at its socket, and the
  # connection with it, every call waiting on it lost: it is not sent, and the caller
  # is told why. The size is the frame's, which is the file's and then some for an upload.
  defp too_large(%{max_message: limit} = state, frame) when is_integer(limit) do
    size = IO.iodata_length(frame)

    if size > limit do
      "too large to send: #{mib(size)} as sent, and the #{server(state)} takes at most " <>
        "#{mib(limit)} in one message; nothing was sent"
    end
  end

  defp too_large(_state, _frame), do: nil

  defp server(state), do: if(state.plane_url, do: "worker", else: "daemon")

  defp mib(bytes), do: "#{Float.round(bytes / (1024 * 1024), 1)} MiB"

  defp send_frame(state, from, id, frame, method, params) do
    case Socket.send_text(state.socket, frame) do
      {:ok, socket} ->
        Process.send_after(self(), {:rpc_timeout, id}, @call_timeout)

        %{
          state
          | socket: socket,
            next_id: id + 1,
            pending: Map.put(state.pending, id, {from, method, params})
        }

      {:error, reason} ->
        state
        |> reply_and(from, {:error, reason})
        |> put_error(reason)
        |> drop_socket()
        |> schedule_reconnect()
    end
  end

  defp reply_and(state, {:internal, _}, _result), do: state

  defp reply_and(state, from, result) do
    GenServer.reply(from, result)
    state
  end

  ## Connecting

  defp connect(state) do
    case locate(state) do
      {:ok, state} -> dial(state)
      {:lost, reason, state} -> give_up(state, reason)
    end
  end

  # Where the session is now. The first attempt goes where the session was opened; one
  # after a failure asks the plane again, in `read` mode, which wakes nothing: a drain, a
  # replaced pod or an activation elsewhere leaves the session on another pod, and the
  # endpoint held here would be asked for ever (PROTOCOL.md §6, "A session that moves").
  # A plane that does not answer leaves the endpoint as it was, since a live session does
  # not need it; one that says the session is not there for this person ends the search.
  defp locate(%{misses: 0} = state), do: {:ok, state}
  defp locate(%{plane_url: nil, relocate: nil} = state), do: {:ok, state}

  # A daemon session after a failure: the daemon where it says it is now. One that does not
  # say leaves the pair as it was, and the next attempt asks again.
  defp locate(%{plane_url: nil, relocate: relocate} = state) do
    case relocate.() do
      {:ok, %{endpoint: endpoint, token: token}} when is_binary(endpoint) and is_binary(token) ->
        {:ok, %{state | endpoint: endpoint, token: token}}

      _not_yet ->
        {:ok, state}
    end
  end

  defp locate(state) do
    case Plane.call(state.plane_url, "session.open", %{session_id: state.session_id, mode: "read"}) do
      {:ok, %{"endpoint" => endpoint} = result} when is_binary(endpoint) ->
        {:ok, follow(state, result)}

      {:ok, _no_endpoint} ->
        {:ok, state}

      {:error, %{code: _code} = error} ->
        if RPC.reason(error) in [:not_found, :forbidden],
          do: {:lost, "the plane says #{RPC.describe(error)}", state},
          else: {:ok, state}

      {:error, _unreachable} ->
        {:ok, state}
    end
  end

  defp follow(state, result) do
    if is_binary(result["token"]),
      do: Tokens.put_session_token(state.session_id, result["token"], name: state.tokens)

    if result["endpoint"] != state.endpoint,
      do: publish_note(state, "the session is on another worker now; following it there")

    %{
      state
      | endpoint: result["endpoint"],
        session_state: session_state(result["state"]) || state.session_state
    }
  end

  # Stops trying and says why. The transcript stays, and the next command starts again.
  defp give_up(state, why) do
    for {from, _method, _params} <- state.waiting,
        do: reply_and(state, from, {:error, {:lost, why}})

    state = %{state | waiting: []} |> drop_socket() |> put_error({:lost, why})
    publish_note(state, "lost the session: #{why}; type to try again")
    publish_status(state)
    state
  end

  defp said(reason) when is_binary(reason), do: reason
  defp said({:rpc, text}) when is_binary(text), do: text
  defp said({:upgrade, status}), do: "the worker answered #{status}"
  defp said(reason), do: inspect(reason)

  defp dial(state) do
    with {:ok, token, state} <- session_token(state),
         {:ok, socket} <-
           Socket.connect(Troupe.Remote.Discovery.worker_url(state.endpoint), [
             {"authorization", "Bearer " <> token}
           ]) do
      state = %{state | socket: socket, status: :handshaking, error: nil, conn: make_ref()}

      # A worker reads the bearer header; the daemon's loopback socket reads `auth.token`
      # (PROTOCOL.md §1), so the token goes in both places. A plane session may be offered
      # tools this client hosts, and says so.
      send_request(state, {:internal, :initialize}, "initialize", %{
        protocol_version: Troupe.Remote.Discovery.wire_version(),
        client_info: client_info(state),
        capabilities: if(state.plane_url, do: %{tools: true}, else: %{}),
        auth: %{token: token}
      })
    else
      {:error, reason} -> state |> put_error(reason) |> schedule_reconnect()
      {:error, reason, state} -> state |> put_error(reason) |> schedule_reconnect()
    end
  end

  # A session on this machine's daemon is told what the rest of this client tells it
  # (`Link.client_info/0`): its name, and Local only where it is on, since the input this
  # connection gives the session is what puts it under Local only or takes it out. A pod's
  # worker is told the client's name, version and platform, as before.
  defp client_info(%{plane_url: nil}), do: Troupe.Client.Daemon.Link.client_info()

  defp client_info(_state) do
    %{
      name: "troupe",
      version: to_string(Application.spec(:troupe, :vsn)),
      platform: Troupe.Client.Daemon.Link.platform()
    }
  end

  # The plane mints session tokens; the client only reads `exp` to know when the
  # one it holds is too old to reconnect with.
  defp session_token(%{plane_url: nil, token: token} = state) when is_binary(token),
    do: {:ok, token, state}

  defp session_token(state) do
    case Tokens.session_token(state.session_id, name: state.tokens) do
      {:ok, token, false} -> {:ok, token, state}
      _ -> mint(state)
    end
  end

  defp mint(state) do
    mode = if state.session_state == :active, do: "activate", else: "read"

    case Plane.call(state.plane_url, "token.mint", %{
           session_id: state.session_id,
           mode: mode
         }) do
      {:ok, %{"token" => token}} ->
        Tokens.put_session_token(state.session_id, token, name: state.tokens)
        {:ok, token, state}

      {:ok, _other} ->
        {:error, :no_token, state}

      {:error, reason} ->
        {:error, reason, state}
    end
  end

  ## Frames

  defp handle_frame({:text, text}, state), do: dispatch(RPC.decode(text), state)

  defp handle_frame({:close, _code, reason}, state),
    do: state |> put_error({:closed, reason}) |> drop_socket() |> schedule_reconnect()

  defp dispatch({:result, id, result}, state) do
    case Map.pop(state.pending, id) do
      {nil, _pending} ->
        state

      {{{:internal, :initialize}, _method, _params}, pending} ->
        initialized(%{state | pending: pending}, result)

      {{{:internal, :subscribe}, _method, _params}, pending} ->
        subscribed(%{state | pending: pending}, result)

      {{{:internal, {:offer, _tries}}, _method, _params}, pending} ->
        registered(%{state | pending: pending})

      {{{:internal, _other}, _method, _params}, pending} ->
        %{state | pending: pending}

      {{from, method, _params}, pending} ->
        state = read_hash(%{state | pending: pending}, method, result)
        reply_and(state, from, command_result(method, result))
    end
  end

  defp dispatch({:error, id, error}, state) do
    case Map.pop(state.pending, id) do
      {nil, _pending} ->
        state

      # The session's refusal of an offer is the session's, not the connection's.
      {{{:internal, {:offer, tries}}, _method, _params}, pending} ->
        refused(%{state | pending: pending}, tries, error)

      # Nor is a refusal of its presence topic: the session streams on without it.
      {{{:internal, :presence}, _method, _params}, pending} ->
        %{state | pending: pending}

      {{{:internal, _step}, _method, _params}, pending} ->
        %{state | pending: pending}
        |> put_error({:rpc, RPC.describe(error)})
        |> drop_socket()
        |> schedule_reconnect()

      {{from, method, params}, pending} ->
        failed(%{state | pending: pending}, from, method, params, error)
    end
  end

  # The worker wraps every notification — `{"topic", "session_id", "event"}` — and
  # marks an ephemeral with `"ephemeral": true` inside it; the contract's example
  # puts the event at the top level, and the fake used to. Both are read.
  defp dispatch({:notification, "event", params}, state) do
    case unwrap_event(params) do
      %{"ephemeral" => true} = event -> ephemeral(state, event)
      event -> state |> lifecycle(event) |> durable(event)
    end
  end

  defp dispatch({:notification, "ephemeral", params}, state),
    do: ephemeral(state, unwrap_event(params))

  # The subscription is gone; the events are not. Re-subscribing from the
  # cursor is the whole recovery.
  defp dispatch({:notification, "resync_required", _params}, state),
    do: subscribe(%{state | subscribed?: false})

  defp dispatch({:notification, "auth.expiring", _params}, state), do: refresh_auth(state)

  defp dispatch({:notification, _method, _params}, state), do: state

  defp dispatch({:request, id, "tool.invoke", params}, state) do
    case Offer.route(state.offer, params["name"]) do
      {:ok, route} ->
        worker = self()
        {conn, sid} = {state.conn, state.session_id}

        _ =
          Task.start(fn ->
            answer = Offer.call(sid, params["call_id"], route, params["arguments"])
            send(worker, {:tool_answered, conn, id, answer})
          end)

        state

      :error ->
        message = "#{params["name"]} is not a tool this computer offered the session"
        send_reply(state, RPC.error_response(id, -32_005, message))
    end
  end

  defp dispatch({:request, id, _method, _params}, state),
    do: send_reply(state, RPC.method_not_found(id))

  defp dispatch(:ignore, state), do: state

  # Commands answer `{accepted: true}` and never the effect; the effect arrives
  # later as an event carrying the same `command_id`. `shell.run`'s also names the run,
  # which is what a kill is sent for.
  defp command_result("shell.run", result), do: {:ok, result}
  defp command_result(_method, %{"accepted" => true}), do: :ok
  defp command_result(_method, result), do: {:ok, result}

  # The hash of what this terminal read or wrote last, by the path the session answered.
  defp read_hash(state, method, %{"path" => path, "hash" => hash})
       when method in ["fs.read", "fs.upload"] and is_binary(path) and is_binary(hash),
       do: %{state | read_hashes: Map.put(state.read_hashes, file_key(path), hash)}

  defp read_hash(state, _method, _result), do: state

  # `session:/notes.md` and `notes.md` are one file of the session.
  defp file_key("session:/" <> path), do: file_key(path)
  defp file_key("./" <> path), do: file_key(path)
  defp file_key(path), do: path

  defp failed(state, from, method, params, error) do
    cond do
      not_here?(state, error) ->
        not_here(state, from, method, params, error)

      # An upload over a file that changed since this terminal read it: said in words, and
      # nothing more is offered; reading it again is what lets the next one through.
      method == "fs.upload" and RPC.reason(error) == :conflict ->
        path = params[:path]

        reply_and(
          state,
          from,
          {:error,
           "#{path} changed in the session since this terminal last read it; /save #{path} reads what it holds now"}
        )

      # An effort or a temperature the model or the ceiling will not take: the sentence is
      # the whole answer.
      method == "session.effort.set" and match?(%{"reason" => _}, error.data) ->
        reply_and(state, from, {:error, {:refused, error.data["reason"]}})

      RPC.reason(error) == :unauthenticated ->
        state = reply_and(state, from, {:error, RPC.describe(error)})
        state |> drop_socket() |> schedule_reconnect()

      # An agent that could not start from its log, which `session.repair` wakes past what
      # it cannot read: said as the error is, and marked so the caller can offer that.
      match?(%{"repairable" => true}, error.data) ->
        reply_and(state, from, {:error, {:repairable, RPC.describe(error)}})

      true ->
        reply_and(state, from, {:error, RPC.describe(error)})
    end
  end

  # A pod's word for a session it does not hold: `not_found` naming the session, which it
  # answers before it runs anything (PROTOCOL.md §6). A daemon session has nowhere else
  # to be, so there it is only an error.
  defp not_here?(%{plane_url: nil}, _error), do: false

  defp not_here?(state, error) do
    RPC.reason(error) == :not_found and
      case error.data do
        %{"kind" => "session"} -> true
        %{"session_id" => session_id} -> session_id == state.session_id
        _other -> false
      end
  end

  # The session has left this pod. Nothing ran, so an activating command is sent once
  # more, with the same command id, after the plane has opened the session wherever it is
  # now; a second refusal of the same command is answered. Anything else is answered, and
  # the connection goes after the session in `read` mode.
  defp not_here(state, from, method, params, error) do
    state = if state.session_state == :active, do: %{state | session_state: :dormant}, else: state
    command = params[:command_id]

    if method in @activating and is_binary(command) and not MapSet.member?(state.resent, command) do
      case do_activating(%{state | resent: MapSet.put(state.resent, command)}, from, method, params) do
        {:noreply, state} -> state
        {:reply, reply, state} -> state |> reply_and(from, reply) |> follow_later(error)
      end
    else
      state |> reply_and(from, {:error, RPC.describe(error)}) |> follow_later(error)
    end
  end

  defp follow_later(state, error),
    do: state |> put_error({:rpc, RPC.describe(error)}) |> drop_socket() |> schedule_reconnect()

  # What the log says about the session's tree, so an activating command after the pod
  # put the session to sleep (a drain, a fence, its idle timeout) goes through the plane
  # again instead of to a pod that no longer holds it. Only what is new since the cursor
  # counts, and only for a plane session: a daemon wakes its own sessions.
  defp lifecycle(%{plane_url: plane, session_state: current} = state, %{"type" => type} = event)
       when is_binary(plane) and current in [:active, :dormant] do
    if (Translate.seq(event) || 0) > state.cursor do
      case type do
        "session_dormant" ->
          %{state | session_state: :dormant}

        type when type in ["session_activated", "session_resumed"] ->
          %{state | session_state: :active}

        _other ->
          state
      end
    else
      state
    end
  end

  defp lifecycle(state, _event), do: state

  defp initialized(state, result) when is_map(result) do
    state = %{
      state
      | status: :up,
        error: nil,
        scopes: result["scopes"] || [],
        capabilities: result["capabilities"] || %{},
        max_message: max_message(result["limits"]),
        # Who this connection is, so a line another person sent is drawn with their name.
        memory: Translate.me(state.memory, get_in(result, ["principal", "subject"]))
    }

    publish_status(state)
    subscribe(state)
  end

  defp initialized(state, _result),
    do: state |> put_error(:bad_handshake) |> drop_socket() |> schedule_reconnect()

  defp max_message(%{"max_message_bytes" => limit}) when is_integer(limit) and limit > 0, do: limit
  defp max_message(_limits), do: nil

  defp subscribe(%{subscribed?: true} = state), do: state

  defp subscribe(state) do
    params = Map.merge(%{topic: "session:" <> state.session_id, level: "detail"}, start(state))
    state = send_request(state, {:internal, :subscribe}, "subscribe", params)
    %{state | subscribed?: true}
  end

  # Where the replay starts. A session this machine holds nothing of starts from its
  # latest checkpoint where the server keeps them; otherwise `from_seq` is the last seq
  # already held: the server replays what is after it, so the cursor itself, never
  # cursor + 1 (which skips an event).
  defp start(%{cursor: 0, from_checkpoint?: true, capabilities: %{"checkpoints" => true}}),
    do: %{from: "checkpoint"}

  defp start(state), do: %{from_seq: state.cursor}

  # An answer from the session's checkpoint: its events go into the journal at its
  # `through`, ahead of the replay after it.
  defp subscribed(state, %{"checkpoint" => %{} = checkpoint} = result) do
    case Translate.checkpoint(state.session_id, checkpoint, state.memory) do
      {:ok, events, memory} ->
        visibility = get_in(checkpoint, ["data", "facts", "visibility"])
        sensitive? = is_map(get_in(checkpoint, ["data", "facts", "sensitive"]))

        state = %{
          state
          | memory: memory,
            agent: state.agent || Translate.root_of(checkpoint),
            sensitive?: state.sensitive? or sensitive?
        }

        for event <- Journal.append(state.session_id, events), do: publish(state, event)

        state = %{
          state
          | cursor: max(state.cursor, checkpoint["data"]["through"]),
            visibility: if(is_binary(visibility), do: visibility, else: state.visibility),
            proposals:
              for(
                p <- get_in(checkpoint, ["data", "facts", "open_proposals"]) || [],
                is_map(p["data"]),
                do: p["data"]
              )
        }

        publish_status(state)
        subscribed(state, Map.delete(result, "checkpoint"))

      # A shape this client cannot read: from seq 1 on a new socket, before the replay
      # from the checkpoint's `through` has drawn anything.
      :unknown ->
        send(self(), :connect)
        %{drop_socket(state, keep_waiting: true) | from_checkpoint?: false}
    end
  end

  # The session is reached, which is what ends a run of failures: a pod that takes the
  # handshake and then answers `not_found` to the subscription has not reached it.
  defp subscribed(state, result) do
    head = if is_map(result), do: result["head_seq"], else: nil
    state = %{state | head_seq: head, misses: 0, backoff: Backoff.reset(state.backoff)}

    state =
      Enum.reduce(state.waiting, %{state | waiting: []}, fn
        # A file that is not text, held until the server had said whether it takes bytes.
        {from, :upload_later, %{path: path, content: content}}, acc ->
          case upload_any(acc, from, path, content) do
            {:reply, reply, acc} -> reply_and(acc, from, reply)
            {:noreply, acc} -> acc
          end

        {from, method, params}, acc ->
          send_request(acc, from, method, params)
      end)

    state |> presence() |> offer()
  end

  # Who else is here (root #58): the session's presence topic, beside its own and after
  # it, so this connection's own arrival is not news to it. A branch shown inside another
  # session's screen has its parent's. A server that refuses the topic costs nothing.
  defp presence(%{as: nil} = state) do
    params = %{topic: "presence:" <> state.session_id}
    send_request(state, {:internal, :presence}, "subscribe", params)
  end

  defp presence(state), do: state

  ## The person's own servers (root Decision 748)

  # A plane session's own window, reached active and with `control`: registering steers
  # the session and activates it, so a reader or a dormant session is offered nothing, and
  # a branch shown inside another session's screen is not asked about on its own. The
  # daemon is asked from a task, and what it says comes back tagged with this socket. A
  # session that has refused the person's tools outright is offered nothing again in this
  # attachment (root Decision 862).
  defp offer(%{offer: %{refused: refused}} = state) when is_binary(refused), do: state

  defp offer(%{plane_url: plane, as: nil, session_state: :active, status: :up} = state)
       when is_binary(plane) do
    if "control" in state.scopes do
      worker = self()
      conn = state.conn
      _ = Task.start(fn -> send(worker, {:offer_collected, conn, Offer.collect()}) end)
    end

    state
  end

  defp offer(state), do: state

  defp collected(state, {:error, reason}) do
    publish_note(state, "your own MCP servers were not offered to this session: #{said(reason)}")
    state
  end

  defp collected(state, {:ok, []}), do: state

  defp collected(state, {:ok, tools}) do
    offer = Offer.put(state.offer, tools)
    state = %{state | offer: offer}
    if offer.key == offer.declined, do: state, else: register(state, nil, 0)
  end

  # Without a challenge the session answers with one; with it, it takes the tools.
  defp register(state, challenge, tries) do
    params = %{command_id: RPC.command_id(), tools: state.offer.tools}

    params =
      if challenge, do: Map.put(params, :consent, consent(state, challenge)), else: params

    send_request(state, {:internal, {:offer, tries}}, "tools.register", addressed(state, params))
  end

  defp consent(state, challenge) do
    case Credentials.fetch(state.plane_url) do
      {:ok, %{sub: sub}} when is_binary(sub) -> %{challenge: challenge, confirmed_by: sub}
      _ -> %{challenge: challenge}
    end
  end

  # Said once for the attachment, and again only for a different set of tools.
  defp registered(%{offer: offer} = state) do
    state = %{state | offer: %{offer | registered: offer.key}}

    if offer.registered == offer.key do
      state
    else
      names = Enum.join(Offer.names(offer), ", ")

      write_notes(%{
        state
        | notes: state.notes ++ ["your own MCP servers' tools offered to this session: #{names}"]
      })
    end
  end

  # A challenge for tools the person allowed in this attachment is answered with their
  # consent; one that ran out while it travelled is answered again, twice, and then it is
  # the session's fault. Anything else is a question for the person. A session that takes
  # no person's tools at all (`forbidden`: the platform's switch, or its worker profile's
  # `personalTools: forbid`, root Decision 862) is told so once, with its reason, and is
  # not offered them again on a later socket.
  defp refused(state, tries, error) do
    challenge = is_map(error.data) && error.data["challenge"]

    cond do
      RPC.reason(error) == :forbidden ->
        reason = RPC.describe(error)
        publish_note(state, "your own MCP servers are not offered to this session: #{reason}")
        %{state | offer: %{state.offer | refused: reason}}

      RPC.reason(error) != :consent_required or not is_binary(challenge) ->
        publish_note(
          state,
          "your own MCP servers were not offered to this session: #{RPC.describe(error)}"
        )

        state

      state.offer.key == state.offer.allowed and tries < 3 ->
        register(state, challenge, tries + 1)

      state.offer.key == state.offer.allowed ->
        publish_note(
          state,
          "your own MCP servers were not offered: the session kept asking for consent"
        )

        state

      true ->
        ask(state, challenge, error.data["prompt"])
    end
  end

  # The question goes in the session's window as an approval: `y` offers the tools, `n`
  # does not. One already out about the same tools waits for its answer, which goes with
  # the newest challenge; one about other tools is replaced.
  defp ask(%{offer: %{asking: %{key: key} = asking} = offer} = state, challenge, _prompt)
       when key == offer.key,
       do: %{state | offer: %{offer | asking: %{asking | challenge: challenge}}}

  defp ask(state, challenge, prompt) do
    state = if state.offer.asking, do: close_ask(state, :deny), else: state
    state = ensure_window(state)

    asking = %{
      call_id: "offer-" <> RPC.command_id(),
      key: state.offer.key,
      challenge: challenge,
      prompt: if(is_binary(prompt), do: prompt, else: "Let this session run tools on your machine?")
    }

    state = %{state | offer: %{state.offer | asking: asking}}
    Enum.each(asking_events(state), &publish(state, &1))
    state
  end

  defp asking_events(%{offer: %{asking: nil}}), do: []

  defp asking_events(%{offer: %{asking: asking} = offer} = state) do
    name = "#{asking.prompt} #{Enum.join(Offer.names(offer), ", ")}"

    [
      Troupe.Event.transient(state.session_id, state.agent || "root", :approval_requested, %{
        call_id: asking.call_id,
        name: name,
        preview: nil
      })
    ]
  end

  defp close_ask(%{offer: %{asking: asking} = offer} = state, decision) do
    notify(state, state.agent || "root", :approval_answered, %{
      call_id: asking.call_id,
      decision: decision
    })

    %{state | offer: %{offer | asking: nil}}
  end

  defp decide(%{offer: %{asking: asking}} = state, allow?) do
    state = close_ask(state, if(allow?, do: :allow, else: :deny))
    offer = state.offer

    cond do
      not allow? ->
        %{state | offer: %{offer | declined: asking.key}}

      state.status == :up and asking.key == offer.key ->
        register(%{state | offer: %{offer | allowed: asking.key}}, asking.challenge, 1)

      true ->
        %{state | offer: %{offer | allowed: asking.key}}
    end
  end

  defp tool_answer(id, {:ok, result}), do: RPC.response(id, result)
  defp tool_answer(id, {:error, message}), do: RPC.error_response(id, -32_010, message)

  defp send_reply(state, frame) do
    case Socket.send_text(state.socket, frame) do
      {:ok, socket} -> %{state | socket: socket}
      {:error, _reason} -> state
    end
  end

  ## Events

  defp unwrap_event(%{"event" => %{} = event}), do: event
  defp unwrap_event(params), do: params

  defp durable(state, %{} = params) do
    {events, memory} = Translate.durable(state.session_id, params, state.memory)

    state = %{
      state
      | memory: memory,
        agent: state.agent || Translate.root_of(params),
        visibility: given(params) || state.visibility,
        sensitive?: state.sensitive? or marked?(params),
        proposals: proposed(state.proposals, params),
        repositories: held(params) || state.repositories
    }

    state =
      case Journal.append(state.session_id, events) do
        [] ->
          state

        kept ->
          # Anything still buffered belongs before this event on screen. The durable copy
          # of a line typed here is published too: the window knows the line it drew by its
          # command id, and a worker restarted since the send would not.
          state = flush_deltas(state)

          for event <- kept, do: publish(state, event)

          %{state | cursor: max(state.cursor, Translate.seq(params) || state.cursor)}
      end

    if given(params) || held(params) || marked?(params), do: publish_status(state)
    write_notes(state)
  end

  defp durable(state, _params), do: state

  # The session given to its team or taken back, as its log says.
  defp given(%{"type" => "session_visibility_changed", "data" => %{"visibility" => v}}), do: v
  defp given(_params), do: nil

  # The session became sensitive, as its log says.
  defp marked?(%{"type" => "session_marked_sensitive"}), do: true
  defp marked?(_params), do: false

  # What the harness proposed and nobody answered yet, as the log says.
  defp proposed(open, %{"type" => "proposal_made", "data" => %{"id" => id} = data}),
    do: Enum.reject(open, &(&1["id"] == id)) ++ [data]

  defp proposed(open, %{"type" => "proposal_answered", "data" => %{"id" => id}}),
    do: Enum.reject(open, &(&1["id"] == id))

  defp proposed(open, _params), do: open
  # The repositories it holds now, as its log says each time one moves.
  defp held(%{"type" => "session_repository_changed", "data" => %{"repositories" => list}})
       when is_list(list),
       do: for(%{"repository" => full} <- list, is_binary(full), do: full)

  defp held(_params), do: nil

  # The client's own lines go into the window once there is one, stamped after whatever
  # opened it: written earlier, they would sort ahead of the session's first events, which
  # a window rebuilt from the journal has no window yet to draw.
  defp write_notes(%{notes: []} = state), do: state
  defp write_notes(%{agent: nil} = state), do: state

  defp write_notes(state) do
    events =
      for {type, data} <- state.notes do
        %Troupe.Event{
          session_id: state.session_id,
          agent_path: state.agent,
          type: type,
          ts: System.system_time(:millisecond),
          data: data
        }
      end

    for event <- Journal.append(state.session_id, events), do: publish(state, event)
    %{state | notes: []}
  end

  defp ephemeral(state, %{"type" => "llm_delta"} = params) do
    agent = Translate.agent_of(params) || state.agent || "session"
    data = params["data"] || %{}

    # The worker says what kind of delta it is; only text and reasoning are shown as
    # they stream. A tool-use fragment lands whole in `llm_response`.
    case data["kind"] do
      kind when kind in [nil, "text"] ->
        buffer_delta(state, agent, data["text"] || "", data["reasoning"] == true)

      kind when kind in ["reasoning", "thinking"] ->
        buffer_delta(state, agent, data["text"] || "", true)

      _other ->
        state
    end
  end

  defp ephemeral(state, %{} = params) do
    {events, memory} = Translate.ephemeral(state.session_id, params, state.memory)
    for event <- events, do: publish(state, event)
    %{state | memory: memory}
  end

  defp ephemeral(state, _params), do: state

  # Deltas are coalesced into one event per frame interval and capped: they are
  # allowed to be dropped, and the completed message always arrives durably.
  defp buffer_delta(state, _agent, "", _reasoning?), do: state

  defp buffer_delta(%{delta_bytes: bytes} = state, _agent, _text, _reasoning?)
       when bytes >= @delta_cap,
       do: state

  defp buffer_delta(state, agent, text, reasoning?) do
    deltas = Map.update(state.deltas, agent, [{text, reasoning?}], &[{text, reasoning?} | &1])

    %{state | deltas: deltas, delta_bytes: state.delta_bytes + byte_size(text)}
    |> schedule_flush()
  end

  defp schedule_flush(%{flush_ref: ref} = state) when ref != nil, do: state

  defp schedule_flush(state),
    do: %{state | flush_ref: Process.send_after(self(), :flush_deltas, @flush_ms)}

  defp flush_deltas(%{deltas: deltas} = state) when map_size(deltas) == 0, do: state

  # Coalescing keeps the reasoning flag bound to the text that earned it: each run of
  # reasoning and each run of text in a frame is flushed as its own event, in order.
  # Mixing the two into one text blurred the boundary the UI collapses on: a model that
  # thinks and answers within one frame had its reasoning streamed as its answer, and
  # never drawn as reasoning (TUI Decision 161).
  defp flush_deltas(state) do
    for {agent, chunks} <- state.deltas,
        [{_text, reasoning?} | _] = run <- chunks |> Enum.reverse() |> Enum.chunk_by(&elem(&1, 1)) do
      text = Enum.map_join(run, &elem(&1, 0))
      data = if reasoning?, do: %{text: text, reasoning: true}, else: %{text: text}
      notify(state, agent, :llm_delta, data)
    end

    %{state | deltas: %{}, delta_bytes: 0}
  end

  ## Auth

  # `auth.expiring` is answered on the same connection: mint through the plane,
  # send `auth.refresh`, keep streaming. Reconnecting would cost a replay.
  # A laptop's session steered through the plane (root #58) is renewed as it was opened,
  # with `remote.open` again (`:renew`); the plane answers the renewal itself.
  defp refresh_auth(%{plane_url: nil, renew: renew} = state) when is_function(renew, 0) do
    case renew.() do
      {:ok, token} ->
        send_request(%{state | token: token}, {:internal, :auth}, "auth.refresh", %{
          auth: %{token: token}
        })

      {:error, reason} ->
        publish_note(
          state,
          "the plane did not renew this session's token (#{inspect(reason)}); it reconnects"
        )

        state
    end
  end

  defp refresh_auth(%{plane_url: nil} = state), do: state

  defp refresh_auth(state) do
    case mint(state) do
      {:ok, token, state} ->
        send_request(state, {:internal, :auth}, "auth.refresh", %{auth: %{token: token}})

      {:error, reason, state} ->
        publish_note(
          state,
          "session token could not be refreshed (#{inspect(reason)}); sign in again with troupe login"
        )

        put_error(state, {:login_required, reason})
    end
  end

  ## Reopening

  # `session.open` is what turns a dormant session into a live one, and what a
  # moved session is followed with. The endpoint it returns may be a different
  # worker, so the socket is dropped and rebuilt against whatever it says.
  defp reopen(%{plane_url: nil} = state, _mode), do: {:ok, state}

  defp reopen(state, mode) do
    case Plane.call(state.plane_url, "session.open", %{
           session_id: state.session_id,
           mode: to_string(mode)
         }) do
      # Woken on a full profile, it waits for a place as a new session does: no endpoint
      # yet, and the plane is asked again as `retry_after_ms` says until it has one. What
      # was sent is not held, since the plane keeps no prompt for a wake; the caller is
      # told to send it again once the session is awake, which a note says.
      {:ok, %{"state" => "pending"} = result} ->
        state = %{state | session_state: :pending, error: nil, not_woken: NotWoken.of(result)}
        publish_status(state)
        ms = max(result["retry_after_ms"] || 2_000, 250)
        Process.send_after(self(), :placed?, ms)

        {:error, "#{waiting_line(result)}; send this again then", state}

      {:ok, %{} = result} ->
        if is_binary(result["token"]),
          do: Tokens.put_session_token(state.session_id, result["token"], name: state.tokens)

        # Where the plane has just put it, so the next attempt goes straight there, and a
        # worker that had given up is trying again.
        state = %{
          state
          | endpoint: result["endpoint"] || state.endpoint,
            session_state: session_state(result["state"]) || :active,
            misses: 0,
            error: nil,
            not_woken: nil
        }

        publish_status(state)
        {:ok, state |> drop_socket(keep_waiting: true) |> connect()}

      # Parked read-only because its pods could not wake it: said so from now on, with what
      # failed, and nothing activates it again.
      {:error, %{data: %{"activation_error" => %{}} = data} = refused} ->
        state = %{state | session_state: :read_only, not_woken: NotWoken.of(data)}
        publish_status(state)
        {:error, refused, state}

      {:error, reason} ->
        {:error, reason, state}
    end
  end

  # Its pods could not wake it: what failed and when the plane tries next.
  defp waiting_line(%{"step" => "not_woken"} = answer) do
    case NotWoken.of(answer) do
      nil -> "the session could not be woken; the plane tries again by itself"
      error -> error |> NotWoken.line(false) |> String.trim_trailing(".")
    end
  end

  # Given a pod, the plane still answers `pending` until that pod has made the session.
  defp waiting_line(%{"step" => "pod_starting"}),
    do: "the pod is starting the session: it is awake once the pod has it"

  defp waiting_line(%{"profile" => profile}) when is_binary(profile),
    do: "waiting for a free place in #{profile}: the session wakes by itself when one frees"

  defp waiting_line(_answer),
    do: "waiting for a free place: the session wakes by itself when one frees"

  # Asked again while the session waits for a place. Placed, it is connected and a note
  # says it is awake; still waiting, `reopen/2` has scheduled the next ask; a plane that
  # does not answer is asked again; refused, the note says why and nothing more is asked.
  defp placed?(state) do
    case reopen(state, :activate) do
      {:ok, state} ->
        publish_note(state, "the session has its place and is awake; send what you wrote again")
        state

      {:error, waiting, state} when is_binary(waiting) ->
        state

      {:error, %{code: _code} = refused, state} ->
        state = %{state | session_state: :dormant}
        publish_status(state)
        publish_note(state, "the session did not wake: #{RPC.describe(refused)}")
        state

      {:error, _unreachable, state} ->
        Process.send_after(self(), :placed?, 2_000)
        state
    end
  end

  @doc false
  @spec session_state(term()) :: atom() | nil
  def session_state("active"), do: :active
  def session_state("dormant"), do: :dormant
  def session_state("read_only"), do: :read_only
  # A private session somebody erased whose key is not destroyed yet (root Decision 756).
  def session_state("erasure_pending"), do: :erasure_pending
  def session_state("erased"), do: :erased
  def session_state(state) when is_atom(state) and not is_nil(state), do: state
  def session_state(_other), do: nil

  ## Housekeeping

  defp publish_status(state) do
    capability =
      Capability.of(
        state.session_state,
        state.scopes,
        state.status == :up,
        state.error,
        state.not_woken
      )

    notify(
      state,
      state.agent || "session",
      :remote_status,
      capability
      |> Map.put(:endpoint, state.endpoint)
      |> Map.put(:plane_url, state.plane_url)
      |> Map.put(:relayed?, relayed?(state))
      # What the server takes beyond the contract's core, as it said at `initialize`: an
      # Always allow that writes the person's rule (a daemon's; a pod's rules are its profile's), and an
      # artifact attached by name, its files fetched by the server.
      |> Map.put(:always_allow?, state.capabilities["approval_allow_always"] == true)
      |> Map.put(:attach_artifact?, state.capabilities["fs_upload_artifact"] == true)
      |> Map.put(:only_me?, only_me?(state))
      |> Map.put(:sensitive?, state.sensitive?)
      |> Map.put(:repositories, state.repositories || [])
    )
  end

  # Only its owner's and the people invited: as the plane or the log said it last where
  # either did (root #1169), else as the listing the session was opened from said.
  defp only_me?(%{visibility: visibility} = state) when is_binary(visibility),
    do: visibility == "private" and state.owner?

  defp only_me?(state), do: state.only_me

  # A laptop's session reached through the plane whose approvals are answered once from
  # here: its daemon says `relayed` in `initialize`, and one that takes an answer for the
  # rest of the session from here as well says `relayed_allow_session`, and is answered as
  # any other session is.
  defp relayed?(state),
    do:
      state.capabilities["relayed"] == true and state.capabilities["relayed_allow_session"] != true

  defp publish_note(state, text),
    do: notify(state, state.agent || "session", :notice, %{text: text})

  # The window a remote session's transcript lives in is named by the first
  # event that mentions an agent. Input typed before anything has arrived (a
  # session created a moment ago) opens it from the profile instead, which is
  # the same spelling a local branch of that profile would have.
  defp ensure_window(%{agent: agent} = state) when is_binary(agent), do: state

  # A branch's window was opened by the parent's client when it created the session;
  # the branch itself only needs to know which agent its input goes to.
  defp ensure_window(%{as: {_sid, _window}} = state),
    do: %{state | agent: "root", memory: Translate.remember(state.memory, "root")}

  defp ensure_window(state) do
    root = "root"

    spawned = %Troupe.Event{
      session_id: state.session_id,
      agent_path: root,
      type: :branch_spawned,
      ts: System.system_time(:millisecond),
      data: %{name: state.profile, isolation: state.isolation, prompt: ""}
    }

    for event <- Journal.append(state.session_id, [spawned]), do: publish(state, event)

    %{state | agent: root, memory: Translate.remember(state.memory, root)}
  end

  # The contract's three edits (PROTOCOL.md §6): `add` carries the item's text as
  # `content`; `cancel` and `complete` name an item by its `id`.
  defp todo_change({:add, text}), do: %{action: "add", content: text}
  defp todo_change({:cancel, id}), do: %{action: "cancel", id: id}
  defp todo_change({:complete, id}), do: %{action: "complete", id: id}

  defp drop_socket(state, opts \\ []) do
    _ = state.socket && Socket.close(state.socket)

    for {_id, {from, _method, _params}} <- state.pending,
        do: reply_and(state, from, {:error, :disconnected})

    waiting =
      if Keyword.get(opts, :keep_waiting, false) do
        state.waiting
      else
        for {from, _method, _params} <- state.waiting,
            do: reply_and(state, from, {:error, :disconnected})

        []
      end

    %{state | socket: nil, status: :down, pending: %{}, waiting: waiting, subscribed?: false}
  end

  # A plane session is looked for ten times in a row after it was lost, and then given up
  # on; a daemon session is tried for as long as it takes, since the daemon is the only
  # place it can be (Decision 116 bounds a headless run on its own).
  defp schedule_reconnect(%{plane_url: plane, misses: misses} = state)
       when is_binary(plane) and misses >= @max_tries do
    give_up(state, "#{@max_tries} tries reached no worker (#{said(state.error)})")
  end

  defp schedule_reconnect(state) do
    {delay, backoff} = Backoff.next(state.backoff)
    Process.send_after(self(), :connect, delay)
    publish_status(state)
    %{state | backoff: backoff, status: :down, misses: state.misses + 1}
  end

  defp put_error(state, reason) do
    Logger.debug("worker #{state.session_id}: #{inspect(reason)}")
    %{state | error: reason}
  end

  ## Publishing

  # Where an event goes: to this session's subscribers as it is, or — for a branch shown
  # inside another session's screen — to that session's, under the window's name. The
  # journal keeps the branch's own spelling; only what reaches a screen is renamed.
  # The parent's client opened a branch's window itself, with the branch's real name and
  # session id; the one this session's translation would open (named after `root`) stays
  # in the journal and off the screen.
  defp publish(%{as: {_sid, _window}}, %Troupe.Event{type: :branch_spawned}), do: :ok
  defp publish(state, %Troupe.Event{} = event), do: Events.publish(out(state, event))

  defp notify(state, agent, type, data),
    do: publish(state, Troupe.Event.transient(state.session_id, agent, type, data))

  defp out(%{as: nil}, event), do: event

  defp out(%{as: {sid, window}} = state, %Troupe.Event{} = event) do
    remember_call(state, event)
    %{event | session_id: sid, agent_path: Branch.rewrite(event.agent_path, window)}
  end

  # A page of a branch's history, spelled as the parent's screen spells the branch; the
  # page's own opening of the window stays in it, since the page is folded on its own.
  defp paged_as(event, nil), do: event

  defp paged_as(%Troupe.Event{} = event, {sid, window}),
    do: %{event | session_id: sid, agent_path: Branch.rewrite(event.agent_path, window)}

  # An approval or a question a branch asks, the budget's included, is answered through the
  # parent's session id, so the client finds its way back to this session by the call id.
  # The registration dies with this process, like the window it belongs to.
  defp remember_call(%{as: {sid, _}} = state, %Troupe.Event{type: type, data: %{call_id: call_id}})
       when type in @asks do
    _ = Registry.register(Troupe.Client.Registry, {:call, sid, call_id}, state.session_id)
    :ok
  end

  defp remember_call(_state, _event), do: :ok

  # A worker that starts again, after a crash or with its parent's session opened again,
  # resumes past what it had seen, so a request asked of the one before it is not seen
  # again: what the branch's journal says it still asks is registered as it starts.
  defp remember_asked(%{as: {_sid, _window}} = state) do
    state.session_id
    |> Journal.all()
    |> Enum.reduce(%{}, fn
      %Troupe.Event{type: type, data: %{call_id: id}} = event, open when type in @asks ->
        Map.put(open, id, event)

      %Troupe.Event{type: type, data: %{call_id: id}}, open when type in @answers ->
        Map.delete(open, id)

      _event, open ->
        open
    end)
    |> Enum.each(fn {_id, event} -> remember_call(state, event) end)
  end

  defp remember_asked(_state), do: :ok
end
