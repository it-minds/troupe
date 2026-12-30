defmodule Troupe do
  @moduledoc """
  The client API: start a session, feed it input, watch what happens.

  These are the only synchronous calls into a session from outside. Everything the
  agents do among themselves is async `send` plus monitors — see `docs/developer/architecture.md`
  for why (mutual calls between a parent and a child deadlock the moment both are
  busy).

      {:ok, session} = Troupe.start_session(workspace: ".")
      Troupe.subscribe(session.id)
      Troupe.send_input(session.id, "add a test for Foo.bar/1")

  """

  alias Troupe.Agent.Definitions
  alias Troupe.Agent.Server, as: Agent
  alias Troupe.Commands.Local, as: CommandFiles
  alias Troupe.{Events, Mounts, Registry, Session, Sessions, Skills, Workflow}
  alias Troupe.LLM.Catalog.Refresher
  alias Troupe.Onboard.Notice
  alias Troupe.Protocol.{Event, Origin}
  alias Troupe.Session.{Approvals, Blobs, Checkpoint, History, Log, Questions, Watcher}
  alias Troupe.Session.Log.Source
  alias Troupe.Sessions.{Archive, Fork, Index, Lifespan, Pin, Title, Unseen}

  require Logger

  @type session :: %{id: String.t(), pid: pid(), workspace: Troupe.Workspace.t()}

  @doc """
  Start a session over a workspace directory.

  Options: `:workspace`, `:agent` (starting profile), `:task` (a first message),
  `:session_id`, `:config_overrides`, `:definitions`, `:fake`, `:mounts`, `:bundle`
  (`%{version, hash, channel, dir}`), `:kind` (`:local` or `:team`), `:origin`,
  `:parent` (the session id this one is a branch of), `:hold_auto` (no agent's `auto` and
  no MCP server's `permission: auto` applies: a branch a saved comment started).

  An `:agent` the session's definitions do not have is `{:error, {:unknown_agent, name}}`,
  or `{:error, {:not_on_profile, name}}` where the profile's agents rule took it away, and
  nothing starts. A branch refused so says it in its parent's log, once for each sentence:
  a librarian a profile denies is a job the harness does not do there, which the person
  hears about rather than finds missing.
  """
  @spec start_session(keyword()) :: {:ok, session()} | {:error, term()}
  def start_session(opts \\ []) do
    with {:ok, session_opts} <- Session.build_opts(opts),
         :ok <- Session.defined(session_opts) do
      start_built(session_opts)
    else
      {:error, {kind, name} = reason} when kind in [:unknown_agent, :not_on_profile] ->
        noted(Keyword.get(opts, :parent), kind, name)
        {:error, reason}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Said under the parent's root as a `config_note`, as what the configuration did to the
  # session; not said again while the parent's log already says it, so a watcher that
  # meets the same missing agent at every comment fills no log with it.
  defp noted(nil, _kind, _name), do: :ok

  defp noted(parent, kind, name) do
    message = not_started(kind, name)

    said? =
      Enum.any?(events(parent), &(&1.type == "config_note" and &1.data["message"] == message))

    unless said? do
      Log.append(parent, Session.root_path(), :config_note, %{
        "key" => "agents",
        "message" => message
      })
    end

    :ok
  catch
    :exit, _not_running -> :ok
  end

  defp not_started(:not_on_profile, name),
    do:
      "#{name} was not started: this profile's agents rule takes it away, so its job is not done here"

  defp not_started(:unknown_agent, name),
    do: "#{name} was not started: no agent of that name is defined here"

  defp start_built(session_opts) do
    # Read before the tree starts. The tree appends on its way up — `agent_started` among
    # others — so by the time the first durable event is written the log is not empty, and
    # "is this a reopen" has to be asked of what was on disk before any of this run's
    # events were.
    previously = previous_events(session_opts)

    with {:ok, pid} <- Sessions.start_session(session_opts) do
      session_id = Keyword.fetch!(session_opts, :session_id)
      workspace = Keyword.fetch!(session_opts, :workspace)
      # The agent it runs: the one its root was last switched to, which its replay comes
      # back on, or the one it was started on (Decision 841).
      profile = Index.switched_to(previously) || Keyword.fetch!(session_opts, :profile)

      Index.register(session_id, pid, %{
        workspace: workspace.root_real,
        profile: profile,
        parent: Keyword.get(session_opts, :parent),
        kind: kind_of(previously, session_opts),
        owner: owner_of(previously, session_opts),
        # What started it, where something did, as its row says it: a schedule on this
        # computer or a plane's trigger, from its first `session_created` or this start.
        origin: Origin.row(origin_of(previously, session_opts)),
        # Where its log and blobs are, which the index reads it from once it is dormant and
        # an erasure deletes (Decision 855).
        state_dir: Keyword.fetch!(session_opts, :config).state_dir
      })

      # The event that says what this session is, so a listing can be rebuilt from the
      # log alone — which is what makes a dormant session visible. Not the first event
      # in the file: the tree starts before this is appended and its `agent_started` is
      # already in, which has been true since stage 1.
      #
      # Only the *first*. `resume/2` is `start_session/1` with a session id, so every
      # resume used to append a second `session_created` — a log with three of them was a
      # log that had been opened three times, and a reader had no way to tell that from a
      # session that had been created three times. A resume appends `session_resumed`
      # instead, which has been in the schema since stage 2 and was never emitted.
      opened(session_id, session_opts, workspace, previously)

      # What this session may touch, and at what mode, recorded once — but only when
      # there is something to say. A local session has `session:/` and nothing else,
      # which is the default and not worth a line in every log; a session with a team or
      # org volume records it, so that what it was allowed to see is part of its history
      # even after the pod that resolved it has been replaced.
      if shared_mounts?(workspace.mounts) do
        Log.append(
          session_id,
          Session.root_path(),
          :mounts_resolved,
          Mounts.to_json(workspace.mounts)
        )
      end

      skipped(session_id, session_opts, previously)
      onboarding(session_id, session_opts)

      # The model catalog is refreshed in the background when it is stale (Decision 778):
      # this session started with the cache as it was and never waits. Not on a pod,
      # whose model is its profile's business.
      if Keyword.get(session_opts, :kind, :local) == :local,
        do: Refresher.check(Keyword.fetch!(session_opts, :config))

      {:ok, %{id: session_id, pid: pid, workspace: workspace}}
    end
  end

  defp opened(session_id, session_opts, workspace, previously) do
    case Enum.find(previously, &(&1.type == "session_created")) do
      nil ->
        Log.append(session_id, Session.root_path(), :session_created, created_data(session_opts))
        fired(session_id, Keyword.get(session_opts, :origin))

      created ->
        Log.append(
          session_id,
          Session.root_path(),
          :session_resumed,
          resumed_data(previously, created, workspace)
        )
    end
  end

  # One event for all seven ways a session is started by something other than a person at
  # a keyboard. `session_created` already carries the origin, but as an opaque object
  # whose shape is the plane's business; this is the normalised claim a reader can group
  # by — which source, under which document, on whose authority, against which key.
  #
  # Only on creation, and only from the origin the plane sent. A resume appends nothing:
  # a session is fired once, however many times it is opened, and a second
  # `trigger_fired` would read as a second run.
  defp fired(session_id, origin) do
    case Origin.fired(origin) do
      nil -> :ok
      data -> Log.append(session_id, Session.root_path(), :trigger_fired, data)
    end
  end

  # Which kind of session this is, as its first `session_created` says: a resume is not
  # told, and a private session woken by an input is still a private one.
  defp kind_of(previously, session_opts) do
    case Enum.find(previously, &(&1.type == "session_created")) do
      %{data: %{"kind" => kind}} when is_binary(kind) -> kind
      _ -> session_opts |> Keyword.get(:kind, :local) |> to_string()
    end
  end

  # What started it, the same way: the first `session_created`'s `origin`, or this start's.
  defp origin_of(previously, session_opts) do
    case Enum.find(previously, &(&1.type == "session_created")) do
      %{data: %{"origin" => origin}} -> origin
      _ -> Keyword.get(session_opts, :origin)
    end
  end

  # Whose it is, the same way: the first `session_created`'s `owner`, or for a new session
  # the one `created_data/1` is about to write.
  defp owner_of(previously, session_opts) do
    case Enum.find(previously, &(&1.type == "session_created")) do
      %{data: data} when is_map(data) -> data["owner"]
      _ -> Keyword.get(session_opts, :owner) || linked_owner()
    end
  end

  # What was on disk before this run. Empty for a session nobody has opened before,
  # which is the whole of the test for "created" against "resumed".
  defp previous_events(session_opts) do
    Log.read_session(
      Keyword.fetch!(session_opts, :session_id),
      Keyword.get(session_opts, :config, %Troupe.Config{}) |> Map.get(:state_dir)
    )
  end

  # How long it was asleep, and whether it came back somewhere else. `moved` is the field
  # Cursor's warning is about and the reason `session_resumed` carries it: a snapshot
  # preserves disk and nothing else, so a tree restored from an archive is the files and
  # not the processes, the shell history, or anything else that was running.
  defp resumed_data(previously, created, workspace) do
    %{
      "dormant_ms" => dormant_ms(previously),
      "moved" => moved?(created, workspace)
    }
  end

  defp dormant_ms([]), do: 0

  defp dormant_ms(events) do
    last = List.last(events)

    case last.ts && DateTime.from_iso8601(to_string(last.ts)) do
      {:ok, at, _offset} -> max(DateTime.diff(DateTime.utc_now(), at, :millisecond), 0)
      _ -> 0
    end
  end

  # Against what `session_created` recorded, because that is the only thing in the log
  # that claims where the session was.
  defp moved?(%{data: %{"workspace" => recorded}}, workspace) when is_binary(recorded) do
    recorded != workspace.root_real
  end

  defp moved?(_created, _workspace), do: false

  defp linked_owner do
    case Troupe.Identity.get() do
      nil -> nil
      identity -> identity.subject
    end
  end

  # The agent and skill files this start found and did not read, each with why (Decision
  # 826): on a pod, a working copy's file of a name the bundle has; in a worktree, one the
  # main checkout has not committed. With them, the workspace's agents, skills, commands
  # and workflows that are really outside it, a skill whose `SKILL.md` can't be read, and
  # what its `skills.json` links from outside the repository while it is not trusted
  # (Decision 829). Read again at every start, as the definitions are,
  # and written when the list differs from the one the log last recorded, so a session
  # that keeps the same file through many activations says so once, and one whose file
  # went away says that too.
  defp skipped(session_id, session_opts, previously) do
    workspace = Keyword.fetch!(session_opts, :workspace)
    bundle = Keyword.get(session_opts, :bundle)

    files =
      session_opts
      |> Keyword.fetch!(:definitions)
      |> Definitions.skipped()
      |> Kernel.++(Skills.skipped(bundle, workspace.root_real, trusted: workspace.trusted?))
      |> Kernel.++(CommandFiles.skipped(workspace.root_real))
      |> Kernel.++(Workflow.skipped(workspace.root_real))
      |> Enum.map(&Definitions.skipped_to_json/1)

    last =
      previously
      |> Enum.reverse()
      |> Enum.find_value([], &(&1.type == "files_skipped" && &1.data["files"]))

    if files != last,
      do: Log.append(session_id, Session.root_path(), :files_skipped, %{"files" => files})
  end

  # What `troupe onboard` would do in this workspace (Decision 827), said at every start
  # while it is due and not declined, with what a client's start asks next (`due`,
  # `brief_due`, Decision 835): on the person's own machine, by a session with no bundle,
  # and nothing written. A failure here is the notice's, never the session's.
  defp onboarding(session_id, session_opts) do
    config = Keyword.fetch!(session_opts, :config)

    if Keyword.get(session_opts, :kind, :local) == :local and
         Keyword.get(session_opts, :bundle) == nil do
      workspace = Keyword.fetch!(session_opts, :workspace)

      case Notice.due(workspace.root_real,
             state_dir: config.state_dir,
             config: config,
             memory: config.memory != false
           ) do
        nil -> :ok
        data -> Log.append(session_id, Session.root_path(), :onboarding_suggested, data)
      end
    end
  rescue
    error ->
      Logger.warning("onboarding: no notice for this session: #{Exception.message(error)}")
      :ok
  end

  defp shared_mounts?(nil), do: false

  defp shared_mounts?(%Mounts{entries: entries}), do: Enum.any?(entries, &(&1.kind != :session))

  # What the session is: where, under which profile, of which kind, on which bundle,
  # and started by what. The optional fields are left out rather than written as null,
  # so a local session's first event carries the fields it always did plus its kind.
  defp created_data(session_opts) do
    workspace = Keyword.fetch!(session_opts, :workspace)
    bundle = Keyword.get(session_opts, :bundle)

    %{
      "workspace" => workspace.root_real,
      "profile" => Keyword.fetch!(session_opts, :profile),
      "visibility" => "private",
      "kind" => session_opts |> Keyword.get(:kind, :local) |> to_string()
    }
    |> put_present("bundle_version", bundle && bundle[:version] && to_string(bundle[:version]))
    # What this session was allowed to see, by name. Recorded here so the log answers
    # "what could this session have used" for as long as the log exists — without the
    # reader having to know what the bundle said that day, nor which grant the team had.
    |> put_present("entitlements", bundle && bundle[:entitlements])
    # And the profile's rule on which agents exist on it, applied to every definition,
    # subagents included, so the log says why a subagent the bundle has was never here.
    |> put_present("agent_rule", bundle && bundle[:agent_rule])
    |> put_present("origin", Keyword.get(session_opts, :origin))
    # How long it lasts, where whoever started it said; absent is normal, as every log
    # from before lifespans is.
    |> put_present("lifespan", lasting(Keyword.get(session_opts, :lifespan)))
    # Who it belongs to. A worker is told; a daemon works it out from the link, and a
    # daemon nobody has linked leaves the field out rather than writing a username that
    # means nothing anywhere else.
    |> put_owner(Keyword.get(session_opts, :owner))
    # The session this is a branch of. A client that groups a workspace's sessions into
    # one view reads it back from the listing; the log is where it survives dormancy.
    |> put_present("parent", Keyword.get(session_opts, :parent))
  end

  defp lasting(lifespan), do: if(Troupe.Protocol.Lifespan.word?(lifespan), do: lifespan)

  # The owner a worker is told, or the linked person, with their name where the link
  # carries one that is more than the subject again, so a client shows a person by name.
  defp put_owner(data, owner) when is_binary(owner), do: Map.put(data, "owner", owner)

  defp put_owner(data, nil) do
    case Troupe.Identity.get() do
      nil ->
        data

      identity ->
        data
        |> Map.put("owner", identity.subject)
        |> put_present("owner_name", named(identity.display_name, identity.subject))
    end
  end

  defp named(name, subject) when is_binary(name) and name not in ["", subject], do: name
  defp named(_name, _subject), do: nil

  defp put_present(data, _key, nil), do: data
  defp put_present(data, key, value), do: Map.put(data, key, value)

  @doc """
  Send the root agent a message. Async: it is postponed if the agent is busy.

  `actor` records *who* asked, which is what lets several clients share one session
  and still see who did what. `:command_id` in `opts` is the caller's own identifier for
  the send, echoed in `input_queued` and `input_accepted`; one is generated when the
  caller has none.
  """
  @spec send_input(
          String.t(),
          String.t() | struct(),
          :user | :watch | :tui_todo_edit,
          Troupe.Protocol.Event.Actor.t() | nil,
          keyword()
        ) :: :ok | {:error, :no_session}
  def send_input(session_id, content, source \\ :user, actor \\ nil, opts \\ []) do
    with_root(session_id, &Agent.input(&1, source, content, actor, opts))
  end

  @doc """
  Run a command the person typed (`!cmd`) in the session's workspace, through the runner
  the agent's `shell` uses (Decision 813). Answers the run's id at once; it streams as
  `shell_output` and ends as `user_shell`. `opts`: `:actor`, `:agent` (`false` keeps it
  from the agent), `:timeout_ms`, `:command_id`.
  """
  @spec shell_run(String.t(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, :no_session | {:forbidden, String.t(), String.t()}}
  defdelegate shell_run(session_id, command, opts \\ []), to: Troupe.Session.Shell, as: :run

  @doc "Kill a running `shell_run/3` command and everything it started."
  @spec shell_cancel(String.t(), String.t()) :: :ok | {:error, :not_running}
  defdelegate shell_cancel(session_id, run_id), to: Troupe.Session.Shell, as: :cancel

  @doc """
  Call a tool of the session's MCP server for a view (#1350), the person having approved it
  where the view is shown: `call` is `%{view, server, tool, arguments, command_id}`. The
  root agent's gate decides it (`Troupe.Agent.Server.view_call/3`).
  """
  @spec view_call(String.t(), map(), Troupe.Protocol.Event.Actor.t() | nil) ::
          {:ok, Troupe.Tool.Result.t()}
          | {:error, :no_session | {:refused, String.t()}}
  def view_call(session_id, call, actor \\ nil),
    do: with_root(session_id, &Agent.view_call(&1, call, actor))

  @doc """
  Cancel whatever the root agent is doing. Valid from any state. `actor`, who asked, is
  written on the `cancelled` event; none is the system.
  """
  @spec cancel(String.t(), Troupe.Protocol.Event.Actor.t() | nil) :: :ok | {:error, :no_session}
  def cancel(session_id, actor \\ nil), do: with_root(session_id, &Agent.cancel(&1, actor))

  @doc """
  Switch the root agent, a session's or a branch's (a branch is a session, Decision 646),
  to another primary agent, read from its file now and applied at the next turn boundary
  (Decision 841): `{:ok, definition}` once it is on its way, or why not. `opts`: `:actor`
  and `:command_id`, written on `profile_switched`.
  """
  @spec switch_profile(String.t(), String.t(), keyword()) ::
          {:ok, Troupe.Agent.Definition.t()}
          | {:error,
             :no_session
             | {:unknown_agent, String.t()}
             | {:not_primary, String.t()}
             | {:function_agent, String.t()}}
  def switch_profile(session_id, name, opts \\ []),
    do: with_root(session_id, &Agent.switch_profile(&1, name, opts))

  @doc """
  Set the session's goal: what every later turn of the root agent works towards, until it
  is cleared or replaced. The root agent writes `goal_set` under `actor`; `:command_id` in
  `opts` rides along in the event.
  """
  @spec set_goal(String.t(), String.t(), Troupe.Protocol.Event.Actor.t() | nil, keyword()) ::
          :ok | {:error, :no_session}
  def set_goal(session_id, text, actor \\ nil, opts \\ []) when is_binary(text) and text != "" do
    with_root(session_id, &Agent.set_goal(&1, text, actor, opts))
  end

  @doc """
  Compact the session's conversation now, between turns (`/compact`): the root agent asks
  its summariser and writes `compacted` with `reason: "manual"` under `actor`, carrying
  `:command_id` from `opts`. Refused while a turn runs (`:busy`), and while there is
  nothing old enough to summarise (`:too_little`).
  """
  @spec compact(String.t(), Troupe.Protocol.Event.Actor.t() | nil, keyword()) ::
          :ok | {:error, :no_session | :busy | :too_little}
  def compact(session_id, actor \\ nil, opts \\ []) do
    with_root(
      session_id,
      &Agent.compact(&1, actor: actor, command_id: Keyword.get(opts, :command_id))
    )
  end

  @doc """
  Say that the GitHub repositories a pod session holds moved: the root agent writes
  `session_repository_changed` with `change` under `actor`, and its next call is told.
  """
  @spec set_repositories(String.t(), map(), Troupe.Protocol.Event.Actor.t() | nil) ::
          :ok | {:error, :no_session}
  def set_repositories(session_id, change, actor \\ nil) when is_map(change) do
    with_root(session_id, &Agent.set_repositories(&1, change, actor))
  end

  @doc """
  The GitHub repositories the session last said it holds, each `{repository, path, ref}`,
  or `nil` where it never said: asked of its root agent, which folded them from the log,
  or read from the events where the tree is not up, as `goal/1` is, and where the root
  does not answer in time: one preparing a turn answers no call until it is done.
  """
  @spec repositories(String.t()) :: [map()] | nil
  def repositories(session_id) do
    case with_root(session_id, &asked_repositories/1) do
      {:error, reason} when reason in [:no_session, :no_answer] -> repositories_in_log(session_id)
      said -> said
    end
  end

  # The call's exit stays here: a session's manager asks as it activates, and a root slower
  # than the call's limit, or gone between the lookup and the call, must not take the
  # manager down with it.
  defp asked_repositories(pid) do
    Agent.repositories(pid)
  catch
    :exit, _no_answer -> {:error, :no_answer}
  end

  defp repositories_in_log(session_id) do
    root = Session.root_path()

    session_id
    |> events()
    |> Enum.reduce(nil, fn
      %{type: "session_repository_changed", agent: ^root, data: data}, _held ->
        data["repositories"] || []

      _event, held ->
        held
    end)
  end

  @doc """
  The session's reasoning effort and temperature as `session.effort.get` answers them: asked
  of the root agent, or, where the tree is not up or the root does not answer in time, the
  choice as the log has it, with nothing known of the model. Wakes nothing.
  """
  @spec effort(String.t()) :: map()
  def effort(session_id) do
    case with_root(session_id, &asked_effort/1) do
      {:error, reason} when reason in [:no_session, :no_answer] ->
        Troupe.Agent.Effort.dormant(effort_in_log(session_id))

      view ->
        view
    end
  end

  defp asked_effort(pid) do
    Agent.effort(pid)
  catch
    :exit, _no_answer -> {:error, :no_answer}
  end

  defp effort_in_log(session_id) do
    root = Session.root_path()

    session_id
    |> events()
    |> Enum.reduce(%{effort: nil, temperature: nil}, fn
      %{type: "session_effort_changed", agent: ^root, data: data}, _held ->
        %{effort: data["effort"], temperature: data["temperature"]}

      _event, held ->
        held
    end)
  end

  @doc """
  Set the session's reasoning effort or temperature: `change` holds `:effort`,
  `:temperature` or both, `nil` to drop one. The root agent writes `session_effort_changed`
  under `actor` from its next turn. `{:error, {:refused, sentence}}` where the model or the
  ceiling does not allow it.
  """
  @spec set_effort(String.t(), map(), Troupe.Protocol.Event.Actor.t() | nil, keyword()) ::
          :ok | {:error, :no_session | :busy | {:refused, String.t()}}
  def set_effort(session_id, change, actor \\ nil, opts \\ []) when is_map(change) and map_size(change) > 0 do
    with :ok <- check_words(change) do
      with_root(session_id, &put_effort(&1, change, actor, opts))
    end
  end

  defp put_effort(pid, change, actor, opts) do
    with :ok <- Agent.check_effort(pid, change) do
      Agent.set_effort(pid, change, actor, opts)
    end
  catch
    :exit, _no_answer -> {:error, :busy}
  end

  defp check_words(change) do
    effort = Map.get(change, :effort)
    temperature = Map.get(change, :temperature)

    cond do
      effort != nil and effort not in Troupe.Protocol.Effort.words() ->
        {:error,
         {:refused, "The reasoning effort is one of #{Enum.join(Troupe.Protocol.Effort.words(), ", ")}."}}

      temperature != nil and not (is_number(temperature) and temperature >= 0 and temperature <= 1) ->
        {:error, {:refused, "The temperature is a number from 0 to 1."}}

      true ->
        :ok
    end
  end

  @doc "Clear the session's goal; the root agent writes `goal_cleared` if it had one."
  @spec clear_goal(String.t(), Troupe.Protocol.Event.Actor.t() | nil, keyword()) ::
          :ok | {:error, :no_session}
  def clear_goal(session_id, actor \\ nil, opts \\ []) do
    with_root(session_id, &Agent.set_goal(&1, nil, actor, opts))
  end

  @doc """
  The session's goal as its log has it — `%{text, set_by, set_at}` — or `nil`.

  Read from the events rather than asked of the agent, so a dormant session answers
  without its tree being brought back, as every read must.
  """
  @spec goal(String.t()) ::
          %{text: String.t(), set_by: String.t() | nil, set_at: String.t() | nil} | nil
  def goal(session_id) do
    root = Session.root_path()

    session_id
    |> events()
    |> Enum.reduce(nil, fn
      %{type: "goal_set", agent: ^root, data: %{"text" => text}} = event, _goal ->
        %{text: text, set_by: event.actor && event.actor.subject, set_at: event.ts}

      %{type: "goal_cleared", agent: ^root}, _goal ->
        nil

      _event, goal ->
        goal
    end)
  end

  @doc """
  Start a loop towards the session's goal (`/loop`, Decision 679): up to `:max_iterations`
  turns of the root agent (else the config's `loop_max_iterations`), each ending with the
  agent's own verdict, `goal_complete` or not. Written as `loop_started` under `actor`;
  `:command_id` rides along. A session with no goal has nothing to loop towards.
  """
  @spec start_loop(String.t(), Troupe.Protocol.Event.Actor.t() | nil, keyword()) ::
          {:ok, Troupe.Loop.t()}
          | {:error, :no_session | :no_goal | {:already_running, String.t()}}
  def start_loop(session_id, actor \\ nil, opts \\ []) do
    Troupe.Session.Loop.start(session_id, actor, opts)
  end

  @doc """
  Stop the session's loop, written as `loop_stopped` (`requested`) under `actor`, and
  cancel the root's turn if it is one of the loop's. Nothing is written when no loop runs.
  """
  @spec stop_loop(String.t(), Troupe.Protocol.Event.Actor.t() | nil, keyword()) :: :ok
  def stop_loop(session_id, actor \\ nil, opts \\ []) do
    Troupe.Session.Loop.stop(session_id, actor, opts)
  end

  @doc """
  The session's latest loop as its log has it, or `nil` if it never had one.

  Read from the events, so a dormant session answers without waking; a loop the log says
  is running in a session whose tree is not is reported as it will be recorded when the
  session is next activated, stopped and `interrupted`.
  """
  @spec loop(String.t()) :: map() | nil
  def loop(session_id) do
    case session_id |> events() |> Troupe.Loop.fold() do
      nil -> nil
      loop -> Troupe.Loop.to_json(loop, Registry.whereis({:session, session_id}) != nil)
    end
  end

  @doc """
  Answer a question an agent asked with `ask_user`. First complete answer wins.

  `answer` is one text, or `%{answers: %{id => text}}` for several questions asked at once.
  `{:error, sentence}` is an answer that does not fit, and the question waits on.
  """
  @spec answer(String.t(), String.t(), String.t() | %{answers: map()}, Troupe.Protocol.Event.Actor.t() | nil) ::
          :ok | {:error, String.t()}
  def answer(session_id, call_id, answer, actor \\ nil) do
    Questions.answer(session_id, call_id, answer, actor)
  end

  @doc """
  Answer an outstanding approval. First response wins.

  `answer` is what a delegation's answer carries besides its word (Decision 850):
  `agent`, the subagent it goes to instead; `brief`, the parts the person edited; `reason`,
  a word back with a denial. A wrong one is `{:error, sentence}`, and the request waits on.
  `:allow_always` is the answer of a person whose lasting rule the daemon has just written
  (`answer`'s `always` says which and where): this call runs, and so does every later call
  to the tool in this session.
  """
  @spec approve(
          String.t(),
          String.t(),
          :allow | :deny | :allow_session | :allow_always,
          Troupe.Protocol.Event.Actor.t() | nil,
          map()
        ) :: :ok | {:error, String.t()}
  def approve(session_id, call_id, decision, actor \\ nil, answer \\ %{}) do
    Approvals.decide(session_id, call_id, decision, actor, answer)
  end

  @doc """
  Whether the approval waiting under `call_id` may be answered with a lasting rule, and the
  request it is for: what `Approvals.lasting/2` answers.
  """
  @spec lasting_approval(String.t(), String.t()) ::
          {:ok, map()} | {:error, :none | {:managed, String.t()} | String.t()}
  def lasting_approval(session_id, call_id), do: Approvals.lasting(session_id, call_id)

  @doc "Receive `{:troupe_event, session_id, event}` for everything the session does."
  @spec subscribe(String.t()) :: :ok
  def subscribe(session_id), do: Events.subscribe(session_id)

  @spec unsubscribe(String.t()) :: :ok
  def unsubscribe(session_id), do: Events.unsubscribe(session_id)

  @doc """
  Receive `{:troupe_fleet_event, session_id, event}` for everything every session writes
  down, the sessions started or woken from now on among them.
  """
  @spec subscribe_fleet() :: :ok
  def subscribe_fleet, do: Events.subscribe_fleet()

  @spec unsubscribe_fleet() :: :ok
  def unsubscribe_fleet, do: Events.unsubscribe_fleet()

  @doc """
  The calling process is a client reading this session, from its head on: it is not put to
  sleep while they are there, and what they have read is not news (`Troupe.Sessions.Unseen`).
  The gateway says so for a subscription that names the session, and takes it back with
  `detach/1` when the last one goes.
  """
  @spec attach(String.t()) :: :ok
  def attach(session_id) do
    Events.attach(session_id)
    Unseen.seen(session_id, state_dirs())
  end

  @spec detach(String.t()) :: :ok
  def detach(session_id) do
    Unseen.seen(session_id, state_dirs())
    Events.detach(session_id)
  end

  @doc """
  A read-only snapshot of one agent. Never used inside the loop.

  An agent that stops between the lookup and the call, as one does when its session goes
  to sleep, is `{:error, :no_agent}` like one that was never there, so the sweeper and
  the worker that ask can't be taken down by the timing. One that is alive but does not
  answer within the call's limit is `{:error, :busy}`, for the same reason.
  """
  @spec snapshot(String.t(), [String.t()]) :: map() | {:error, :no_agent | :busy}
  def snapshot(session_id, agent_path \\ ["root"]) do
    case Registry.agent_pid(session_id, agent_path) do
      nil -> {:error, :no_agent}
      pid -> snapshot_of(pid)
    end
  end

  # An agent that is alive but does not answer within the call's limit is busy, not gone:
  # its first turn may hold its process for longer than that (a workspace scan, the
  # plane asked whether the memory is current). A caller that read the exit as a crash
  # took its own process down with it, and a pod's session manager seeding the lifecycle
  # right after activation did exactly that, so the whole activation failed over a
  # snapshot it could do without.
  defp snapshot_of(pid) do
    Agent.snapshot(pid)
  catch
    :exit, {reason, _call} when reason in [:noproc, :normal, :shutdown] -> {:error, :no_agent}
    :exit, {{:shutdown, _}, _call} -> {:error, :no_agent}
    :exit, {:timeout, _call} -> {:error, :busy}
  end

  @doc """
  The agent definitions a running session was started with, asked of its root agent: on
  a pod its bundle's, narrowed by the team's grant, where loading them again from the
  workspace would give this build's own. A session that is not running is
  `{:error, :no_agent}`, and asking wakes nothing.
  """
  @spec definitions(String.t()) :: {:ok, Troupe.Agent.Definitions.t()} | {:error, :no_agent}
  def definitions(session_id), do: ask_root(session_id, &Agent.definitions/1)

  @doc "Which layer each skill of a running session came from, as `definitions/1` asks."
  @spec skill_sources(String.t()) :: {:ok, [%{String.t() => String.t()}]} | {:error, :no_agent}
  def skill_sources(session_id), do: ask_root(session_id, &Agent.skill_sources/1)

  defp ask_root(session_id, ask) do
    case Registry.agent_pid(session_id, Session.root_path()) do
      nil -> {:error, :no_agent}
      pid -> {:ok, ask.(pid)}
    end
  catch
    :exit, {reason, _call} when reason in [:noproc, :normal, :shutdown] -> {:error, :no_agent}
    :exit, {{:shutdown, _}, _call} -> {:error, :no_agent}
  end

  @doc "Every live agent path in a session, root first."
  @spec agent_tree(String.t()) :: [[String.t()]]
  def agent_tree(session_id) do
    session_id
    |> Registry.agent_paths_under(["root"])
    |> Enum.sort_by(&{length(&1), &1})
  end

  @doc """
  The session's persisted events, oldest first.

  Works whether or not the session is running: a dormant session is only its log, and
  reading one must never bring an actor tree back.
  """
  @spec events(String.t()) :: [Troupe.Protocol.Event.t()]
  def events(session_id) do
    Log.replay(session_id)
  catch
    :exit, _ -> off_disk(session_id)
  end

  # A session that is not running, read from its log wherever its config put it: under
  # any state directory this daemon keeps sessions in (Decision 855).
  defp off_disk(session_id), do: Log.read_session(session_id, state_dirs())

  # Those state directories, or the platform's alone while the index is not there to say.
  defp state_dirs do
    Index.roots()
  catch
    :exit, _ -> [nil]
  end

  @doc "Turn watch mode on or off, reporting which backend took over; a pod's session refuses."
  @spec watch(String.t(), boolean()) :: {:ok, :native | :poll | :off} | {:error, :not_local}
  def watch(session_id, enabled?), do: Watcher.set_enabled(session_id, enabled?)

  @doc """
  Stop a session's actor tree. Its agents, tasks and OS process trees go with it.

  The session itself is not gone: it becomes dormant, which is a state its log
  records, so a client that reconnects can tell "stopped on purpose" from "the daemon
  died".

  In the calling process, and answered once the tree is gone (Decision 855): the stop is
  claimed first (`Troupe.Sessions.stopping?/1`), so `activate/2` does not hand a command
  to a tree on its way down; then `session_dormant` is written; then the tree is shut
  down, and killed after thirty seconds, without holding up any other session's start or
  stop. A second stop of a session already being stopped waits for that one and writes
  nothing.

  `dormant: false` stops the tree without the marker, for a tree its host starts again
  at once over the same log (a pod raising a session's configuration in place): the
  session never slept, and a client reading the log should not be told it did.
  """
  @spec stop_session(String.t(), keyword()) :: :ok | {:error, :not_found}
  def stop_session(session_id, opts \\ []) do
    case Registry.whereis({:session, session_id}) do
      nil -> {:error, :not_found}
      pid -> stop_tree(session_id, pid, Keyword.get(opts, :dormant, true))
    end
  end

  defp stop_tree(session_id, pid, mark?) do
    if Registry.first?({:stopping, session_id}) do
      try do
        if mark?, do: dormant(session_id)
        Sessions.stop_session(session_id)
      after
        Registry.release({:stopping, session_id})
      end
    else
      Sessions.await_down(pid)
    end
  end

  # The last word before the tree comes down, and only where there is still somewhere to
  # write it. A live session does not imply a live log: the tree is `rest_for_one` with
  # `Log` first, so a session already on its way down has lost its log while its
  # supervisor is still terminating. Asking the registry for the log rather than for the
  # session is the difference between a quiet no-op and an exit in whoever called this.
  defp dormant(session_id) do
    if Registry.whereis({:log, session_id}) do
      Log.append(session_id, Session.root_path(), :session_dormant, %{
        "last_seq" => head_seq(session_id)
      })
    end
  catch
    # The log went between the lookup and the call. Nothing is lost that was not already
    # lost: the events are on disk and `session_dormant` is a marker, not a fact anything
    # is rebuilt from.
    :exit, {:noproc, _} -> :ok
    :exit, {:normal, _} -> :ok
  end

  @doc "Sessions recorded on disk for a workspace, newest first."
  @spec list_sessions(Path.t(), Path.t() | nil) :: [map()]
  def list_sessions(workspace_root, state_dir \\ nil) do
    Log.list_sessions(workspace_root, state_dir)
  end

  @doc """
  Resume a session from its log.

  Starting a session with an existing id is all it takes: every agent rebuilds its
  own state by replaying its own events. A `:task` may ride along — a worker passes
  the prompt a session was created with — and it is safe to, because the root agent
  seeds a task only when it has never started (no `agent_started` of its own), so a
  session activated a second time replays its first input rather than repeating it.
  """
  @spec resume(String.t(), keyword()) :: {:ok, session()} | {:error, term()}
  def resume(session_id, opts \\ []) do
    start_session(Keyword.put(opts, :session_id, session_id))
  end

  @doc """
  Fork a session on this machine (root Decision 812): a new session in the parent's
  workspace, under its profile, whose log opens with `session_forked` and goes on with the
  parent's events resealed under its own numbering — `Troupe.Sessions.Fork.chain/3`, the
  rule a pod forks a team session by — so its agent starts from the parent's conversation
  as it stands, and goes somewhere else from there.

  The parent is read off disk, running or not, and is neither changed nor woken. The child
  is a session of its own, opened as a resume of that log is, and not a branch: it has no
  `parent` in the listing, which is what puts a branch in its parent's window.

  Options: `:config_overrides`, as `start_session/1` takes them; `:seq`, `:reason` and
  `:actor`, as the chain takes them, the reason `branch` unless one is given.
  """
  @spec fork_session(String.t(), keyword()) :: {:ok, session()} | {:error, term()}
  def fork_session(parent_id, opts \\ []) do
    overrides = Keyword.get(opts, :config_overrides, [])
    chain_opts = Keyword.merge([reason: "branch"], Keyword.take(opts, [:seq, :reason, :actor]))

    with %{} = parent <- get_session(parent_id) || {:error, :not_found},
         start = [workspace: parent.workspace, agent: parent.profile, config_overrides: overrides],
         {:ok, session_opts} <- Session.build_opts(start),
         state_dir = Keyword.fetch!(session_opts, :config).state_dir,
         history = Log.read_session(parent_id, state_dir),
         {:ok, %{events: events}} <- Fork.chain(parent_id, history, chain_opts),
         child_id = Keyword.fetch!(session_opts, :session_id),
         root = Keyword.fetch!(session_opts, :workspace).root_real,
         child_dir = Troupe.Paths.session_dir(root, child_id, state_dir),
         :ok <- Log.write_new(child_dir, events),
         # The scratchpad documents the history it carries shows (Decision 870).
         :ok <- Troupe.Scratch.carry(parent_id, events, child_dir) do
      resume(child_id, start)
    end
  end

  @doc """
  Bring a dormant session's actor tree back, or confirm it is already up.

  This is what an *activating* command does before it takes effect. Reading a session —
  listing it, replaying it, subscribing to it — deliberately does not come through
  here: a dormant session that woke up because someone looked at it would never stay
  dormant.

  `:client` is the client that woke it, which its model calls name (Decision 787).

  A session being stopped is not handed out (Decision 855): the command waits for its
  tree to be gone, up to five seconds, and wakes it afresh, which is what it would have
  done a moment later; a stop that takes longer than that is `{:error, :stopping}`, for
  the client to say the session is stopping and to try again.

  A session whose root cannot start from its log is `{:error, {:agent_failed, detail}}`,
  `detail` being what the root's `turn_ended` says it raised.
  """
  @spec activate(String.t(), keyword()) ::
          {:ok, pid()}
          | {:error, :not_found | :stopping | {:agent_failed, String.t()} | term()}
  def activate(session_id, opts \\ []) do
    case Registry.whereis({:session, session_id}) do
      nil ->
        wake(session_id, opts)

      pid ->
        cond do
          Sessions.stopping?(session_id) -> after_stop(session_id, pid, opts)
          Process.alive?(pid) -> {:ok, pid}
          # Gone, and its name not yet given back: a lookup does not ask whether the
          # process it names is alive.
          true -> wake(session_id, opts)
        end
    end
  end

  # Long enough for a stop with nothing slow in it, and well inside a client's own timeout
  # for the call that is waiting.
  @stop_wait_ms 5_000

  defp after_stop(session_id, pid, opts) do
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, _pid, _reason} -> wake(session_id, opts)
    after
      @stop_wait_ms ->
        Process.demonitor(ref, [:flush])
        {:error, :stopping}
    end
  end

  @doc """
  Wake a dormant session past the events its root cannot read: `activate/2` for a session
  whose root's replay raises on something in its log. Each event the replay raises on, up
  to the log's head now, is skipped, and a `log_repaired` (`event`, its `seq`; `at`, when
  it was written; `by`) appended under the root for it, so the log is never rewritten and
  its chain stays whole. `:actor` is who asked, `:client` as `activate/2` takes it.

  `{:ok, skipped}` lists the `seq` of each event skipped, none for a session already
  running or one whose root read everything; the errors are `activate/2`'s.
  """
  @spec repair(String.t(), keyword()) ::
          {:ok, [pos_integer()]}
          | {:error, :not_found | :stopping | {:agent_failed, String.t()} | term()}
  def repair(session_id, opts \\ []) do
    through = head_seq(session_id)
    repair = %{by: Keyword.get(opts, :actor) || Event.Actor.system(), through: through}

    with {:ok, _pid} <- activate(session_id, Keyword.put(opts, :repair, repair)) do
      skipped =
        for %Event{type: "log_repaired", seq: seq, data: %{"event" => event}} <-
              replay_from(session_id, through),
            seq > through,
            do: event

      {:ok, skipped}
    end
  end

  defp wake(session_id, opts) do
    case Index.get(session_id) do
      nil -> {:error, :not_found}
      meta -> restore(session_id, meta, Keyword.take(opts, [:client]), Keyword.get(opts, :repair))
    end
  end

  defp restore(session_id, meta, overrides, repair) do
    case resume(session_id,
           workspace: meta.workspace,
           agent: meta.profile,
           config_overrides: overrides,
           repair: repair
         ) do
      {:ok, session} ->
        Log.append(session_id, Session.root_path(), :session_activated, %{
          "epoch" => DateTime.utc_now() |> DateTime.to_iso8601(),
          "pod" => nil
        })

        {:ok, session.pid}

      # Another command woke it first, as two do that waited on the same stop.
      {:error, {:already_started, pid}} ->
        {:ok, pid}

      # Its root could not start from the log, and wrote why before the start failed: that
      # sentence is the answer, not the supervisor's term around it.
      {:error, {:shutdown, {:failed_to_start_child, {Troupe.Agent.Node, _root}, _reason}}} = error ->
        case root_failed(session_id) do
          nil -> error
          detail -> {:error, {:agent_failed, detail}}
        end

      error ->
        error
    end
  end

  defp root_failed(session_id) do
    ended =
      session_id
      |> off_disk()
      |> Enum.reverse()
      |> Enum.find(&(&1.type == "turn_ended" and &1.agent == ["root"]))

    case ended do
      %{
        type: "turn_ended",
        agent: ["root"],
        data: %{"reason" => "agent_failed", "detail" => detail}
      }
      when is_binary(detail) ->
        detail

      _other ->
        nil
    end
  end

  @doc "Every session this daemon knows about, running or not."
  @spec list_live_sessions(map()) :: [map()]
  def list_live_sessions(filter \\ %{}), do: Index.list(filter)

  @doc "One session's metadata, or `nil`."
  @spec get_session(String.t()) :: map() | nil
  def get_session(session_id), do: Index.get(session_id)

  @doc "Whether a session is here, running or with a log on disk, its row unread."
  @spec session_known?(String.t()) :: boolean()
  def session_known?(session_id), do: Index.known?(session_id)

  @doc "Session ids with a running actor tree."
  @spec session_ids() :: [String.t()]
  def session_ids, do: Index.live_ids()

  @doc "Whether anything is running. The daemon's idle watch asks this."
  @spec any_active_sessions?() :: boolean()
  def any_active_sessions?, do: session_ids() != []

  @doc "The highest sequence number in a session's log."
  @spec head_seq(String.t()) :: non_neg_integer()
  def head_seq(session_id) do
    Log.head_seq(session_id)
  catch
    :exit, _ ->
      case Log.last_on_disk(session_id, state_dirs()) do
        nil -> 0
        event -> event.seq || 0
      end
  end

  @doc """
  Durable events after a cursor. `0` replays everything.

  Off disk, a log that begins after the cursor is extended back to it first
  (`Troupe.Session.Log.Source`), so a fold of the answer is a fold of everything after it;
  raises `Troupe.Session.Log.Source.Unreachable` where that could not be fetched.
  """
  @spec replay_from(String.t(), non_neg_integer()) :: [Troupe.Protocol.Event.t()]
  def replay_from(session_id, from_seq) do
    Log.replay_from(session_id, from_seq)
  catch
    :exit, _ ->
      Source.reach!(session_id, from_seq + 1)
      Log.read_session_after(session_id, state_dirs(), from_seq)
  end

  @doc """
  The first seq a session's log holds: 1 for a running session and for any log on disk but
  one a pod's reader restored from a checkpoint's segment on (`Troupe.Session.Log.Source`).
  """
  @spec first_held(String.t()) :: pos_integer()
  def first_held(session_id) do
    _ = Log.head_seq(session_id)
    1
  catch
    :exit, _ -> Source.held_from(session_id)
  end

  @doc """
  The session's latest `checkpoint` in a shape this build reads (`Troupe.Session.Checkpoint`),
  or `nil`: a session that never compacted, or one whose checkpoints are all of a shape a
  reader replays from seq 1 for.

  Looked for back from the head a window at a time, each twice the last, so what is decoded
  is about what lies between the head and the checkpoint; a session with none is read once
  through. A log held from a later seq is looked through to its first before any window
  reaches below it (`last_of/2`).
  """
  @spec latest_checkpoint(String.t()) :: Event.t() | nil
  def latest_checkpoint(session_id),
    do: last_of(session_id, &(&1.type == "checkpoint" and match?({:ok, _}, Checkpoint.from_checkpoint(&1))))

  @back_window 64

  @doc """
  The latest durable event `match?` holds for, or `nil`: looked for back from the head a
  window at a time, each twice the last. Where the log on disk is held from a later seq
  (`first_held/1`), the windows stop at its first until it has been looked through, so a
  match there fetches nothing before it, and only then reach below, as far as the match.
  """
  @spec last_of(String.t(), (Event.t() -> boolean())) :: Event.t() | nil
  def last_of(session_id, match?),
    do: find_back(session_id, head_seq(session_id) + 1, @back_window, first_held(session_id), match?)

  defp find_back(_session_id, before, _window, _floor, _match?) when before <= 1, do: nil

  defp find_back(session_id, before, window, floor, match?) do
    from = max(before - 1 - window, 0)
    from = if before > floor, do: max(from, floor - 1), else: from

    found =
      session_id
      |> events_between(from, before)
      |> Enum.reverse()
      |> Enum.find(match?)

    found || find_back(session_id, from + 1, window * 2, floor, match?)
  end

  @doc """
  A page of history for a reader that started from a checkpoint: about `limit` durable
  events before `before`, oldest first, and whether there are more before those. The page
  begins where a turn begins and reaches back over a turn longer than it, as
  `Troupe.Session.History.page/3` cuts it, reading the session's log only from the event
  before the page's first to `before`.
  """
  @spec events_before(String.t(), pos_integer(), pos_integer()) :: {[Event.t()], boolean()}
  def events_before(session_id, before, limit),
    do: History.page(&events_between(session_id, &1, &2), before, limit)

  @doc """
  Durable events after `from_seq` and before `before`, read no further than `before`. Off
  disk, a log that begins after `from_seq` is extended back to it first, as `replay_from/2`
  does.
  """
  @spec events_between(String.t(), non_neg_integer(), pos_integer()) :: [Event.t()]
  def events_between(session_id, from_seq, before) do
    Log.replay_between(session_id, from_seq, before)
  catch
    :exit, _ ->
      if from_seq + 1 < before, do: Source.reach!(session_id, from_seq + 1)
      Log.read_session_between(session_id, state_dirs(), from_seq, before)
  end

  @doc "Read a stored blob, optionally a byte range."
  @spec read_blob(String.t(), String.t(), [integer()] | nil) ::
          {:ok, binary(), non_neg_integer()} | {:error, :not_found}
  def read_blob(session_id, digest, range \\ nil) do
    case get_session(session_id) do
      nil ->
        {:error, :not_found}

      session ->
        Blobs.read(session_id, session.workspace, Map.get(session, :state_dir), digest, range)
    end
  end

  @doc "Workspaces this daemon has seen, most recently used first."
  @spec recent_workspaces(pos_integer()) :: [map()]
  def recent_workspaces(limit \\ 20), do: Index.recent_workspaces(limit)

  @doc """
  Directories matching a query, for a launcher.

  Ranks recent workspaces above the filesystem, because the thing you want is nearly
  always somewhere you have already been.
  """
  @spec search_workspaces(String.t(), pos_integer()) :: [map()]
  def search_workspaces(query, limit \\ 20) do
    recent =
      recent_workspaces(200)
      |> Enum.filter(&String.contains?(String.downcase(&1["path"]), String.downcase(query)))
      |> Enum.map(&%{"path" => &1["path"], "score" => 1.0})

    Enum.take(recent, limit)
  end

  @doc """
  Mark a session pinned, or not, running or dormant (`Troupe.Sessions.Pin`): a daemon has
  no retention, so the mark is the listing's, and it is kept beside the session's log.
  """
  @spec pin_session(String.t(), boolean()) :: :ok | {:error, :not_found | String.t()}
  def pin_session(session_id, pinned?) do
    with :ok <- Pin.put(session_id, pinned?, state_dirs()) do
      Index.update(session_id, %{pinned: pinned?})
    end
  end

  @doc """
  Say how long a session lasts, running or dormant (`Troupe.Sessions.Lifespan`): the mark
  beside its log, which the daemon's sweep and every listing read, and for a running one a
  `session_lifespan_changed` line by `actor`, so whoever reads it hears. A dormant session's
  log is not opened for it. Asked for what it already is, it writes nothing.
  """
  @spec lifespan_session(String.t(), String.t(), String.t() | nil) ::
          :ok | {:error, :not_found | :invalid | String.t()}
  def lifespan_session(session_id, lifespan, actor) do
    from = Lifespan.of(session_id, state_dirs())

    with :ok <- Lifespan.put(session_id, lifespan, state_dirs()) do
      if from != lifespan do
        Index.update(session_id, %{lifespan: lifespan})
        said_lifespan(session_id, from, lifespan, actor)
      end

      :ok
    end
  end

  defp said_lifespan(session_id, from, to, actor) do
    data = %{"from" => from, "to" => to, "actor" => actor || linked_owner() || "local"}
    Log.append(session_id, Session.root_path(), :session_lifespan_changed, data)
  catch
    # Not running: the mark is the record, as a dormant pod session's row is.
    :exit, _ -> :ok
  end

  @doc """
  Archive a session, or bring it back, running or dormant (`Troupe.Sessions.Archive`): out
  of the session list unless the list asks for the archived ones, and kept whole.
  """
  @spec archive_session(String.t(), boolean()) :: :ok | {:error, :not_found | String.t()}
  def archive_session(session_id, archived?) do
    with :ok <- Archive.put(session_id, archived?, state_dirs()) do
      Index.update(session_id, %{archived: archived?})
    end
  end

  @doc """
  Name a session, or take its name off with `nil`, running or dormant: kept beside its log
  (`Troupe.Sessions.Title`) and answered as `title` in every listing. The title is trimmed
  first; one past `Troupe.Sessions.Title.max_bytes/0` is `{:error, {:title, sentence}}`.
  """
  @spec title_session(String.t(), String.t() | nil) ::
          {:ok, String.t() | nil} | {:error, :not_found | {:title, String.t()} | String.t()}
  def title_session(session_id, title) do
    with {:ok, title} <- titled(title),
         :ok <- Title.put(session_id, title, state_dirs()),
         :ok <- Index.update(session_id, %{title: title}) do
      {:ok, title}
    end
  end

  defp titled(title) do
    case Title.normalise(title) do
      {:ok, title} -> {:ok, title}
      {:error, sentence} -> {:error, {:title, sentence}}
    end
  end

  @doc """
  Erase a session: stop it, delete its stored events and blobs, forget it.

  Local sessions have no key to destroy — the user's disk encryption is the boundary —
  so erasure here is deletion. The remote tier destroys the session key instead, which
  is what makes erasure survive a backup.

  What is deleted is the session's directory under its own state directory, the one its
  config named, log and blobs and all, and every other directory named for it under any
  state directory this daemon keeps sessions in (Decision 855).

  `{:error, :not_found}` when there was nothing of it to delete anywhere: an erasure is
  said done only when something was.
  """
  @spec erase_session(String.t()) :: :ok | {:error, :not_found}
  def erase_session(session_id) do
    session = get_session(session_id)
    stop_session(session_id)
    Index.forget(session_id)

    state_dirs = [session && Map.get(session, :state_dir) | state_dirs()]

    deleted =
      session
      |> own_dir(session_id)
      |> Kernel.++(named_dirs(session_id, state_dirs))
      |> Enum.uniq()
      |> Enum.filter(&File.exists?/1)
      |> Enum.map(&File.rm_rf/1)

    if deleted == [], do: {:error, :not_found}, else: :ok
  end

  defp own_dir(nil, _session_id), do: []

  defp own_dir(session, session_id),
    do: [Troupe.Paths.session_dir(session.workspace, session_id, Map.get(session, :state_dir))]

  # Found by its name, which is a glob here: only a name of the shape the harness gives,
  # so that `..` or `*` names nothing.
  defp named_dirs(session_id, state_dirs) do
    if Session.valid_id?(session_id) do
      state_dirs
      |> Enum.map(&Troupe.Paths.state_dir/1)
      |> Enum.uniq()
      |> Enum.flat_map(fn state_dir ->
        [Troupe.Paths.glob_escape(state_dir), "sessions", "*", session_id]
        |> Path.join()
        |> Path.wildcard()
      end)
    else
      []
    end
  end

  @doc """
  Turn watch mode on or off for a workspace.

  Watch is exclusive per workspace: two sessions watching the same files would both
  act on the same marker. `session_id` names the session that watches; without one it
  is the workspace's session that is no branch, since a branch a trigger started works
  in the same checkout (Decision 844). Off turns off whichever session watches there.
  """
  @spec set_watch(Path.t(), boolean(), String.t() | nil) ::
          {:ok, :native | :poll | :off}
          | {:error, :already_watching | :no_session | :not_local}
  def set_watch(workspace, enabled?, session_id \\ nil) do
    sessions = active_in(workspace)
    watching = Enum.filter(sessions, &watching?(&1.id))

    cond do
      sessions == [] ->
        {:error, :no_session}

      not enabled? ->
        Enum.each(watching, &watch(&1.id, false))
        {:ok, :off}

      session_id != nil and Enum.any?(watching, &(&1.id != session_id)) ->
        {:error, :already_watching}

      true ->
        case watcher_for(sessions, watching, session_id) do
          nil -> {:error, :no_session}
          session -> watch(session.id, true)
        end
    end
  end

  @doc """
  Whether a workspace is watched, how, and by which session (Decision 844): `enabled`,
  `backend` (`:native`, `:poll` or `:off`) and `session_id`, `nil` when none watches.
  """
  @spec watch_state(Path.t()) :: %{
          enabled: boolean(),
          backend: :native | :poll | :off,
          session_id: String.t() | nil
        }
  def watch_state(workspace) do
    case workspace |> active_in() |> Enum.find(&watching?(&1.id)) do
      nil -> %{enabled: false, backend: :off, session_id: nil}
      session -> %{enabled: true, backend: backend_of(session.id), session_id: session.id}
    end
  end

  # A session records its workspace's real path; a client names it as it has it, which on
  # Windows may be another spelling of the same directory.
  defp active_in(workspace) do
    names =
      case Troupe.Workspace.new(workspace) do
        {:ok, resolved} -> [workspace, resolved.root_real]
        {:error, _} -> [workspace]
      end

    %{}
    |> list_live_sessions()
    |> Enum.filter(&(&1.workspace in names and &1.state == :active))
  end

  # The session already watching, the one named, or the workspace's that is no branch.
  defp watcher_for(_sessions, [session | _], _session_id), do: session
  defp watcher_for(sessions, [], nil), do: Enum.find(sessions, &is_nil(&1.parent)) || hd(sessions)
  defp watcher_for(sessions, [], session_id), do: Enum.find(sessions, &(&1.id == session_id))

  defp watching?(session_id) do
    Watcher.enabled?(session_id)
  catch
    :exit, _ -> false
  end

  defp backend_of(session_id) do
    Watcher.backend(session_id)
  catch
    :exit, _ -> :off
  end

  defp with_root(session_id, fun) do
    case Registry.agent_pid(session_id, Session.root_path()) do
      nil -> {:error, :no_session}
      pid -> fun.(pid)
    end
  end
end
