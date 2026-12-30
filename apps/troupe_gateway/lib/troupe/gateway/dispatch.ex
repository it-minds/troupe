defmodule Troupe.Gateway.Dispatch do
  @moduledoc """
  The command table: every protocol method, its required scope, and what it does.

  Two rules run through all of it.

  **The response is an acknowledgement, never the effect.** `input.send` answers
  "accepted"; the model's reply arrives later as events carrying the originating
  `command_id`. That is what lets a client render optimistically and reconcile, and
  what keeps a command from holding a connection open for the length of a turn.

  **Replaying a `command_id` is a no-op** that returns the original acknowledgement,
  so every command is safe to retry after a disconnect without risking a second
  effect.
  """

  alias Troupe.Agent.{Definition, Definitions, Local}
  alias Troupe.Config.{Explain, ModelSettings, Org, Settings}

  alias Troupe.Gateway.{
    Agents,
    Artifacts,
    ClientTool,
    Commands,
    Connections,
    Idle,
    Invites,
    Lifespan,
    LocalOnly,
    LocalSources,
    Memory,
    Plane,
    Policy,
    Presence,
    Private,
    Remote,
    Schedules,
    Sensitive,
    Session,
    Setup,
    Worktrees
  }

  alias Troupe.Gateway.Session.Subscription
  alias Troupe.Identity
  alias Troupe.LLM.Provider
  alias Troupe.Memory.Facts
  alias Troupe.Mounts
  alias Troupe.Onboard.Start, as: Onboarding
  alias Troupe.PlaneKeys
  alias Troupe.Protocol.Digest
  alias Troupe.Protocol.Error
  alias Troupe.Protocol.Event
  alias Troupe.Session.{ClientTools, Log, Proposals, Writers}
  alias Troupe.Session.Log.Source
  alias Troupe.Session.MCP, as: LocalMCP
  alias Troupe.Sessions.{Index, Title, Unseen}
  alias Troupe.Sessions.Lifespan, as: Lasting
  alias Troupe.Todo.Edit
  alias Troupe.Tool.Result
  alias Troupe.Workflow
  alias Troupe.Workspace

  require Logger

  defmodule Context do
    @moduledoc "Who is calling, and what they are allowed to do."

    @enforce_keys [:principal, :scopes, :connection]
    defstruct [
      :principal,
      :scopes,
      :connection,
      :next_subscription_id,
      :activate,
      :client,
      local_only: false
    ]

    # `client`: which client this connection is, a word from `Troupe.LLM.Identify.clients/0`;
    # a session it creates or wakes names it to the provider (Decision 787). `local_only`:
    # the client is in Local only, and nothing done for it reaches a plane.
    @type t :: %__MODULE__{
            principal: map(),
            scopes: [:observe | :control | :admin],
            connection: pid(),
            next_subscription_id: String.t() | nil,
            activate: (String.t() -> {:ok, pid()} | {:error, term()}) | nil,
            client: String.t() | nil,
            local_only: boolean()
          }
  end

  @scopes %{
    "initialize" => :observe,
    "subscribe" => :observe,
    "unsubscribe" => :observe,
    "session.events" => :observe,
    "session.list" => :observe,
    "session.get" => :observe,
    "blob.get" => :observe,
    "fs.list" => :observe,
    "fs.read" => :observe,
    "fs.upload" => :control,
    # The scratchpad's documents (Decision 870); each is read with `fs.read`.
    "scratch.list" => :observe,
    "workspace.recent" => :observe,
    "agents.list" => :observe,
    # An agent whole, and checked without writing (#503, Decision 841); writing one or
    # taking it away is `admin`, as `mcp.add` is: a definition decides what runs.
    "agents.get" => :observe,
    "agents.validate" => :observe,
    "agents.put" => :admin,
    "agents.delete" => :admin,
    "commands.list" => :observe,
    # A command a file defines sends the session its prompt, so it takes what input does.
    "commands.run" => :control,
    "workflows.list" => :observe,
    # The brief at any path it is given, which a read may migrate or read back into facts
    # there (Decision 838): what `memory.decline` takes, not what watching a session does
    # (Decision 854).
    "memory.get" => :control,
    # A no to rewriting a brief an older survey wrote (Decision 835): it writes only the
    # person's own answer, in the state directory.
    "memory.decline" => :control,
    # What a session's start asks (Decision 835), the daemon's alone. The plan answers with
    # the contents of other tools' files at the path it is given, the person's own among
    # them, and a yes writes into the repository and into the person's config directory:
    # both take what `config.set` and `memory.forget` take. A no writes only their answer.
    "onboard.plan" => :admin,
    "onboard.decline" => :control,
    "onboard.apply" => :admin,
    "context.get" => :observe,
    "mcp.status" => :observe,
    "workspace.search" => :observe,
    "worktree.list" => :observe,
    "input.send" => :control,
    "turn.cancel" => :control,
    # A command the person typed, run in the session's workspace at once (Decision 813):
    # `control`, as input is, and on top of it the session's owner or an `admin`, which the
    # handler asks, since a collaborator's `control` steers an agent whose shell asks first.
    "shell.run" => :control,
    "shell.cancel" => :control,
    "profile.switch" => :control,
    # The goal steers every later turn, so setting and clearing it take what input does;
    # reading it is reading the log.
    "session.goal.set" => :control,
    "session.goal.clear" => :control,
    "session.goal.get" => :observe,
    "session.effort.set" => :control,
    "session.effort.get" => :observe,
    # A loop sends the session input, one iteration after another, so it takes what input
    # does; so does stopping one. Reading it is reading the log.
    "session.loop.start" => :control,
    "session.loop.stop" => :control,
    "session.loop.get" => :observe,
    # Compacting now rewrites what the agent goes on with, as a turn may on its own, and
    # costs a model call: what input takes.
    "session.compact" => :control,
    # A wake past what the root cannot read: what a message that wakes the session takes.
    "session.repair" => :control,
    "approval.respond" => :control,
    "question.answer" => :control,
    # A no to what the harness proposed: `control`, and on top of it the owner, which the
    # handler asks, as `shell.run` does.
    "session.proposal.answer" => :control,
    "todo.edit" => :control,
    # A view's tool call the person approved where the view is shown (#1350): steering the
    # session, as input is.
    "view.call" => :control,
    # Presence says who is here, which every attached client is entitled to say and to
    # hear. It changes nothing, so it needs no more than a seat.
    "presence.set" => :observe,
    # Offering a tool that runs on somebody's machine is steering the session, so it
    # takes the same scope as sending it input.
    "tools.register" => :control,
    "tools.unregister" => :control,
    "session.create" => :admin,
    "session.archive" => :admin,
    "session.unarchive" => :admin,
    "session.pin" => :admin,
    "session.title.set" => :admin,
    # How long a session lasts, the person's say as archiving or erasing it is.
    "session.lifespan.set" => :admin,
    # Marking a session sensitive, one-way (#1239): the person's say, as its lifespan is.
    "session.sensitive.set" => :admin,
    "session.unpin" => :admin,
    "session.erase" => :admin,
    # Taking a private session over from another device, which then stops sealing it, is
    # the person's own say about where their session lives, like archiving or erasing it.
    "session.claim" => :admin,
    # Inviting a person into a private session hands them its key, and taking it back
    # re-keys it forward (#765): the person's own say about who reads their session.
    "session.invite" => :admin,
    "session.uninvite" => :admin,
    # Whom a private session is shared with, and one shared with this machine's person,
    # read from the plane's sealed copy: reading, as a listing is.
    "session.invites" => :observe,
    "session.read_sealed" => :observe,
    # A fork is a session created, from another's history (Decision 812).
    "session.fork" => :admin,
    "worktree.remove" => :admin,
    # Both change the user's own checkout — a merge lands a branch on it, a discard
    # throws work away — so they take the scope everything else that does takes.
    "worktree.merge" => :admin,
    "worktree.discard" => :admin,
    # Deleting what every agent on the repository starts from.
    "memory.forget" => :admin,
    "watch.set" => :admin,
    # Whether a workspace is watched says nothing a status line may not show.
    "watch.get" => :observe,
    # Saying who this machine's user is changes the name on every subsequent event, so
    # it takes the scope that everything else which changes the daemon takes. Reading it
    # back does not, because a client needs to know whether to offer the control at all.
    "identity.get" => :observe,
    "identity.link" => :admin,
    "identity.unlink" => :admin,
    # Taking back the plane token a client handed over stops the sealing it was for.
    "identity.sign_out" => :admin,
    # Trusting a plane's new signing key decides whose word on versions and limits this
    # machine takes, so it is the person's, as linking is (#657).
    "identity.accept_plane_key" => :admin,
    # The machine's own settings (#57). Reading them says nothing secret — the key is
    # reported as set or not, a secret's value as `****` — but trying a provider sends a
    # key to a URL, and saving changes what every later session on the machine does.
    "config.get" => :observe,
    "config.models" => :admin,
    "config.set" => :admin,
    "config.import" => :admin,
    # A plane's organisation document, kept as this machine's copy (Decision 869): what
    # every later session's defaults and limits are.
    "config.organisation" => :admin,
    # The plane's memory documents, kept as this machine's copy (#55): what every session
    # here reads first.
    "config.memory" => :admin,
    # The person's own memory on the plane, read and changed as them through this daemon's
    # sign-in (#55): what every session of theirs reads, on every machine.
    "me.memory" => :control,
    "me.memory.put" => :control,
    # Its history (versions and their text, two side by side) and a rollback, for the
    # desktop app's Memory view: the text is as much the person's as `me.memory`'s.
    "me.memory.history" => :control,
    "me.memory.rollback" => :control,
    # What a new session of the person's in a team reads, as one list of topics; and the
    # levels of the organisation's memory the person administers (a team admin their team's,
    # a platform admin the organisation's), read and changed in their own app as them, the
    # plane deciding who may. `control`, as the person's own memory is: the text is theirs
    # to read, and a save is a save.
    "memory.in_effect" => :control,
    # What a profile the person may use gives a session of theirs, the plane's composition
    # read as them: nothing in it is the machine's, so `observe`, as the plane has it.
    "profile.get" => :observe,
    "admin.memory.get" => :control,
    "admin.memory.preview" => :control,
    "admin.memory.put" => :control,
    # A page or a file published on the plane as the person, through this daemon's sign-in
    # (#62): what a client's "Publish…" sends, the files read on this machine.
    "artifact.publish" => :control,
    # The person's own artifacts there, for "Publish a new version of…", and the gallery.
    "artifact.list" => :observe,
    # The desktop app's viewer, each the plane's method of the same name with the scope
    # the plane gives it: reading one and opening it on its host, and the owner's controls.
    "artifact.get" => :observe,
    "artifact.open" => :observe,
    # A session's view on the artifacts host, opened as an artifact is (#1350).
    "view.open" => :observe,
    # The code editor's address on the artifacts host, for the Files view (#1351).
    "editor.open" => :observe,
    # One text file of a version, which the terminal reads a Markdown artifact from.
    "artifact.read" => :observe,
    "artifact.share" => :control,
    "artifact.unshare" => :control,
    "artifact.access.get" => :observe,
    "artifact.access.set" => :control,
    "profile.teams" => :observe,
    # The thread: read as the artifact is, written as a share is.
    "artifact.comments" => :observe,
    "artifact.comment" => :control,
    "artifact.comment.delete" => :control,
    "artifact.comment.edit" => :control,
    # Its shared state: read as the artifact is, saved by whoever may open it.
    "artifact.state.get" => :observe,
    "artifact.state.put" => :control,
    # Finding a person to share one with, which names nobody it does not find.
    "people.search" => :observe,
    "artifact.rollback" => :control,
    "artifact.pin" => :control,
    # A put over a version that sends no files: the owner moving who may open it.
    "artifact.put" => :control,
    # Whose it is: handed to a team, or taken back from one.
    "artifact.transfer" => :control,
    # One kept at the top of the person's own gallery, or let go.
    "artifact.keep" => :control,
    # Where this machine's copy of the plane's memory stands, and what each session here
    # last read: for the person's own debugging (`troupe memory --status`).
    "me.memory.status" => :observe,
    # A first run's questions (Decision 705): reading where it stands says nothing
    # secret; answering sends a key to a provider, writes the settings and starts a
    # session, so it takes what `config.set` takes.
    "setup.get" => :observe,
    "setup.answer" => :admin,
    # The person's own MCP servers and skills (Decision 700): the daemon's only. Adding,
    # removing and checking are `admin`, since each names a command this machine runs.
    "mcp.list" => :observe,
    "mcp.add" => :admin,
    "mcp.remove" => :admin,
    "mcp.check" => :admin,
    # A value a server needs, into the operating system's store and named in the entry.
    "mcp.secret" => :admin,
    # A sign-in to a server that wants the person (Decision 741) puts a token of theirs
    # where a server can use it, and signing out takes it away: both are the person's.
    "mcp.sign_in" => :admin,
    "mcp.sign_out" => :admin,
    # One of those servers listed and called outside a session (Decision 748), for a client
    # that offers its tools to a pod: each goes out with the person's sign-in.
    "mcp.tools" => :admin,
    "mcp.call" => :admin,
    "skills.list" => :observe,
    "skills.discover" => :observe,
    "skills.add" => :admin,
    "skills.remove" => :admin,
    # The schedules on this computer (#1282): reading them says nothing a status line may
    # not; putting, switching, removing and running one decide what this machine runs, as
    # `mcp.add` does. Whether the daemon starts at login is the machine's own, as `setup`'s
    # answer is.
    "schedule.list" => :observe,
    "schedule.put" => :admin,
    "schedule.set" => :admin,
    "schedule.remove" => :admin,
    "schedule.run" => :admin,
    "daemon.login.set" => :admin,
    # Stopping the daemon between turns, so `troupe update` can replace its release
    # (Decision 865): the machine's own, and it ends every client's connection.
    "daemon.stop" => :admin,
    # A session offered to the plane for steering from another device, and taken back
    # (#58): the laptop person's, never a remote one's.
    "remote.offer" => :admin,
    "remote.withdraw" => :admin
  }

  # Every way a registration can fail for want of consent. All three answer with a fresh
  # challenge rather than an explanation, because the harness's next move is the same in
  # each case: show the words and ask again.
  @unconsented [
    :consent_required,
    :consent_belongs_to_another_client,
    :consent_covers_other_tools
  ]

  @type outcome ::
          {:ok, map()}
          | {:ok, map(), {:subscribed, Subscription.t()} | {:unsubscribed, String.t()}}
          | {:error, Error.t()}

  @doc "Every method this server implements, with the scope it needs."
  @spec methods() :: %{String.t() => atom()}
  def methods, do: @scopes

  @doc "Dispatch one request."
  @spec call(String.t(), map(), Context.t()) :: outcome()
  def call(method, params, %Context{} = context) do
    with :ok <- permitted(method, context),
         :ok <- session_ids(params),
         :ok <- local_only(method, params, context) do
      method |> idempotent(params, context) |> created(method, context)
    end
  rescue
    # A read that reached before what a pod's reader holds of a log, whose earlier part
    # could not be fetched: not answered from part of it.
    error in Source.Unreachable ->
      {:error, Error.new(:unavailable, %{session_id: error.session_id, reason: Exception.message(error)})}
  end

  # -- Local only ---------------------------------------------------------------
  #
  # A client in Local only makes no plane call, and the daemon makes none for the sessions
  # it runs (`Troupe.Gateway.LocalOnly`). A session is put under it, or taken out, by the
  # client that last gave it work: before the work, so a turn it starts is already under it,
  # and after a create, whose session there was no id for before.
  @work ~w(input.send commands.run session.goal.set session.loop.start session.compact)
  @invites ~w(session.invite session.uninvite session.invites session.read_sealed)
  @forwarded_artifacts ~w(artifact.get artifact.open artifact.read artifact.share artifact.unshare artifact.access.get artifact.access.set profile.teams artifact.comments artifact.comment artifact.comment.delete artifact.comment.edit artifact.state.get artifact.state.put people.search artifact.rollback artifact.pin artifact.put artifact.transfer view.open editor.open)

  defp local_only("remote.offer", params, context) do
    cond do
      context.local_only -> refuse_offer("this client is in Local only")
      LocalOnly.session?(params["session_id"]) -> refuse_offer("this session is under Local only")
      true -> :ok
    end
  end

  defp local_only(method, _params, %Context{local_only: true})
       when method in ["me.memory", "me.memory.put", "me.memory.history", "me.memory.rollback"] do
    refuse_local_only(
      "this client is in Local only, so the daemon does not ask the plane for your own memory; " <>
        "turn Local only off to read or change it"
    )
  end

  defp local_only("profile.get", _params, %Context{local_only: true}) do
    refuse_local_only(
      "this client is in Local only, so the daemon does not ask the plane what a profile gives a session; " <>
        "turn Local only off to read it"
    )
  end

  defp local_only(method, _params, %Context{local_only: true})
       when method in [
              "memory.in_effect",
              "admin.memory.get",
              "admin.memory.preview",
              "admin.memory.put"
            ] do
    refuse_local_only(
      "this client is in Local only, so the daemon does not ask the plane for its memory; " <>
        "turn Local only off to read or change it"
    )
  end

  # An invitation is the plane's to keep, and a sealed session's key the plane's to wrap.
  defp local_only(method, params, context) when method in @invites do
    if context.local_only or LocalOnly.session?(params["session_id"]),
      do:
        refuse_local_only(
          "Local only is on for this client or this session, so the plane is asked nothing about who is invited to it"
        ),
      else: :ok
  end

  # An artifact is published on the plane and listed from it, so a client in Local only, or
  # a session under it, publishes and lists nothing.
  defp local_only(method, params, context)
       when binary_part(method, 0, 9) == "artifact." or method in ["people.search", "profile.teams", "view.open", "editor.open"] do
    if context.local_only or LocalOnly.session?(params["session_id"]),
      do:
        refuse_local_only(
          "Local only is on for this client or this session, so nothing is published on the " <>
            "plane or listed from it (#{method})"
        ),
      else: :ok
  end

  defp local_only("session.create", %{"private" => true}, %Context{local_only: true}) do
    refuse_local_only(
      "this client is in Local only, and a private session is sealed to the plane; start it " <>
        "as a local session, or turn Local only off"
    )
  end

  # A claim registers the session at the plane and seals it from here: nothing of a session
  # under Local only goes there until a client not in Local only gives it work.
  defp local_only("session.claim", %{"session_id" => session_id}, _context)
       when is_binary(session_id) do
    if LocalOnly.session?(session_id),
      do: refuse_local_only(LocalOnly.sentence("session.claim")),
      else: :ok
  end

  defp local_only(method, %{"session_id" => session_id}, context)
       when method in @work and is_binary(session_id),
       do: given_work(session_id, context)

  defp local_only(_method, _params, _context), do: :ok

  defp refuse_offer(why),
    do:
      refuse_local_only(
        why <> ", so it is not offered to the plane for steering from another device"
      )

  # An offered session's events go to the plane for whoever steers it from elsewhere, so a
  # client in Local only gives it no work until the offer is withdrawn.
  defp given_work(session_id, %Context{local_only: true} = context) do
    if Remote.describe(session_id) do
      refuse_local_only(
        "this session is offered to the plane for steering from another device, and this " <>
          "client is in Local only: withdraw the offer first, or turn Local only off"
      )
    else
      LocalOnly.worked(context.connection, session_id)
    end
  end

  defp given_work(session_id, context), do: LocalOnly.worked(context.connection, session_id)

  defp refuse_local_only(reason),
    do: {:error, Error.new(:forbidden, %{local_only: true, reason: reason})}

  defp created({:ok, %{} = result} = outcome, method, context)
       when method in ["session.create", "session.fork"] do
    if is_binary(result["session_id"]),
      do: LocalOnly.worked(context.connection, result["session_id"])

    outcome
  end

  defp created({:ok, %{"session" => %{"session_id" => id}}} = outcome, "setup.answer", context)
       when is_binary(id) do
    LocalOnly.worked(context.connection, id)
    outcome
  end

  defp created(outcome, _method, _context), do: outcome

  defp permitted(method, context) do
    case Map.fetch(@scopes, method) do
      :error ->
        {:error, Error.new(:method_not_found, %{method: method})}

      {:ok, required} ->
        if required in context.scopes do
          :ok
        else
          {:error, Error.new(:forbidden, %{required_scope: Atom.to_string(required)})}
        end
    end
  end

  # Commands that change something carry a command_id and are replay-safe. Reads do
  # not need one, and requiring it would make a status bar carry bookkeeping for
  # nothing.
  defp idempotent(method, params, context) do
    case Map.get(params, "command_id") do
      nil ->
        handle(method, params, context)

      command_id ->
        Commands.once(ledger_key(context, command_id), fn -> handle(method, params, context) end)
    end
  end

  # A `command_id` is unique per client, not per server: the protocol promises that two
  # clients counting `c-1`, `c-2`, … from their own zero never collide, and the reference
  # clients do exactly that. So the ledger is keyed by who sent it as well as by what they
  # called it. The principal rather than the connection, because the whole point of the
  # ledger is that a retry after a *disconnect* is a no-op — and that retry arrives on a
  # new connection from the same person.
  defp ledger_key(%Context{principal: principal}, command_id) do
    {principal["subject"] || principal[:subject], command_id}
  end

  # A session id names a directory under the state root, and a dormant session is found
  # by a glob built on it. So every id a request carries — as `session_id`, as a branch's
  # `parent`, in a topic — is held to the shape the harness generates before any handler
  # sees it (#97): `*` found another session's log, and `..` or a separator a path
  # outside the one the id names. An absent or empty id is left for the handler to
  # report as the field it needed.
  defp session_ids(params) do
    case Enum.find(named_sessions(params), &malformed?/1) do
      nil ->
        :ok

      {field, _id} ->
        {:error, Error.new(:invalid_params, %{field: field, reason: "not a session id"})}
    end
  end

  defp malformed?({_field, id}), do: not Troupe.Session.valid_id?(id)

  defp named_sessions(params) do
    named =
      params
      |> Map.take(["session_id", "parent"])
      |> Enum.filter(fn {_field, id} -> is_binary(id) and id != "" end)

    with topic when is_binary(topic) <- Map.get(params, "topic"),
         {:ok, _kind, id} when is_binary(id) <- Session.parse_topic(topic) do
      [{"topic", id} | named]
    else
      _no_session -> named
    end
  end

  # -- reads ------------------------------------------------------------------

  # The list is the sessions not archived unless the filter asks for `archived: true`.
  defp handle("session.list", params, _context) do
    filter = (Map.get(params, "filter") || %{}) |> Map.update("archived", false, &(&1 == true))
    {:ok, %{"sessions" => Enum.map(Troupe.list_live_sessions(filter), &session_json/1)}}
  end

  defp handle("session.get", params, _context) do
    with {:ok, session_id} <- fetch(params, "session_id"),
         {:ok, session} <- lookup(session_id) do
      {:ok, Map.put(session_json(session), "head_seq", Troupe.head_seq(session_id))}
    end
  end

  # -- files ------------------------------------------------------------------
  #
  # Resolved through the session's mount table, like every file tool, so a client is
  # confined to exactly what the agent is. `fs.upload` needs `control` because putting a
  # file into a session's workspace is steering it.

  defp handle("fs.list", params, _context) do
    with {:ok, session_id} <- fetch(params, "session_id"),
         {:ok, workspace} <- workspace_of(session_id),
         {:ok, root} <- resolve_path(workspace, Map.get(params, "path") || ".", :read) do
      entries =
        root
        |> list_entries()
        |> Enum.map(&entry_json(workspace, &1))

      {:ok, %{"path" => Workspace.relative(workspace, root), "entries" => entries}}
    end
  end

  # A scratchpad document is read against the scratchpad alone, which is beside the log
  # and not in the working tree, so a session read from storage, which has its log back and
  # no tree, reads one too.
  defp handle("fs.read", %{"path" => "scratch:" <> _ = path} = params, _context) do
    with {:ok, session_id} <- fetch(params, "session_id"),
         {:ok, _session} <- lookup(session_id),
         {:ok, resolved, shown} <- scratch_document(session_id, path),
         {:ok, contents} <- read_file(resolved) do
      {:ok, read_answer(shown, contents)}
    end
  end

  defp handle("fs.read", params, _context) do
    with {:ok, session_id} <- fetch(params, "session_id"),
         {:ok, path} <- fetch(params, "path"),
         {:ok, workspace} <- workspace_of(session_id),
         {:ok, resolved} <- resolve_path(workspace, path, :read),
         {:ok, contents} <- read_file(resolved) do
      {:ok, read_answer(Workspace.relative(workspace, resolved), contents)}
    end
  end

  # One of the person's artifacts put into the session's workspace in place of bytes the
  # client sends (#920): the host fetches its files from the plane as the person who asked,
  # a pod over its control link and a daemon with its sign-in, so they never pass through
  # the client. `path` is the folder they land in (`session:/` where none is named), each at
  # its own path in the artifact; `file` narrows it to one. Each is an `fs_changed` of the
  # person's, as an upload of bytes is.
  defp handle("fs.upload", %{"artifact" => _} = params, context) do
    with {:ok, session_id} <- fetch(params, "session_id"),
         {:ok, artifact} <- fetch(params, "artifact"),
         {:ok, workspace} <- workspace_of(session_id),
         {:ok, fetched} <- artifact_files(session_id, artifact, params, context),
         {:ok, written} <- put_artifact(workspace, params["path"], fetched["files"]) do
      Enum.each(written, fn file ->
        Log.append(session_id, ["root"], :fs_changed, file, actor(context))
      end)

      {:ok,
       %{
         "artifact" => fetched["id"] || artifact,
         "title" => fetched["title"],
         "version" => fetched["version"],
         "files" => Enum.map(written, &%{"path" => &1["path"], "bytes" => &1["size"]})
       }}
    end
  end

  # `expected_hash` is the hash of the file as the client read it: a file that holds anything
  # else now, or is gone, is not written over, and the answer is `conflict` with what it
  # holds, the compare and the write one step. An `idempotency_key` sent again with the same
  # upload answers what the first answered and writes nothing; a pod and a daemon keep a
  # session's keys an hour, in memory.
  #
  # The file travels as `content`, its text, or as `bytes`, the base64 of any file, one of
  # the two: decoded once here, and the same binary goes to the same write, so the hash
  # answered, `expected_hash` and the key's "same bytes" are all over what is written and
  # never over its spelling on the wire. A pod runs this dispatch too.
  defp handle("fs.upload", params, context) do
    with {:ok, session_id} <- fetch(params, "session_id"),
         {:ok, path} <- fetch(params, "path"),
         {:ok, content} <- upload_body(params),
         {:ok, expected} <- optional_string(params, "expected_hash"),
         {:ok, key} <- optional_string(params, "idempotency_key"),
         {:ok, workspace} <- workspace_of(session_id),
         {:ok, resolved} <- resolve_path(workspace, path, :write) do
      asked = {resolved, expected, Digest.tagged(content)}
      upload = fn -> upload(session_id, workspace, resolved, content, expected, context) end

      case Writers.once(session_id, key, asked, upload) do
        {:error, :key_reused} ->
          {:error,
           Error.new(:invalid_params, %{
             field: "idempotency_key",
             reason: "this idempotency_key was sent with another upload in this session"
           })}

        answer ->
          answer
      end
    end
  end

  # What `show` put on the session's scratchpad, from its log, running or dormant
  # (Decision 870). The words are read with `fs.read` of each `path`.
  defp handle("scratch.list", params, _context) do
    with {:ok, session_id} <- fetch(params, "session_id"),
         {:ok, _session} <- lookup(session_id) do
      documents = session_id |> Troupe.Scratch.list() |> Enum.map(&Troupe.Scratch.to_json/1)
      {:ok, %{"documents" => documents}}
    end
  end

  defp handle("blob.get", params, _context) do
    with {:ok, session_id} <- fetch(params, "session_id"),
         {:ok, digest} <- fetch(params, "blob"),
         {:ok, bytes, size} <- Troupe.read_blob(session_id, digest, Map.get(params, "range")) do
      {:ok,
       %{
         "blob" => digest,
         "size" => size,
         "encoding" => "base64",
         "data" => Base.encode64(bytes)
       }}
    else
      {:error, :not_found} -> {:error, Error.new(:not_found, %{kind: "blob"})}
      other -> other
    end
  end

  # The project brief, as a client shows it: status, where it is, when it was built and
  # what it covers, and the text itself for a client that renders it. `refresh_due` is
  # whether a client that refreshes it by itself should start a librarian now, and
  # `refresh_held_until` until when a try that built nothing holds that off. `facts` are
  # what the brief is now made of, each with its status as read now, and `generated` says
  # `text` is their view (Decision 839). `model` says whether a model can be asked under the
  # workspace's own config (`Troupe.Config.key_problem/1`), which a client starting a
  # librarian there needs and the machine's `setup.get` cannot say (Decision 854).
  # `repository` is whether the brief is a repository's: false outside one and in a folder
  # the repository ignores, which keeps a brief of its own that no librarian refreshes by
  # itself. Where the brief is is asked of git once, and every answer is read from there.
  defp handle("memory.get", params, _context) do
    with {:ok, workspace} <- fetch(params, "workspace"),
         workspace = Path.expand(workspace),
         {:ok, config} <- workspace_config(workspace) do
      where = Troupe.Session.Memory.locate(workspace)
      brief = Troupe.Session.Memory.brief(where)
      held = Troupe.Session.Memory.held_until(where, config)

      {:ok,
       %{
         "status" => where |> Troupe.Session.Memory.status(config) |> to_string(),
         "path" => Troupe.Session.Memory.path(where),
         "built_at" => brief && brief.built_at && DateTime.to_iso8601(brief.built_at),
         "sections" => if(brief, do: Troupe.Memory.titles(brief), else: []),
         "text" => brief && Troupe.Memory.render(brief),
         "repository" => Troupe.Session.Memory.repository?(where),
         "refresh_due" => Troupe.Session.Memory.refresh_due?(where, config),
         "refresh_held_until" => held && DateTime.to_iso8601(held),
         "facts" => Facts.list(where),
         "generated" => true,
         "model" => model_json(Troupe.Config.key_problem(config))
       }}
    end
  end

  # One fact, by its `id`, or with none the whole brief with the record of a librarian's
  # try at it, which is kept where the workspace's config keeps state; a config that
  # cannot be read leaves that under the default.
  defp handle("memory.forget", %{"id" => id} = params, _context) when is_binary(id) do
    with {:ok, workspace} <- fetch(params, "workspace") do
      workspace = Path.expand(workspace)
      kept? = kept?(workspace, id)

      case Facts.delete(workspace, id) do
        :ok -> {:ok, %{"forgotten" => true, "id" => id}}
        {:error, reason} -> {:error, not_forgotten(workspace, id, kept?, reason)}
      end
    end
  end

  defp handle("memory.forget", params, _context) do
    with {:ok, workspace} <- fetch(params, "workspace") do
      workspace = Path.expand(workspace)

      state_dir =
        case workspace_config(workspace) do
          {:ok, config} -> config.state_dir
          {:error, _error} -> nil
        end

      :ok = Troupe.Session.Memory.forget(workspace, state_dir)
      {:ok, %{"forgotten" => true}}
    end
  end

  # The person said no to rewriting a brief an older survey wrote (Decision 835): not asked
  # again until the survey changes. Kept where the workspace's config keeps state.
  defp handle("memory.decline", params, _context) do
    with {:ok, workspace} <- fetch(params, "workspace"),
         workspace = Path.expand(workspace),
         {:ok, config} <- workspace_config(workspace) do
      case Onboarding.decline_brief(workspace, config: config) do
        :ok -> {:ok, %{"declined" => true}}
        {:error, reason} -> {:error, Error.new(:internal_error, %{reason: reason})}
      end
    end
  end

  # The provenance of the session's prompt (Decision 706): every instruction file and
  # the brief, with its scope, size and share of the budget, as a client's `/context`
  # shows it. Read from disk now, as the next turn will read it, so it says what an edit
  # will do; what a past turn read is its `instructions_loaded` event.
  defp handle("context.get", params, _context) do
    with {:ok, session_id} <- fetch(params, "session_id"),
         {:ok, session} <- lookup(session_id),
         workspace = Path.expand(session.workspace),
         {:ok, config} <- workspace_config(workspace) do
      {documents, from} = session_memory(session_id, config.plane_memory)
      config = %{config | plane_memory: documents}

      provenance =
        Troupe.Instructions.provenance(workspace, config, instruction_focus(session_id))

      provenance = if(from, do: Map.put(provenance, "memory_from", from), else: provenance)
      {:ok, with_skills(provenance, session_id)}
    end
  end

  # The session's own MCP servers: what a client's `/mcp` page shows. `layer` and
  # `source` say which file each came from (Decision 700).
  defp handle("mcp.status", params, _context) do
    with {:ok, session_id} <- fetch(params, "session_id"),
         {:ok, _session} <- lookup(session_id) do
      servers =
        session_id
        |> LocalMCP.status()
        |> Enum.map(fn server ->
          %{
            "name" => server.name,
            "state" => to_string(server.state),
            "tools" => server.tools,
            "error" => server.error,
            "layer" => to_string(server[:layer] || :config),
            "source" => server[:source] && Troupe.Paths.display(server[:source])
          }
        end)

      {:ok, %{"servers" => servers}}
    end
  end

  defp handle("workflows.list", params, _context) do
    with {:ok, workspace} <- fetch(params, "workspace") do
      {:ok, %{"workflows" => workspace |> Path.expand() |> Workflow.available()}}
    end
  end

  # The agents a session here could run, each whole, checked, written and taken away
  # (`Troupe.Gateway.Agents`, Decisions 825, 829 and 841). Writing them is the daemon's.
  defp handle("agents." <> _ = method, params, _context), do: Agents.call(method, params)
  defp handle("schedule." <> _ = method, params, _context), do: Schedules.call(method, params)
  defp handle("daemon.login.set", params, _context), do: Schedules.call("daemon.login.set", params)

  # The slash commands a client may offer for this session (Decision 698): the harness's
  # table, then one entry per primary agent, described by its definition. The agents are
  # the ones the running session was started with, which on a pod are its bundle's as the
  # team's grant narrows them; a session that is asleep has them loaded for its workspace,
  # as `agents.list` answers, rather than woken to be asked. Then the commands the user's
  # and the workspace's markdown files define (Decision 763), read as the list is asked
  # for, so a file written a moment ago is in it.
  defp handle("commands.list", params, _context) do
    with {:ok, session_id} <- fetch(params, "session_id"),
         {:ok, session} <- lookup(session_id) do
      {:ok, %{"commands" => Troupe.Commands.list(table_opts(session_id, session))}}
    end
  end

  # A command a file defines, run by the harness rather than a client (Decision 763):
  # the file's prompt, with what was typed after the name for `$ARGUMENTS`, goes to the
  # session exactly as `input.send` would send it, under the same `command_id`. Only a
  # name the session's table lists as defined runs; a built-in is the client's to run.
  # A workspace's command asks once first while the session approves everything itself
  # (Decision 814), and the answer names the question it asked.
  defp handle("commands.run", params, context) do
    with {:ok, session_id} <- fetch(params, "session_id"),
         {:ok, name} <- fetch(params, "name"),
         {:ok, arguments} <- command_arguments(params),
         {:ok, session} <- lookup(session_id),
         {:ok, command} <- defined_command(session_id, session, name),
         :ok <- activate(session_id, context) do
      command_id = Map.get(params, "command_id")

      opts =
        [actor: actor(context), workspace: Path.expand(session.workspace)] ++
          command_opts(params)

      case Troupe.Commands.run(session_id, command, arguments, opts) do
        {:ok, :sent} ->
          {:ok, %{"accepted" => true, "command_id" => command_id}}

        {:ok, {:asking, call_id}} ->
          {:ok, %{"accepted" => true, "command_id" => command_id, "question" => call_id}}
      end
    end
  end

  # At most `limit` of them, twenty where it is not a positive number.
  defp handle("workspace.recent", params, _context) do
    limit =
      case Map.get(params, "limit") do
        limit when is_integer(limit) and limit > 0 -> limit
        _none -> 20
      end

    {:ok, %{"workspaces" => Troupe.recent_workspaces(limit)}}
  end

  defp handle("workspace.search", params, _context) do
    query = Map.get(params, "query", "")
    limit = Map.get(params, "limit", 20)
    {:ok, %{"workspaces" => Troupe.search_workspaces(query, limit)}}
  end

  # `status: false` answers each tree's path, branch and session alone: what a client asks
  # that only wants to know which trees there are, or whether there is a repository.
  defp handle("worktree.list", params, _context) do
    status? = Map.get(params, "status") != false
    {:ok, %{"worktrees" => Worktrees.list(Map.get(params, "workspace"), status: status?)}}
  end

  # -- subscriptions ----------------------------------------------------------

  defp handle("subscribe", params, context) do
    with {:ok, topic} <- fetch(params, "topic"),
         {:ok, kind, session_id} <- parse_topic(topic),
         :ok <- ensure_exists(kind, session_id),
         {:ok, from} <- subscribe_from(params) do
      level = if Map.get(params, "level") == "summary", do: :summary, else: :detail

      # Where the replay starts, and the log held back to it, before anything is registered:
      # a cursor a pod's reader cannot fetch back to is refused with nothing subscribed.
      {checkpoint, asked} = start_at(kind, from, session_id, params)
      {from_seq, first_seq} = held(kind, session_id, asked)

      # Register before reading the head, so an event published during the replay is
      # delivered after it rather than lost between the two.
      :ok = Session.subscribe(topic)

      head_seq = if session_id, do: Troupe.head_seq(session_id), else: 0

      replay =
        case {kind, from_seq} do
          {:session, seq} when is_integer(seq) -> Troupe.replay_from(session_id, seq)
          _ -> []
        end

      subscription = %Subscription{
        id: context.next_subscription_id,
        topic: topic,
        level: level,
        session_id: session_id,
        cursor: from_seq || head_seq,
        replay: replay
      }

      answer =
        kind
        |> subscribe_answer(from, subscription.id, head_seq, checkpoint, from_seq)
        |> then(&if(first_seq, do: Map.put(&1, "first_seq", first_seq), else: &1))

      {:ok, answer, {:subscribed, subscription}}
    end
  end

  # A page of the history before a seq, for a reader that started from a checkpoint and
  # scrolls back. A read: it activates nothing.
  defp handle("session.events", params, _context) do
    with {:ok, session_id} <- fetch(params, "session_id"),
         {:ok, before} <- seq_param(params, "before"),
         {:ok, limit} <- events_limit(params),
         :ok <- known(session_id) do
      {events, more} = Troupe.events_before(session_id, before, limit)
      {:ok, %{"events" => Enum.map(events, &Event.to_json/1), "more" => more}}
    end
  end

  defp handle("unsubscribe", params, _context) do
    with {:ok, id} <- fetch(params, "subscription_id") do
      {:ok, %{"unsubscribed" => true}, {:unsubscribed, id}}
    end
  end

  # -- steering ---------------------------------------------------------------

  defp handle("input.send", params, context) do
    with {:ok, session_id} <- fetch(params, "session_id"),
         {:ok, text} <- fetch(params, "text"),
         :ok <- activate(session_id, context) do
      # The client's own id travels with the input, so `input_queued` and
      # `input_accepted` name the very send an optimistic render is waiting on rather
      # than something that merely looks like it.
      command_id = Map.get(params, "command_id")
      opts = if command_id, do: [command_id: command_id], else: []

      Troupe.send_input(session_id, text, :user, actor(context), opts)
      {:ok, %{"accepted" => true, "command_id" => command_id}}
    end
  end

  defp handle("turn.cancel", params, context) do
    with {:ok, session_id} <- fetch(params, "session_id"),
         :ok <- activate(session_id, context) do
      # Who stopped the turn is written with it, as every other steering command is.
      Troupe.cancel(session_id, actor(context))
      {:ok, %{"accepted" => true}}
    end
  end

  # A command the person typed (`!cmd`, Decision 813), run where the session runs, in its
  # workspace, through the agent's own runner. Activating, as input is. The answer names
  # the run; what it prints comes as `shell_output` and its end as `user_shell`. A replayed
  # `command_id` answers the same run and runs nothing again.
  defp handle("shell.run", params, context) do
    with {:ok, session_id} <- fetch(params, "session_id"),
         {:ok, command} <- fetch(params, "command"),
         {:ok, timeout} <- shell_timeout(params),
         :ok <- session_owner(context),
         :ok <- activate(session_id, context) do
      opts =
        [actor: actor(context), agent: Map.get(params, "agent") != false, timeout_ms: timeout] ++
          command_opts(params)

      case Troupe.shell_run(session_id, command, opts) do
        {:ok, run_id} ->
          {:ok,
           %{
             "accepted" => true,
             "run_id" => run_id,
             "command_id" => Map.get(params, "command_id")
           }}

        {:error, {:forbidden, setting, reason}} ->
          {:error, Error.new(:forbidden, %{setting: setting, reason: reason})}

        {:error, :no_session} ->
          {:error, Error.new(:unavailable, %{reason: "the session is not running"})}
      end
    end
  end

  # Not activating: a dormant session runs no command.
  defp handle("shell.cancel", params, context) do
    with {:ok, session_id} <- fetch(params, "session_id"),
         {:ok, run_id} <- fetch(params, "run_id"),
         :ok <- session_owner(context),
         {:ok, _session} <- lookup(session_id) do
      case Troupe.shell_cancel(session_id, run_id) do
        :ok -> {:ok, %{"accepted" => true, "run_id" => run_id}}
        {:error, :not_running} -> {:error, Error.new(:not_found, %{kind: "run", run_id: run_id})}
      end
    end
  end

  # A session's agent, its root's, which is a branch's too: a branch is a session (Decision
  # 646). Read from its file now, so an agent saved a moment ago is one to switch to, and
  # applied at the turn boundary; a name nothing defines, a subagent's or a function agent's
  # is refused with nothing written. The effect is `profile_switched`, carrying this
  # `command_id`.
  defp handle("profile.switch", params, context) do
    with {:ok, session_id} <- fetch(params, "session_id"),
         {:ok, profile} <- fetch(params, "profile"),
         :ok <- activate(session_id, context) do
      opts = [actor: actor(context)] ++ command_opts(params)

      case Troupe.switch_profile(session_id, profile, opts) do
        {:ok, definition} ->
          {:ok,
           %{
             "accepted" => true,
             "profile" => definition.name,
             "layer" => Local.layer(definition)
           }}

        {:error, {:unknown_agent, name}} ->
          {:error, Error.new(:not_found, %{kind: "agent", name: name})}

        {:error, {:not_primary, name}} ->
          {:error,
           Error.new(:invalid_params, %{
             field: "profile",
             reason:
               "#{name} is a subagent, which an agent delegates to: a session or a branch " <>
                 "runs a primary agent"
           })}

        {:error, {:function_agent, sentence}} ->
          {:error, Error.new(:invalid_params, %{field: "profile", reason: sentence})}

        {:error, :no_session} ->
          {:error, Error.new(:unavailable, %{reason: "the session is not running"})}
      end
    end
  end

  # The session's goal. Setting and clearing are activating, like a profile switch: the
  # root agent is what writes `goal_set` and `goal_cleared` and reads the goal into its
  # prompt. The answer is the acknowledgement; the event, carrying this `command_id`, is
  # the effect. Reading answers from the log, so a dormant session stays dormant.
  defp handle("session.goal.set", params, context) do
    with {:ok, session_id} <- fetch(params, "session_id"),
         {:ok, text} <- goal_text(params),
         :ok <- activate(session_id, context) do
      Troupe.set_goal(session_id, text, actor(context), command_opts(params))
      {:ok, %{"accepted" => true}}
    end
  end

  defp handle("session.goal.clear", params, context) do
    with {:ok, session_id} <- fetch(params, "session_id"),
         :ok <- activate(session_id, context) do
      Troupe.clear_goal(session_id, actor(context), command_opts(params))
      {:ok, %{"accepted" => true}}
    end
  end

  defp handle("session.goal.get", params, _context) do
    with {:ok, session_id} <- fetch(params, "session_id"),
         {:ok, _session} <- lookup(session_id) do
      case Troupe.goal(session_id) do
        nil -> {:ok, %{"goal" => nil, "set_by" => nil, "set_at" => nil}}
        goal -> {:ok, %{"goal" => goal.text, "set_by" => goal.set_by, "set_at" => goal.set_at}}
      end
    end
  end

  # The session's reasoning effort and temperature. Setting activates, like the goal: the
  # root agent is what writes `session_effort_changed` and sends what was chosen. Reading
  # wakes nothing.
  defp handle("session.effort.set", params, context) do
    with {:ok, session_id} <- fetch(params, "session_id"),
         {:ok, change} <- effort_change(params),
         :ok <- activate(session_id, context) do
      case Troupe.set_effort(session_id, change, actor(context), command_opts(params)) do
        :ok ->
          {:ok, %{"accepted" => true}}

        {:error, {:refused, sentence}} ->
          {:error, Error.new(:conflict, %{reason: sentence})}

        {:error, :busy} ->
          {:error, Error.new(:conflict, %{reason: "the agent is preparing a turn: try again in a moment"})}

        {:error, :no_session} ->
          {:error, Error.new(:unavailable, %{reason: "the session is not running"})}
      end
    end
  end

  defp handle("session.effort.get", params, _context) do
    with {:ok, session_id} <- fetch(params, "session_id"),
         {:ok, _session} <- lookup(session_id) do
      {:ok, Troupe.effort(session_id)}
    end
  end

  # Compact the conversation now (`/compact`). Activating, like the goal: the root agent
  # is what compacts. The answer is the acknowledgement; `compacted` with `reason: manual`,
  # carrying this `command_id`, is the effect. Refused while a turn runs, and while there
  # is too little to compact, with what to do instead.
  defp handle("session.compact", params, context) do
    with {:ok, session_id} <- fetch(params, "session_id"),
         :ok <- activate(session_id, context) do
      case Troupe.compact(session_id, actor(context), command_opts(params)) do
        :ok ->
          {:ok, %{"accepted" => true}}

        {:error, :busy} ->
          {:error,
           Error.new(:conflict, %{
             reason: "the agent is in the middle of a turn: compact once it has finished, or cancel it first"
           })}

        {:error, :too_little} ->
          {:error,
           Error.new(:conflict, %{
             reason:
               "there is too little to compact yet: a compaction keeps the last few messages " <>
                 "as they are, and there is nothing before them to summarise"
           })}

        {:error, :no_session} ->
          {:error, Error.new(:unavailable, %{reason: "the session is not running"})}
      end
    end
  end

  # Wake a session whose root cannot start from its log, past the events its replay raises
  # on. The answer lists them; each one's `log_repaired` is the effect, and the session is
  # awake as any activating command leaves it. On a pod only the plane wakes a session, and
  # a root there that crashes on its log puts its session to sleep at once.
  defp handle("session.repair", _params, %Context{activate: activate}) when activate != nil do
    {:error,
     Error.new(:unavailable, %{
       reason: "a session on a pod is woken by its plane, which cannot wake it past an event it cannot read"
     })}
  end

  defp handle("session.repair", params, context) do
    with {:ok, session_id} <- fetch(params, "session_id") do
      case Troupe.repair(session_id, actor: actor(context), client: context.client) do
        {:ok, skipped} -> {:ok, %{"woken" => true, "skipped" => skipped}}
        error -> activated_error(session_id, error, false)
      end
    end
  end

  # A loop towards the goal (Decision 679). Starting one activates the session, since its
  # iterations are the root agent's turns; the answer names the loop and its cap, and the
  # effect is `loop_started`, carrying this `command_id`, then the iterations. A session
  # with no goal, or with a loop already running, is refused with what to do instead.
  defp handle("session.loop.start", params, context) do
    with {:ok, session_id} <- fetch(params, "session_id"),
         {:ok, max} <- loop_iterations(params),
         :ok <- activate(session_id, context) do
      opts = [max_iterations: max] ++ command_opts(params)

      case Troupe.start_loop(session_id, actor(context), opts) do
        {:ok, loop} ->
          {:ok,
           %{"accepted" => true, "loop_id" => loop.id, "max_iterations" => loop.max_iterations}}

        {:error, :no_goal} ->
          {:error,
           Error.new(:conflict, %{
             needs: "goal",
             reason: "the session has no goal to loop towards: set one with session.goal.set"
           })}

        {:error, {:already_running, loop_id}} ->
          {:error,
           Error.new(:conflict, %{
             loop_id: loop_id,
             reason: "a loop is already running: session.loop.stop stops it"
           })}

        {:error, :no_session} ->
          {:error, Error.new(:unavailable, %{reason: "the session is not running"})}
      end
    end
  end

  # Not activating: a dormant session's loop is not running, so there is nothing to stop,
  # and the log already reads it as interrupted.
  defp handle("session.loop.stop", params, context) do
    with {:ok, session_id} <- fetch(params, "session_id"),
         {:ok, _session} <- lookup(session_id) do
      :ok = Troupe.stop_loop(session_id, actor(context), command_opts(params))
      {:ok, %{"accepted" => true}}
    end
  end

  defp handle("session.loop.get", params, _context) do
    with {:ok, session_id} <- fetch(params, "session_id"),
         {:ok, _session} <- lookup(session_id) do
      {:ok, %{"loop" => Troupe.loop(session_id)}}
    end
  end

  # An answer may carry more than its word: a delegation's `agent` to send it to another
  # subagent and `brief` with the parts the person edited (Decision 850), a publication's
  # `visibility` and `owner` for whom it is and whose it is, and `reason` with a no. A
  # wrong one is refused with the sentence that says why, and the request waits on.
  #
  # `allow_always` writes the person's own rule for the tool first, into the file `scope`
  # names, and then answers the call as allowed. Only on this computer: a pod's rules are
  # its worker profile's, which an administrator sets, and no person has a file there.
  defp handle("approval.respond", %{"decision" => "allow_always"} = params, context) do
    with {:ok, session_id} <- fetch(params, "session_id"),
         {:ok, call_id} <- fetch(params, "call_id"),
         :ok <- lasting_here(session_id),
         :ok <- rule_writer(context),
         :ok <- activate(session_id, context),
         {:ok, req} <- lasting_request(session_id, call_id),
         {:ok, session} <- lookup(session_id),
         scope = Map.get(params, "scope") || "everywhere",
         {:ok, written} <- write_allow(req.tool, scope, session.workspace) do
      answer = %{"always" => written}

      case Troupe.approve(session_id, call_id, :allow_always, actor(context), answer) do
        :ok -> {:ok, %{"accepted" => true, "rule" => written}}
        {:error, sentence} -> {:error, Error.new(:invalid_params, %{reason: sentence})}
      end
    end
  end

  defp handle("approval.respond", params, context) do
    with {:ok, session_id} <- fetch(params, "session_id"),
         {:ok, call_id} <- fetch(params, "call_id"),
         {:ok, decision} <- fetch(params, "decision"),
         {:ok, decision} <- parse_decision(decision),
         :ok <- activate(session_id, context) do
      answer =
        params
        |> Map.take(~w(agent brief reason visibility owner))
        |> Map.reject(fn {_k, v} -> is_nil(v) end)

      case Troupe.approve(session_id, call_id, decision, actor(context), answer) do
        :ok -> {:ok, %{"accepted" => true}}
        {:error, sentence} -> {:error, Error.new(:invalid_params, %{reason: sentence})}
      end
    end
  end

  # The answer to an `ask_user`, from whoever is attached: text, or `answers` by id for
  # several questions asked at once. Brings a dormant session back like an approval does,
  # since the tool task is what is waiting for it.
  defp handle("question.answer", params, context) do
    with {:ok, session_id} <- fetch(params, "session_id"),
         {:ok, call_id} <- fetch(params, "call_id"),
         {:ok, answer} <- given_answer(params),
         :ok <- activate(session_id, context) do
      case Troupe.answer(session_id, call_id, answer, actor(context)) do
        :ok -> {:ok, %{"accepted" => true}}
        {:error, sentence} -> {:error, Error.new(:invalid_params, %{reason: sentence})}
      end
    end
  end

  # The owner's no to what the harness proposed: `later`, or `never` for its key, which the
  # host keeps. Brings a dormant session back, as an answer to a question does, since its
  # tree holds the proposal. A yes is the plane's (`session.proposal.accept`).
  defp handle("session.proposal.answer", params, context) do
    with {:ok, session_id} <- fetch(params, "session_id"),
         {:ok, id} <- fetch(params, "id"),
         {:ok, decision} <- fetch(params, "decision"),
         :ok <- proposal_owner(context),
         :ok <- activate(session_id, context) do
      case Proposals.answer(session_id, id, decision, actor(context)) do
        :ok -> {:ok, %{"accepted" => true, "id" => id, "decision" => decision}}
        {:error, reason} -> {:error, Error.new(:invalid_params, %{reason: reason})}
      end
    end
  end

  # A view's `tools/call`, which the client that shows the view relayed once the person said
  # yes there (#1350). The session's root runs it through its own gate, so a tool its rules
  # deny is refused; the answer is the MCP result the view is given.
  defp handle("view.call", params, context) do
    with {:ok, session_id} <- fetch(params, "session_id"),
         {:ok, view} <- fetch(params, "view"),
         {:ok, server} <- fetch(params, "server"),
         {:ok, tool} <- fetch(params, "tool"),
         {:ok, arguments} <- view_arguments(params["arguments"]),
         :ok <- activate(session_id, context) do
      call = %{view: view, server: server, tool: tool, arguments: arguments, command_id: params["command_id"]}

      case Troupe.view_call(session_id, call, actor(context)) do
        {:ok, %{ok?: ok, content: content}} ->
          {:ok, %{"content" => [%{"type" => "text", "text" => content}], "isError" => not ok}}

        {:error, :no_session} ->
          {:error, Error.new(:not_found, %{kind: "session", id: session_id})}

        {:error, {:refused, sentence}} ->
          {:error, Error.new(:forbidden, %{reason: sentence})}
      end
    end
  end

  defp handle("todo.edit", params, context) do
    with {:ok, session_id} <- fetch(params, "session_id"),
         {:ok, action} <- fetch(params, "action"),
         {:ok, edit} <- build_edit(action, params),
         :ok <- activate(session_id, context) do
      Troupe.send_input(session_id, edit, :tui_todo_edit)
      {:ok, %{"accepted" => true}}
    end
  end

  # -- presence ---------------------------------------------------------------

  # Ephemeral, and structurally so: `Presence` has no path to the log. Deliberately not
  # an activating command — a session must not be woken because somebody's cursor moved,
  # and there is nobody to tell if it is asleep.
  defp handle("presence.set", params, context) do
    with {:ok, session_id} <- fetch(params, "session_id"),
         {:ok, presence_state} <- fetch(params, "state") do
      Presence.publish(session_id, context.principal, presence_state, Map.get(params, "agent"))
      {:ok, %{"accepted" => true}}
    end
  end

  # -- client-hosted tools ----------------------------------------------------

  # Two steps, always. Without consent the answer is the challenge to show the person;
  # with it, the registration. A client cannot skip the first step by inventing the
  # answer to it, because the challenge is issued by the session and spent once.
  defp handle("tools.register", params, context) do
    with {:ok, session_id} <- fetch(params, "session_id"),
         {:ok, specs} <- tool_specs(params, context),
         :ok <- activate(session_id, context) do
      subject = subject(context)
      consent = Map.get(params, "consent") || %{}

      case ClientTools.register(session_id, context.connection, consent,
             specs: specs,
             subject: subject,
             actor: actor(context)
           ) do
        {:ok, registered} ->
          {:ok, %{"registered" => registered, "taint" => "personal_connector"}}

        {:error, reason} when reason in @unconsented ->
          challenge(session_id, context, specs, reason)

        # A refusal the model can relay. `forbidden` with a sentence, rather than the
        # transport error a client would otherwise show: the person asked for their notes
        # tool and the answer is that this platform does not take client-hosted tools,
        # which is something they can act on.
        {:error, :managed_mcp_servers_only} ->
          {:error,
           Error.new(:forbidden, %{
             setting: "managed_mcp_servers_only",
             reason:
               "this platform does not accept client-hosted tools; only the profile's MCP servers are available"
           })}

        # The same, from the worker profile rather than the platform (Decision 862), and it
        # names the profile, since that is what an administrator changes.
        {:error, {:personal_tools_forbidden, profile}} ->
          {:error,
           Error.new(:forbidden, %{
             setting: "personalTools",
             profile: profile,
             reason:
               "the profile #{profile} does not take a person's own tools " <>
                 "(personalTools: forbid); only the profile's MCP servers are available"
           })}

        {:error, reason} ->
          {:error, Error.new(:unavailable, %{reason: to_string(reason)})}
      end
    end
  end

  defp handle("tools.unregister", params, context) do
    with {:ok, session_id} <- fetch(params, "session_id") do
      names =
        case Map.get(params, "tools") do
          names when is_list(names) -> Enum.map(names, &prefixed/1)
          _ -> :all
        end

      {:ok, gone} = ClientTools.unregister(session_id, context.connection, names)
      {:ok, %{"unregistered" => gone}}
    end
  end

  # -- lifecycle --------------------------------------------------------------

  defp handle("session.create", params, context) do
    with {:ok, workspace} <- fetch(params, "workspace"),
         {:ok, title} <- title_of(params),
         {:ok, lifespan} <- lifespan_of(params["lifespan"], :create),
         :ok <- sensitive_at_create(params["sensitive"]),
         {:ok, parent} <- parent_of(params),
         {:ok, resolved} <- where(workspace, params) do
      private? = Map.get(params, "private", false) == true
      {profile, task} = workflow_of(params, workspace)

      # The client that asked is the one the session names to the provider (Decision 787).
      config = [client: context.client] ++ List.wrap(overrides(Map.get(params, "config")))

      # Its id is made here so the session is put under its client's Local only (or out of
      # it) before it starts: a create with a prompt starts the first turn inside the start,
      # and that turn is the client's work as much as any later one.
      session_id = Troupe.Session.generate_id()
      :ok = LocalOnly.worked(context.connection, session_id)

      opts =
        [
          workspace: resolved.path,
          agent: profile,
          config_overrides: config,
          session_id: session_id
        ]
        |> maybe_put(:task, task)
        |> maybe_put(:parent, parent)
        |> maybe_put(:lifespan, if(lifespan != "normal", do: lifespan))
        |> maybe_private(private?)

      case session_agent(profile, parent, resolved.path) || Troupe.start_session(opts) do
        {:ok, session} ->
          named(session.id, title)
          # Before sealing starts, whose first registration tells the plane the word.
          lasting(session.id, lifespan)
          :ok = sensitive_from_start(session.id, params["sensitive"], context)

          {:ok,
           %{
             "session_id" => session.id,
             "title" => title,
             "lifespan" => lifespan,
             "workspace" => resolved.path,
             "worktree" => resolved.worktree,
             "branch" => resolved.branch,
             "parent" => parent,
             # Whether it is *actually* being sealed, not whether it was asked for. A
             # laptop that is offline, or one nobody has linked, creates the session and
             # says so — the alternative is refusing to work without a network, which is
             # the coupling the whole idea avoids.
             "syncing" => private? and start_sealing(session.id, resolved.path)
           }}

        {:error, reason} ->
          # Marked before a start that never happened: the mark goes with the refusal.
          :ok = LocalOnly.never_started(session_id)
          {:error, not_created(reason)}
      end
    end
  end

  # Dormant, and out of the session list until `session.unarchive`, kept whole: the mark
  # is a file beside the log, as a pin is. Marked first, so a session that has no log is
  # refused before anything is stopped.
  defp handle("session.archive", params, _context) do
    with {:ok, session_id} <- fetch(params, "session_id"),
         :ok <- archived(session_id, true) do
      Troupe.stop_session(session_id)
      # After the tree, so that `session_dormant` is in the log this seals, and a private
      # session is written down before the daemon says it is dormant. A local session has
      # no sealer and this is a no-op.
      Private.stop(session_id)
      {:ok, %{"session_id" => session_id, "state" => "dormant", "archived" => true}}
    end
  end

  defp handle("session.unarchive", params, _context) do
    with {:ok, session_id} <- fetch(params, "session_id"),
         :ok <- archived(session_id, false) do
      {:ok, %{"session_id" => session_id, "archived" => false}}
    end
  end

  defp handle("session.pin", params, _context), do: pin(params, true)

  # A person's name for a local session, kept beside its log; an empty one takes it off.
  # A pod session's is the plane's, which a pod refuses for that reason.
  defp handle("session.title.set", params, _context) do
    with {:ok, session_id} <- fetch(params, "session_id") do
      case Troupe.title_session(session_id, params["title"]) do
        {:ok, title} ->
          {:ok, %{"session_id" => session_id, "title" => title}}

        {:error, :not_found} ->
          {:error, Error.new(:not_found, %{session_id: session_id})}

        {:error, {:title, sentence}} ->
          {:error, Error.new(:invalid_params, %{field: "title", reason: sentence})}

        {:error, reason} ->
          {:error, Error.new(:internal_error, %{reason: reason})}
      end
    end
  end

  defp handle("session.unpin", params, _context), do: pin(params, false)

  # How long a session on this computer lasts (#1209): the mark beside its log, which this
  # daemon's sweep reads, and a line in a running one's log. A private session's row at the
  # plane is told first, since the plane's sweep is the one that erases it, and a plane that
  # cannot be told leaves it as it was.
  defp handle("session.lifespan.set", params, context) do
    with {:ok, session_id} <- fetch(params, "session_id"),
         {:ok, lifespan} <- lifespan_of(params["lifespan"], :set),
         {:ok, session} <- lookup(session_id),
         :ok <- lifespan_at_plane(session, lifespan) do
      case Troupe.lifespan_session(session_id, lifespan, subject(context)) do
        :ok ->
          {:ok,
           Map.put(
             lifespan_json(%{session | lifespan: lifespan}),
             "session_id",
             session_id
           )}

        {:error, :not_found} ->
          {:error, Error.new(:not_found, %{session_id: session_id})}

        {:error, reason} ->
          {:error, Error.new(:internal_error, %{reason: inspect(reason)})}
      end
    end
  end

  # A private session is sealed at the plane as well, and erased there first, as one erased
  # from elsewhere is; `state` says whether the plane has destroyed its key yet (Decision
  # 789).
  defp handle("session.erase", params, _context) do
    with {:ok, session_id} <- fetch(params, "session_id") do
      case Troupe.get_session(session_id) do
        %{kind: "private"} = session ->
          erase_private(session)

        _local ->
          # Nobody steers what is gone: an offer ends with the session.
          Remote.withdraw(session_id)
          erase_local(session_id)
      end
    end
  end

  # A private session another device sealed last is that device's until the person claims
  # it here, which a machine whose name changed needs too. Answered once the plane has said:
  # the row as it now stands, and how sealing stands here. A copy the other device sealed
  # past is refused `diverged`, unless the person asked for the plane's copy to be restored
  # over this one first (`restore`), and then `aside` says where this one was kept.
  defp handle("session.claim", params, _context) do
    with {:ok, session_id} <- fetch(params, "session_id"),
         {:ok, session} <- lookup(session_id),
         :ok <- private_session(session) do
      case claim_or_restore(session, params["restore"] == true) do
        {:ok, row, aside} ->
          {sync, _device} = Private.sync(session_id)

          {:ok,
           %{
             "session_id" => session_id,
             "device" => row["device"],
             "epoch" => row["epoch"],
             "sync" => sync,
             "aside" => aside
           }}

        {:error, reason} ->
          {:error, claim_error(session_id, reason)}
      end
    end
  end

  # Marked sensitive by its person, once and for good (#1239): no `false`. The mark is a line
  # of the session's log, which only its running tree writes, so a dormant one is woken for
  # it. A pod's guard refuses it: there a session is marked at its plane, which tells the pod.
  defp handle("session.sensitive.set", params, context) do
    with {:ok, session_id} <- fetch(params, "session_id"),
         :ok <- Sensitive.one_way(params["sensitive"]),
         {:ok, _session} <- lookup(session_id),
         :ok <- activate(session_id, context),
         {:ok, _mark} <- Sensitive.mark_by_hand(session_id, subject(context), name_of(context.principal)) do
      {:ok, session_json(Troupe.get_session(session_id))}
    else
      {:error, :no_session} -> {:error, Error.new(:unavailable, %{reason: "the session is not running"})}
      {:error, _refused} = refused -> refused
    end
  end

  # A person invited by name into a private session sealed here (#765): its key is put in
  # their own slot at the key manager from this machine, which the plane cannot read, and
  # the plane told where. A pod session is invited at the plane, and one on this machine
  # alone is offered instead (`/steer on`).
  defp handle("session.invite", params, _context) do
    with {:ok, session_id} <- fetch(params, "session_id"),
         {:ok, person} <- fetch(params, "person"),
         {:ok, session} <- lookup(session_id),
         :ok <- invitable(session),
         # A sensitive session's sharing rule holds an invitation as it holds an offer.
         :ok <- Sensitive.sharing(session_id) do
      case Invites.invite(session, person, Map.get(params, "role", "observe")) do
        {:ok, invited} -> {:ok, invited}
        {:error, :forbidden} -> {:error, key_not_taken(session_id)}
        {:error, reason} -> {:error, invite_error(session_id, reason)}
      end
    end
  end

  # The invitation taken back, and what follows sealed under a key the person is never
  # given. `rekey_due: true` where the plane has taken it back and the new key is not yet
  # in place; the next link here finishes it.
  defp handle("session.uninvite", params, _context) do
    with {:ok, session_id} <- fetch(params, "session_id"),
         {:ok, person} <- fetch(params, "person"),
         {:ok, session} <- lookup(session_id),
         :ok <- invitable(session) do
      case Invites.uninvite(session, person) do
        {:ok, answer} -> {:ok, answer}
        {:error, reason} -> {:error, invite_error(session_id, reason)}
      end
    end
  end

  defp handle("session.invites", params, _context) do
    with {:ok, session_id} <- fetch(params, "session_id") do
      case Plane.call("session.invites", %{"session_id" => session_id}) do
        {:ok, answer} -> {:ok, answer}
        {:error, reason} -> {:error, invite_error(session_id, reason)}
      end
    end
  end

  # A private session somebody invited this machine's person into, read from the plane's
  # sealed copy with their own keys (#765). Nothing of it is kept here.
  defp handle("session.read_sealed", params, _context) do
    with {:ok, session_id} <- fetch(params, "session_id") do
      after_seq = if is_integer(params["after_seq"]), do: params["after_seq"], else: 0

      case Invites.read(session_id, after_seq: after_seq) do
        {:ok, read} -> {:ok, read}
        {:error, reason} -> {:error, invite_error(session_id, reason)}
      end
    end
  end

  # A second session from this one's conversation as it stands (Decision 812): the child's
  # log is the parent's, resealed after a `session_forked`, and it runs in the parent's
  # workspace under its profile. The parent is not changed or woken. A private session is
  # not forked here: its child would be a copy no plane knows of, sealed nowhere.
  defp handle("session.fork", params, context) do
    with {:ok, session_id} <- fetch(params, "session_id"),
         {:ok, parent} <- lookup(session_id),
         :ok <- forkable(parent) do
      config = [client: context.client] ++ List.wrap(overrides(Map.get(params, "config")))

      case Troupe.fork_session(session_id, config_overrides: config, actor: actor(context)) do
        {:ok, child} ->
          {:ok,
           %{
             "session_id" => child.id,
             "workspace" => parent.workspace,
             "forked_from" => session_id
           }}

        {:error, reason} ->
          {:error,
           Error.new(:invalid_params, %{session_id: session_id, reason: start_error(reason)})}
      end
    end
  end

  # git's refusal is answered as merge and discard answer theirs, `internal_error` with
  # git's words, and a git that did not run in Troupe's own words: never an inspected
  # term.
  defp handle("worktree.remove", params, _context) do
    with {:ok, path} <- fetch(params, "path") do
      case Worktrees.remove(path, Map.get(params, "force", false)) do
        :ok ->
          {:ok, %{"removed" => true}}

        {:error, :dirty} ->
          {:error, Error.new(:conflict, %{reason: "worktree has local changes"})}

        {:error, :not_found} ->
          worktree_error(:not_found)

        {:error, {:git, _output} = refused} ->
          worktree_error(refused)

        {:error, reason} ->
          {:error, Error.new(:internal_error, %{reason: Troupe.Git.explain(reason)})}
      end
    end
  end

  # A branch's work lands on the checkout it came from, or is thrown away. Either is
  # refused while the branch's agent is still working — the tree would move under it.
  defp handle("worktree.merge", params, _context) do
    with {:ok, workspace} <- fetch(params, "workspace"),
         {:ok, path} <- fetch(params, "path") do
      case Worktrees.merge(workspace, path, message: Map.get(params, "message")) do
        {:ok, result} ->
          {:ok, Map.put(result, "merged", true)}

        {:error, {:conflicts, output}} ->
          {:error, Error.new(:conflict, %{reason: "merge conflicts", output: output})}

        {:error, {:local_changes, output}} ->
          {:error,
           Error.new(:conflict, %{reason: "local changes in the checkout", output: output})}

        {:error, reason} ->
          worktree_error(reason)
      end
    end
  end

  defp handle("worktree.discard", params, _context) do
    with {:ok, workspace} <- fetch(params, "workspace"),
         {:ok, path} <- fetch(params, "path") do
      case Worktrees.discard(workspace, path) do
        {:ok, result} -> {:ok, Map.put(result, "discarded", true)}
        {:error, reason} -> worktree_error(reason)
      end
    end
  end

  defp handle("watch.set", params, _context) do
    with {:ok, workspace} <- fetch(params, "workspace") do
      enabled = Map.get(params, "enabled", true)

      case Troupe.set_watch(workspace, enabled, Map.get(params, "session_id")) do
        {:ok, backend} ->
          {:ok, %{"enabled" => enabled, "backend" => to_string(backend)}}

        {:error, :already_watching} ->
          {:error, Error.new(:conflict, %{reason: "watch is exclusive per workspace"})}

        {:error, :not_local} ->
          {:error, Error.new(:forbidden, %{reason: "watch mode runs where the files are"})}

        {:error, reason} ->
          {:error, Error.new(:invalid_params, %{reason: inspect(reason)})}
      end
    end
  end

  # What a status line shows, and what the next `/watch` toggles (Decision 844): the
  # session that watches the workspace, if one does, and with which backend.
  defp handle("watch.get", params, _context) do
    with {:ok, workspace} <- fetch(params, "workspace") do
      state = Troupe.watch_state(workspace)

      {:ok,
       %{
         "enabled" => state.enabled,
         "backend" => to_string(state.backend),
         "session_id" => state.session_id
       }}
    end
  end

  # -- identity ---------------------------------------------------------------

  # With the plane's refusal of this daemon's version, when there is one: the sentence a
  # client shows, saying what to run (Decision 868).
  #
  # And the key the plane linked to signs with, as this machine pinned it (#657), with the
  # key it offers instead where it has changed, for a client to show its fingerprint and
  # ask its person to accept it.
  # The person's own memory document, as the plane has it now (`Memory.own/0`), and their
  # save of it or an entry (`Memory.put_own/1`), sent with this daemon's sign-in and read by
  # the sessions running here from their next turn. Signed out, a sentence.
  # `blame: true` adds who wrote each line and from which session (`lines`).
  defp handle("me.memory", params, _context),
    do: own_memory(Memory.own(blame: params["blame"] == true))

  # Where this machine's copy stands against the plane, and what each session here read at
  # its last turn (`Memory.status/1`). Signed out, or asked by a client in Local only, it
  # still says what the copy holds, and why the plane was not asked.
  defp handle("me.memory.status", _params, context),
    do: {:ok, Memory.status(ask: not context.local_only)}

  defp handle("me.memory.put", params, _context) do
    case params do
      %{"append" => entry} when is_binary(entry) ->
        own_memory(Memory.put_own(Map.take(params, ["append", "topic"])))

      %{"text" => text, "version" => v} when is_binary(text) and is_integer(v) ->
        own_memory(Memory.put_own(params))

      %{"entries" => entries, "version" => v} when is_list(entries) and is_integer(v) ->
        own_memory(Memory.put_own(params))

      _ ->
        {:error,
         Error.new(:invalid_params, %{
           reason: "me.memory.put takes text or entries and version, or append"
         })}
    end
  end

  # What a new session of the person's in a team reads (`Memory.in_effect/1`), and the levels
  # of the organisation's memory they administer (`Memory.admin/2`), the plane's as them.
  defp handle("memory.in_effect", params, _context),
    do: forwarded("memory.in_effect", Memory.in_effect(params))

  # What a profile gives a session of the person's, the plane's `profile.get` as them, with
  # where the plane is. Signed out, a sentence; the plane's refusal, its own.
  defp handle("profile.get", params, _context),
    do: forwarded("profile.get", plane_answer("profile.get", Map.take(params, ~w(name team))))

  defp handle("admin.memory." <> _ = method, params, _context)
       when method in ["admin.memory.get", "admin.memory.preview", "admin.memory.put"],
       do: forwarded(method, Memory.admin(method, params))

  # An artifact published as the person (`Artifacts.put/1`), for a client's "Publish…": the
  # plane's answer with `plane_url`. Signed out, a sentence; the plane's refusal, its own.
  defp handle("artifact.publish", params, _context) do
    case Artifacts.put(params) do
      {:ok, artifact} ->
        {:ok, artifact}

      {:error, :signed_out} ->
        {:error,
         Error.new(:unavailable, %{
           reason:
             "this computer's daemon is not signed in to a Troupe plane, so there is nowhere to " <>
               "publish it; troupe login signs it in, or send the file itself"
         })}

      # A sensitive session's rule refuses it (#1239): the gate's sentence.
      {:error, {:sensitive, sentence}} ->
        {:error, Error.new(:forbidden, %{reason: sentence, sensitive: true})}

      # What this machine could not read or send of it is the client's to fix.
      {:error, reason} when is_binary(reason) ->
        {:error, Error.new(:invalid_params, %{reason: reason})}

      # The plane's refusal keeps its code and its data: a team the person is not in is
      # `forbidden`, with the teams they are in.
      {:error, _refused} = error ->
        forwarded("artifact.publish", error)
    end
  end

  # The person's own artifacts on the plane, for a client's "Publish a new version of…",
  # with where the console's gallery is. Signed out, a sentence.
  defp handle("artifact.list", params, _context) do
    case Artifacts.list(params) do
      {:ok, answer} ->
        {:ok, answer}

      {:error, :signed_out} ->
        {:error,
         Error.new(:unavailable, %{
           reason:
             "this computer's daemon is not signed in to a Troupe plane; troupe login signs it in"
         })}

      {:error, _refused} = error ->
        forwarded("artifact.list", error)
    end
  end

  # The desktop app's viewer, each the plane's method of the same name (`Artifacts.forward/2`):
  # its answer with `plane_url`, its refusal with the plane's own code. Signed out, a sentence.
  defp handle(method, params, _context) when method in @forwarded_artifacts,
    do: forwarded(method, Artifacts.forward(method, params))

  # One kept at the top of the person's own gallery, or let go, forwarded as those are.
  defp handle("artifact.keep", params, _context),
    do: forwarded("artifact.keep", Artifacts.forward("artifact.keep", params))

  # The person's own memory's history and a rollback, for the desktop app's Memory view.
  defp handle("me.memory.history", params, _context),
    do: forwarded("me.memory.history", Memory.history(params))

  defp handle("me.memory.rollback", params, _context),
    do: forwarded("me.memory.rollback", Memory.rollback_own(params))

  defp handle("identity.get", _params, _context) do
    identity =
      Identity.get()
      |> Identity.to_json()
      |> put_plane_key(Plane.url())

    case Plane.refusal() do
      nil -> {:ok, identity}
      sentence -> {:ok, Map.put(identity, "update_required", sentence)}
    end
  end

  # The person accepting the plane's new signing key, by the fingerprint they were shown,
  # which must be the key the plane serves now (#657). Then the organisation's document is
  # fetched again, which the old key's pin refused.
  defp handle("identity.accept_plane_key", params, _context) do
    with {:ok, fingerprint} <- fetch(params, "fingerprint"),
         {:ok, url} <- linked_plane(params["plane_url"]),
         {:ok, served} <- served_key(url),
         {:ok, _fingerprint} <- accepted(PlaneKeys.accept(url, fingerprint, served: served)) do
      Task.start(fn ->
        refresh_organisation()
        refresh_memory()
      end)

      {:ok, put_plane_key(%{}, url)}
    end
  end

  defp handle("identity.link", params, context) do
    with {:ok, subject} <- fetch(params, "subject") do
      linked = Plane.subject()

      case Identity.link(Map.put(params, "subject", subject)) do
        {:ok, identity} ->
          linked_over(linked, subject)

          # `plane_token`, if the client sent one, goes to the process that holds it
          # and nowhere near the file: `identity.json` records a label, and a token is
          # not a label. A client that sends none links the name alone, which is what a
          # daemon with only local sessions needs.
          :ok = Plane.link(Map.put(params, "subject", subject))
          erasures(params)
          remote_link(linked, subject, params)

          # The connection that linked is relabelled where it stands; everything else
          # reads the file at its next handshake.
          send(context.connection, {:principal_changed, Identity.principal(subject)})
          {:ok, Identity.to_json(identity)}

        {:error, :invalid_subject} ->
          {:error, Error.new(:invalid_params, %{reason: "subject must be a non-empty string"})}
      end
    end
  end

  # The token goes with the link, and the sealing with the token, as at a sign-out (issue
  # #386): a sealer left running would seal with the token of whoever links next.
  defp handle("identity.unlink", _params, context) do
    Identity.unlink()
    :ok = Plane.unlink()
    Private.suspend()
    Remote.unlinked()
    _dropped = Memory.forget(nil)
    user = System.get_env("USER") || System.get_env("USERNAME") || "local"
    send(context.connection, {:principal_changed, Identity.principal(user)})
    {:ok, Identity.to_json(nil)}
  end

  # The person signed out at a client (issue #381). The token goes, if it is for that plane
  # and that person, and the sealing it was for stops until a client links with one again;
  # the label stays, so that link is the same one and carries each session on. So does the
  # daemon's own sign-in for steering, which outlives a client's token but not the person
  # signing out: released at the plane, out of the credential store, the relay closed. A
  # token for somebody else, or for another plane, is not this client's to take back. The
  # copy of that plane's memory goes whether or not a token was held (a daemon restarted
  # since the sign-in holds none): the organisation's words are for its signed-in members,
  # and the sessions here read none of them from their next turn. The key pinned for it stays.
  defp handle("identity.sign_out", params, _context) do
    with {:ok, plane_url} <- fetch(params, "plane_url") do
      signed_out = Plane.sign_out(plane_url, params["subject"])
      _dropped = Memory.forget(plane_url)
      if signed_out, do: Private.suspend()
      steering = Remote.signed_out(plane_url, params["subject"])
      {:ok, %{"signed_out" => signed_out or steering}}
    end
  end

  # -- steering from another device -----------------------------------------------
  #
  # A laptop's session offered to the plane, so its person and those they share it with
  # can steer it from another device (#58). The daemon's own; a connection relayed by the
  # plane has no `admin` and cannot reach these. The answer is what the session's listing
  # then says of it (`remote`).

  # A private session needs `consent: "private"`, its person's yes to its passing through
  # the plane unsealed while it is offered; without it the refusal says so in the words the
  # client asks with.
  defp handle("remote.offer", params, context) do
    with {:ok, session_id} <- fetch(params, "session_id"),
         # Offered, it is read and steered beyond the people who read it now (#1239).
         :ok <- Sensitive.sharing(session_id),
         {:ok, remote} <-
           Remote.offer(session_id, Map.get(params, "share"), subject(context), params["consent"]) do
      {:ok, %{"session_id" => session_id, "remote" => remote}}
    end
  end

  defp handle("remote.withdraw", params, _context) do
    with {:ok, session_id} <- fetch(params, "session_id") do
      :ok = Remote.withdraw(session_id)
      {:ok, %{"session_id" => session_id, "remote" => nil}}
    end
  end

  # -- model settings -----------------------------------------------------------
  #
  # The daemon's alone. A pod's provider is its profile's business and a pod has no user
  # file to edit, so on a worker these do not exist rather than answer about a file
  # nobody reads. But for one session's own configuration, what is in force in it, which
  # a pod's session has as a laptop's does.

  # Someone who may only watch the session is not shown what it runs on: the provider's
  # address and the state directory read as set by the profile (`Explain.withhold/2`).
  defp handle("config.get", %{"session_id" => id} = params, context) when is_binary(id),
    do: session_settings(params, withhold: :control not in context.scopes)

  defp handle("config." <> _ = method, params, _context) do
    if Process.whereis(Troupe.Gateway.Daemon),
      do: model_settings(method, params),
      else: {:error, Error.new(:method_not_found, %{method: method})}
  end

  # The person's own MCP servers and skills (Decision 700): the daemon's alone, for the
  # same reason as the settings. `mcp.status`, which a pod answers too, is above.
  defp handle("mcp." <> _ = method, params, context), do: local_sources(method, params, context)
  defp handle("skills." <> _ = method, params, context), do: local_sources(method, params, context)

  # A first run's questions (Decision 705): the daemon's alone, since they write the
  # settings file and start a session on this machine. An answer that wrote the settings
  # is announced to every client as a `config.set` is (#57).
  defp handle("setup." <> _ = method, params, context) do
    cond do
      Process.whereis(Troupe.Gateway.Daemon) == nil ->
        {:error, Error.new(:method_not_found, %{method: method})}

      method == "setup.answer" ->
        announcing("user", nil, fn -> setup(method, params, context) end)

      true ->
        setup(method, params, context)
    end
  end

  # Onboarding, then the brief, at a session's start (Decision 835): the daemon's alone, as
  # the settings are, since what it writes is the person's machine's. On a machine a worker
  # runs on the plan says the pod's sentence and the rest refuse with it.
  defp handle("onboard." <> _ = method, params, _context) do
    with true <- Process.whereis(Troupe.Gateway.Daemon) != nil,
         {:ok, workspace} <- fetch(params, "workspace"),
         workspace = Path.expand(workspace),
         {:ok, config} <- workspace_config(workspace) do
      onboard(method, params, workspace, config)
    else
      false -> {:error, Error.new(:method_not_found, %{method: method})}
      {:error, _error} = error -> error
    end
  end

  # `troupe update` replaces the daemon's release only once it has stopped, and it stops
  # only between turns (Decision 865): while a session has a turn at work the answer says
  # which, and the client asks again. A daemon a TUI runs inside itself is that TUI's and
  # says so; a worker has none to stop.
  defp handle("daemon.stop" = method, _params, _context) do
    cond do
      Process.whereis(Troupe.Gateway.Daemon) == nil ->
        {:error, Error.new(:method_not_found, %{method: method})}

      not Idle.stoppable?() ->
        {:ok, %{"stopping" => false, "reason" => "embedded"}}

      (at_work = Index.at_work()) != [] ->
        {:ok,
         %{
           "stopping" => false,
           "reason" => "at_work",
           "at_work" => Enum.map(at_work, &at_work_row/1)
         }}

      true ->
        {:ok, %{"stopping" => Idle.stop_on_request() == :ok}}
    end
  end

  defp handle(method, _params, _context) do
    {:error, Error.new(:method_not_found, %{method: method})}
  end

  defp at_work_row(session_id) do
    case Index.get(session_id) do
      %{workspace: workspace} -> %{"id" => session_id, "workspace" => workspace}
      _gone -> %{"id" => session_id, "workspace" => nil}
    end
  end

  defp onboard("onboard.plan", _params, workspace, config),
    do: {:ok, Onboarding.plan(workspace, config: config)}

  defp onboard(method, params, workspace, config) do
    with {:ok, selection} <- onboard_selection(params) do
      answer =
        case method do
          "onboard.apply" -> Onboarding.accept(workspace, selection, config: config)
          "onboard.decline" -> Onboarding.decline(workspace, selection, config: config)
          _other -> :unknown
        end

      case answer do
        {:ok, result} -> {:ok, result}
        {:error, reason} -> {:error, Error.new(:invalid_params, %{reason: reason})}
        :unknown -> {:error, Error.new(:method_not_found, %{method: method})}
      end
    end
  end

  # `ids`, the items to act on, or `all: true`; one of the two.
  defp onboard_selection(%{"all" => true}), do: {:ok, :all}

  defp onboard_selection(%{"ids" => ids}) when is_list(ids) and ids != [] do
    if Enum.all?(ids, &(is_binary(&1) and &1 != "")),
      do: {:ok, ids},
      else: {:error, Error.new(:invalid_params, %{field: "ids", reason: "a list of item ids"})}
  end

  defp onboard_selection(_params),
    do:
      {:error,
       Error.new(:invalid_params, %{
         field: "ids",
         reason: "name the items by id, or pass all: true"
       })}

  defp local_sources(method, params, context) do
    if Process.whereis(Troupe.Gateway.Daemon),
      do: LocalSources.call(method, params, context.connection),
      else: {:error, Error.new(:method_not_found, %{method: method})}
  end

  # `config.get` is the model panel's fields, as before, and every key with where it came
  # from (#57); `config.set` and `config.import` answer the same after the write.
  #
  # With a `session_id`, the session's own: what was resolved as it started, which is
  # what is in force in it, each value and rule with where it came from. That is the one
  # a session's own token may ask a pod for; `explain` adds what `troupe config --explain`
  # prints for it (`text`) or its JSON (`json`), for `key` when one is named.
  defp session_settings(%{"session_id" => session_id} = params, opts) do
    with {:ok, explain} <- explain_param(params),
         %{} = described <- Settings.describe_session(session_id, opts) do
      {:ok, Map.merge(described, explained(session_id, explain, params["key"], opts))}
    else
      {:error, _} = error ->
        error

      nil ->
        {:error,
         Error.new(:not_found, %{
           session_id: session_id,
           reason: "the session is not running here"
         })}
    end
  end

  defp model_settings("config.get", params) do
    {:ok, settings(ModelSettings.describe(workspace_param(params)), workspace_param(params))}
  end

  defp model_settings("config.models", params) do
    settings_result(ModelSettings.discover(params))
  end

  # One key by name, into the scope the client names.
  defp model_settings("config.set", params)
       when is_map_key(params, "key") or is_map_key(params, "path") do
    workspace = workspace_param(params)
    scope = Map.get(params, "scope") || "user"
    key = params["key"] || params["path"]

    answer =
      announcing(scope, workspace, fn ->
        with {:ok, written} <- Settings.set(key, params["value"], scope, workspace) do
          {:ok,
           workspace
           |> ModelSettings.describe()
           |> settings(workspace)
           |> Map.put("written", written)}
        end
      end)

    settings_result(answer)
  end

  defp model_settings("config.set", params) do
    workspace = workspace_param(params)
    written = announcing("user", nil, fn -> ModelSettings.write(params, workspace) end)
    settings_result(written, workspace)
  end

  defp model_settings("config.import", %{"from" => "opencode"} = params) do
    workspace = workspace_param(params)
    imported = announcing("user", nil, fn -> ModelSettings.import_opencode(workspace) end)
    settings_result(imported, workspace)
  end

  defp model_settings("config.import", %{"from" => from}) do
    settings_result({:error, "config.import copies from opencode, not #{inspect(from)}"})
  end

  # A plane's `me.client_defaults` answer, which a client signed in to the plane fetched
  # (`troupe config pull`), kept as this machine's copy of the organisation's document
  # by the writer the daemon's own refresh uses (Decision 869). The answer is what was
  # kept, and which of the keys it sets this machine's own files set over it.
  defp model_settings("config.organisation", params) do
    with {:ok, plane_url} <- fetch(params, "plane_url"),
         {:ok, kept} <- settings_result(keep_document(plane_url, params["document"])) do
      {:ok, Map.put(kept, "shadowed", Org.shadowed(workspace_param(params)))}
    end
  end

  # A plane's `me.memory` answer, which a client signed in to the plane fetched beside the
  # organisation's document (`troupe config pull`), kept by the writer the daemon's own
  # refresh uses (`Troupe.Gateway.Memory`): checked against the pinned key, announced, and
  # given to the sessions running here for their next turn.
  defp model_settings("config.memory", params) do
    with {:ok, plane_url} <- fetch(params, "plane_url") do
      case Memory.keep(plane_url, params["document"]) do
        {:ok, kept} -> {:ok, kept}
        {:error, reason} -> settings_result({:error, format_reason(reason)})
      end
    end
  end

  defp keep_document(plane_url, document) when is_map(document),
    do: keep_organisation(plane_url, document)

  defp keep_document(_plane_url, _other),
    do: {:error, "document must be the plane's me.client_defaults answer, an object"}

  # One writer for both ways a plane's document arrives and the poll that asks for it again
  # (`Policy`): kept as the plane signed it, every client told which keys changed, and every
  # session running here given them for its next turn.
  defp keep_organisation(plane_url, document), do: Policy.keep_organisation(plane_url, document)

  defp put_plane_key(json, url) when is_binary(url) do
    case PlaneKeys.pinned(url) do
      nil -> json
      held -> Map.put(json, "plane_key", Map.put(held, "plane_url", PlaneKeys.plane(url)))
    end
  end

  defp put_plane_key(json, _url), do: json

  defp linked_plane(url) when is_binary(url) and url != "", do: {:ok, url}

  defp linked_plane(_url) do
    case Plane.url() do
      nil -> {:error, Error.new(:invalid_params, %{reason: "this daemon is linked to no plane"})}
      url -> {:ok, url}
    end
  end

  defp served_key(url) do
    case PlaneKeys.fetch(url) do
      {:ok, served} ->
        {:ok, served}

      :unsigned ->
        {:error, Error.new(:invalid_params, %{reason: "#{url} signs nothing: no key to accept"})}

      {:error, why} ->
        {:error, Error.new(:unavailable, %{reason: why})}
    end
  end

  defp accepted({:ok, fingerprint}), do: {:ok, fingerprint}
  defp accepted({:error, why}), do: {:error, Error.new(:invalid_params, %{reason: why})}

  defp settings_result({:ok, result}), do: {:ok, result}

  defp settings_result({:error, reason}),
    do: {:error, Error.new(:invalid_params, %{reason: reason})}

  defp settings_result({:ok, result}, workspace), do: {:ok, settings(result, workspace)}
  defp settings_result(error, _workspace), do: settings_result(error)

  defp settings(model_settings, workspace),
    do: Map.merge(model_settings, Settings.describe(workspace))

  defp explain_param(%{"explain" => explain}) when explain in ["text", "json"], do: {:ok, explain}
  defp explain_param(%{"explain" => nil}), do: {:ok, nil}

  defp explain_param(%{"explain" => _other}),
    do: {:error, Error.new(:invalid_params, %{field: "explain", reason: "text or json"})}

  defp explain_param(_params), do: {:ok, nil}

  defp explained(_session_id, nil, _key, _opts), do: %{}

  defp explained(session_id, form, key, opts) do
    {output, status} = Explain.explain_session(session_id, key, [json: form == "json"] ++ opts)
    explanation = if form == "json" and status == 0, do: Jason.decode!(output), else: output
    %{"explain" => explanation, "explain_status" => status}
  end

  # Every client attached hears that a file the daemon writes has changed, and which of
  # its keys did, so one client shows what another set (#57). The file is read before
  # and after the write: a save that changed nothing says nothing, and a write that
  # failed changed nothing. The writer hears it too, like everybody else.
  defp announcing(scope, workspace, write) do
    case Settings.file(scope, workspace) do
      {:ok, path} ->
        before = Settings.read(path)
        result = write.()
        if match?({:ok, _answer}, result), do: announce(scope, workspace, path, before)
        result

      {:error, _no_file} ->
        write.()
    end
  end

  defp announce(scope, workspace, path, before) do
    case Settings.changed(before, Settings.read(path)) do
      [] ->
        :ok

      keys ->
        changed = %{"scope" => scope, "path" => Troupe.Paths.display(path), "keys" => keys}
        changed = if scope == "user", do: changed, else: Map.put(changed, "workspace", workspace)
        Connections.broadcast("config.changed", changed)
    end
  end

  defp setup("setup.get", _params, _context), do: {:ok, Setup.get()}

  # The last step starts the first session as `session.create` would, under the caller,
  # and reports it beside the finished flow; a session that could not start is said so
  # rather than undoing a first run that is otherwise done.
  defp setup("setup.answer", params, context) do
    with {:ok, step} <- fetch(params, "step"),
         {:ok, answer} <- answer_object(Map.get(params, "answer")) do
      case Setup.answer(step, answer, subject: context.principal["subject"]) do
        {:ok, %{step: "done", session: %{} = wanted} = flow} ->
          {:ok,
           flow
           |> Troupe.Setup.report()
           |> Map.put("session", first_session(wanted, params, context))}

        {:ok, flow} ->
          {:ok, Troupe.Setup.report(flow)}

        {:error, reason} ->
          {:error, Error.new(:invalid_params, %{reason: reason})}
      end
    end
  end

  defp answer_object(nil), do: {:ok, %{}}
  defp answer_object(answer) when is_map(answer), do: {:ok, answer}

  defp answer_object(_other),
    do: {:error, Error.new(:invalid_params, %{reason: "answer must be an object"})}

  # The first session's command id is named after the answer's; an answer sent without one
  # still makes its session.
  defp first_session(wanted, params, context) do
    create = %{
      "command_id" => "#{params["command_id"] || "setup"}:session",
      "workspace" => wanted["workspace"],
      "prompt" => wanted["prompt"],
      "worktree" => "never"
    }

    case handle("session.create", create, context) do
      {:ok, created} ->
        Map.merge(wanted, created)

      {:error, %Error{data: data}} ->
        Map.put(wanted, "error", to_string(data[:reason] || data["reason"] || "refused"))
    end
  end

  defp workspace_param(%{"workspace" => workspace}) when is_binary(workspace) and workspace != "",
    do: Path.expand(workspace)

  defp workspace_param(_params), do: nil

  defp maybe_private(opts, false), do: opts
  defp maybe_private(opts, true), do: [{:kind, :private} | opts]

  # A private session seals to the cluster; a local one does not. Failure here is not
  # failure of the session: the log is already durable on this disk, and the thing that
  # could not be reached is asked again the next time somebody signs in.
  defp start_sealing(session_id, workspace) do
    case Private.start(session_id, workspace: workspace) do
      {:ok, _sealer, _context} ->
        true

      {:error, reason} ->
        Logger.info("troupe: #{session_id} is local for now: #{inspect(reason)}")
        false
    end
  end

  # A link that carries a plane token is this daemon connecting to its plane, and the
  # moment it is told what of its person's was erased while it was away (Decision 756),
  # then carries on sealing what it could not seal without a token: a restart leaves it
  # none, and a session made while nobody had linked was never registered (Decision 764).
  # Not waited for: the link answers now, and a plane that cannot be reached is asked again
  # at the next one, which a client makes whenever its token is renewed.
  # First the plane's word on this daemon's version (Decision 868): one it refuses seals
  # nothing and asks nothing more of it until the next link, and says why in its log and in
  # `identity.get`. A plane that could not be asked is not a refusal.
  # Then the organisation's document (Decision 869), kept for every later session: a client
  # links whenever it connects, so this is at sign-in and at the first connection after a
  # restart. A plane that does not answer leaves the copy as it was.
  # Before the document, the key it is signed with (#657): pinned where this machine has
  # none for the plane, and a changed one kept as offered and logged, for a person to accept.
  defp erasures(%{"plane_token" => token}) when is_binary(token) and token != "" do
    Task.start(fn ->
      case Plane.handshake() do
        {:error, {:update_required, _sentence}} ->
          :ok

        _served_or_unknown ->
          see_plane_key()
          refresh_organisation()
          refresh_memory()
          Private.apply_erasures()
          Private.resume()
      end
    end)
  end

  defp erasures(_params), do: :ok

  defp see_plane_key do
    with url when is_binary(url) <- Plane.url(),
         {:ok, served} <- PlaneKeys.fetch(url),
         {:ok, seen} <- PlaneKeys.see(url, served) do
      case seen do
        {:pinned, fingerprint} ->
          Logger.info("troupe-daemon: #{PlaneKeys.plane(url)} signs with #{fingerprint}; pinned")

        {:same, _fingerprint} ->
          :ok

        {:changed, pinned, offered} ->
          Logger.warning(
            "troupe-daemon: #{PlaneKeys.plane(url)} now signs with the key #{offered}, " <>
              "not #{pinned}, the one this machine pinned: nothing it signs is taken " <>
              "until you accept the new key (troupe plane-key accept #{offered}, " <>
              "or in the desktop app)"
          )
      end
    else
      :unsigned -> :ok
      nil -> :ok
      {:error, why} -> Logger.info("troupe-daemon: the plane's key was not checked: #{why}")
    end
  end

  defp refresh_organisation, do: Policy.refresh_organisation()

  # The organisation's memory documents the person's sessions read (#55): the
  # organisation's and their teams', from `me.memory`, kept as the plane signed them, as the
  # organisation's document is, and given to the sessions running here for their next turn
  # where they changed (`Troupe.Gateway.Memory`, which also asks every few minutes while a
  # token is held). A plane from before them has no `me.memory`, and the copy stays as it
  # was; so does one the pin refuses.
  defp refresh_memory do
    case Memory.refresh() do
      {:error, reason} ->
        Logger.info(
          "troupe-daemon: the organisation's memory was not refreshed: #{format_reason(reason)}"
        )

      _kept_or_nothing ->
        :ok
    end
  end

  defp own_memory({:ok, answer}), do: {:ok, answer}

  defp own_memory({:error, :signed_out}) do
    {:error,
     Error.new(:unavailable, %{
       reason:
         "this computer's daemon is not signed in to a Troupe plane, so there is no memory of " <>
           "yours to read or change; troupe login signs it in"
     })}
  end

  defp own_memory({:error, {:rpc, %{"message" => "conflict", "data" => data}}}),
    do: {:error, Error.new(:conflict, %{reason: data["reason"], version: data["version"]})}

  # The plane's own data stays beside the sentence (a `missing` field names what the plane
  # did not find), so a client can tell a plane from before entries, which reads `text` alone,
  # from one refusing the document, and send the text instead.
  defp own_memory({:error, {:rpc, %{"data" => %{} = data}} = reason}),
    do: {:error, Error.new(:invalid_params, Map.put(data, "reason", Memory.sentence(reason)))}

  defp own_memory({:error, reason}),
    do: {:error, Error.new(:invalid_params, %{reason: Memory.sentence(reason)})}

  defp plane_answer(method, params) do
    with url when is_binary(url) <- Plane.url(),
         true <- Plane.linked?(),
         {:ok, answer} <- Plane.call(method, params) do
      {:ok, Map.put(answer, "plane_url", url)}
    else
      {:error, :unlinked} -> {:error, :signed_out}
      {:error, reason} -> {:error, reason}
      _signed_out -> {:error, :signed_out}
    end
  end

  # A method the daemon sends on to the plane as the person: the plane's answer, or its
  # refusal under the plane's own code and data (`not_found`, `forbidden`, `conflict` with
  # the version in force), so a client tells them apart as it would at the plane. Signed
  # out, a sentence; a plane from before the method, or one not reached, `unavailable`.
  defp forwarded(_method, {:ok, answer}), do: {:ok, answer}

  defp forwarded(_method, {:error, :signed_out}) do
    {:error,
     Error.new(:unavailable, %{
       reason:
         "this computer's daemon is not signed in to a Troupe plane; troupe login signs it in"
     })}
  end

  defp forwarded(method, {:error, {:rpc, %{"code" => -32_601}}}),
    do:
      {:error,
       Error.new(:unavailable, %{reason: "the plane has no #{method}; it is from before it"})}

  defp forwarded(method, {:error, {:rpc, %{"code" => code} = refusal}}) when is_integer(code) do
    case Error.token(code) do
      :unknown ->
        forwarded(method, {:error, Memory.sentence({:rpc, refusal})})

      token ->
        {:error, Error.new(token, refusal["data"] || %{reason: Memory.sentence({:rpc, refusal})})}
    end
  end

  defp forwarded(_method, {:error, reason}),
    do: {:error, Error.new(:unavailable, %{reason: Memory.sentence(reason)})}

  defp format_reason(reason) when is_binary(reason), do: reason
  defp format_reason(reason), do: inspect(reason)

  # Somebody else linking over the person before stops that person's sealing first, as an
  # unlink would: a sealer seals with whatever token the daemon holds, and the one this link
  # brings is not theirs (issue #386). The same person again, as at every renewal, stops
  # nothing.
  defp linked_over(nil, _subject), do: :ok
  defp linked_over(subject, subject), do: :ok
  defp linked_over(_before, _subject), do: Private.suspend()

  # -- helpers ----------------------------------------------------------------

  # A client cannot see this machine's filesystem, so "it did not work" is useless to
  # it — say which of the things it asked for was impossible.
  # A workflow is a plan the one orchestrator starts from: the named step list rendered
  # around the prompt. Loaded from the workspace a client named, not the worktree the
  # session may get, since that is where `.troupe/workflows/` lives.
  defp workflow_of(params, workspace) do
    case Map.get(params, "workflow") do
      name when is_binary(name) and name != "" ->
        steps = workspace |> Path.expand() |> Workflow.load(name)

        {Workflow.agent(Map.get(params, "profile")),
         Workflow.plan(steps, Map.get(params, "prompt") || "")}

      _ ->
        {Map.get(params, "profile"), Map.get(params, "prompt")}
    end
  end

  # A function agent is the harness's to start for one job, as a branch of the session it
  # serves (`/ask`, the librarian): a session of its own, which a person would then carry
  # on with, is refused, saying what it is for. Named as a branch's agent it starts.
  defp session_agent(nil, _parent, _path), do: nil
  defp session_agent(_name, parent, _path) when is_binary(parent), do: nil

  defp session_agent(name, nil, path) do
    case path |> Path.expand() |> Definitions.load() |> Definitions.fetch(name) do
      {:ok, %Definition{mode: :function} = definition} ->
        {:error, {:function_agent, Definition.function_refusal(definition)}}

      _other ->
        nil
    end
  end

  # A branch names the session it forks from; the daemon must know that session, or the
  # link would point at nothing the moment anybody read it back.
  defp parent_of(params) do
    case Map.get(params, "parent") do
      nil ->
        {:ok, nil}

      parent when is_binary(parent) ->
        if Troupe.get_session(parent),
          do: {:ok, parent},
          else:
            {:error, Error.new(:invalid_params, %{field: "parent", reason: "no such session"})}

      _other ->
        {:error, Error.new(:invalid_params, %{field: "parent", reason: "must be a session id"})}
    end
  end

  # Where a new session works: the workspace, a fresh worktree, or the one `worktree_name`
  # names (TUI Decision 42, Decision 843). A worktree git would not make is answered as an
  # error the connection can send, not handed back raw.
  defp where(workspace, params) do
    case Worktrees.resolve(
           workspace,
           Map.get(params, "worktree", "auto"),
           Map.get(params, "worktree_name")
         ) do
      {:ok, resolved} ->
        {:ok, resolved}

      {:error, {:bad_name, _name}} ->
        {:error,
         Error.new(:invalid_params, %{
           field: "worktree_name",
           reason:
             "one path segment of letters, digits, '.', '_' and '-', not starting with '.' or '-'"
         })}

      {:error, reason} ->
        worktree_error(reason)
    end
  end

  defp worktree_error({:busy, session_id}),
    do: {:error, Error.new(:conflict, %{reason: "session #{session_id} is still working there"})}

  defp worktree_error({:worktree_failed, output}),
    do: {:error, Error.new(:internal_error, %{reason: output})}

  # A worktree named in a workspace that belongs to no repository.
  defp worktree_error({:no_repository, :ignored}) do
    {:error,
     Error.new(:invalid_params, %{
       field: "workspace",
       reason:
         "its repository ignores this folder, so it is a workspace of its own, with no " <>
           "worktrees of that repository"
     })}
  end

  defp worktree_error({:no_repository, _none}) do
    {:error,
     Error.new(:invalid_params, %{
       field: "workspace",
       reason: "this folder is in no git repository, so it has no worktrees"
     })}
  end

  defp worktree_error(:not_found),
    do: {:error, Error.new(:not_found, %{kind: "worktree"})}

  defp worktree_error(:not_a_worktree),
    do: {:error, Error.new(:invalid_params, %{field: "path", reason: "not a worktree"})}

  defp worktree_error({:git, output}),
    do: {:error, Error.new(:internal_error, %{reason: output})}

  defp worktree_error(reason),
    do: {:error, Error.new(:invalid_params, %{reason: inspect(reason)})}

  # Why a session was not created, as `session.create` says it: which of the things the
  # client asked for was impossible.
  defp not_created({:function_agent, sentence}),
    do: Error.new(:invalid_params, %{field: "profile", reason: sentence})

  defp not_created({kind, _name} = reason) when kind in [:unknown_agent, :not_on_profile],
    do: Error.new(:invalid_params, %{field: "profile", reason: start_error(reason)})

  defp not_created(reason),
    do: Error.new(:invalid_params, %{field: "workspace", reason: start_error(reason)})

  defp start_error({:not_a_directory, path}), do: "#{path} is not a directory"
  defp start_error({:unknown_agent, name}), do: "there is no agent named #{name} here"

  defp start_error({:not_on_profile, name}),
    do: "#{name} is not on this profile: its agents rule takes it away"

  # Names the file, the key and the fix, which is all a person needs to act on it.
  defp start_error(%Troupe.Config.Error{} = error), do: Exception.message(error)
  # Naming the alternatives, because the name people reach for is the gateway they talk
  # to — `litellm`, `vllm` — and every one of those is `openai` plus a `base_url`.
  defp start_error({:unknown_provider, name}) do
    "config sets provider #{inspect(to_string(name))}; it must be one of " <>
      Enum.map_join(Provider.known(), ", ", &to_string/1) <>
      " — an OpenAI-compatible gateway is `provider: openai` with a `base_url`"
  end

  defp start_error(other), do: inspect(other)

  # Running or dormant: the mark is kept beside the session's log.
  # Named beside its log before the answer, so the listing a client asks for next already
  # has it.
  defp named(_session_id, nil), do: :ok
  defp named(session_id, title), do: Troupe.title_session(session_id, title)

  # How long a new session lasts, its mark beside the log; `session_created` said it too.
  defp lasting(_session_id, "normal"), do: :ok

  defp lasting(session_id, lifespan) do
    _ = Lasting.put(session_id, lifespan)
    Index.update(session_id, %{lifespan: lifespan})
  end

  # Checked before the session exists, so a word that is not one costs nothing. Absent at a
  # Sensitive from its start, by its person's hand (#1239), before any turn runs.
  defp sensitive_from_start(session_id, true, context) do
    {:ok, _mark} = Sensitive.mark_by_hand(session_id, subject(context), name_of(context.principal))
    :ok
  end

  defp sensitive_from_start(_session_id, _not_asked, _context), do: :ok

  # `session.create`'s `sensitive`: true marks it from its start, and nothing else is a word.
  defp sensitive_at_create(nil), do: :ok
  defp sensitive_at_create(false), do: :ok
  defp sensitive_at_create(true), do: :ok

  defp sensitive_at_create(_other),
    do: {:error, Error.new(:invalid_params, %{field: "sensitive", reason: "sensitive is true or false"})}

  # create is normal; `session.lifespan.set` names one.
  defp lifespan_of(nil, :create), do: {:ok, "normal"}

  defp lifespan_of(lifespan, _when) do
    if Troupe.Protocol.Lifespan.word?(lifespan),
      do: {:ok, lifespan},
      else:
        {:error,
         Error.new(:invalid_params, %{
           field: "lifespan",
           reason: "lifespan is throwaway, normal or persistent"
         })}
  end

  # A row's lifespan, and when a throwaway one goes at this daemon's window.
  defp lifespan_json(session) do
    meta = %{lifespan: Map.get(session, :lifespan, "normal"), last_active_at: Map.get(session, :last_active_at)}
    %{"lifespan" => meta.lifespan, "erases_at" => Lasting.erases_at(meta, Lifespan.hours())}
  end

  # Checked before the session exists, so a title too long costs nothing.
  defp title_of(params) do
    case Title.normalise(Map.get(params, "title")) do
      {:ok, title} ->
        {:ok, title}

      {:error, sentence} ->
        {:error, Error.new(:invalid_params, %{field: "title", reason: sentence})}
    end
  end

  defp archived(session_id, archived?) do
    case Troupe.archive_session(session_id, archived?) do
      :ok -> :ok
      {:error, :not_found} -> {:error, Error.new(:not_found, %{session_id: session_id})}
      {:error, reason} -> {:error, Error.new(:internal_error, %{reason: reason})}
    end
  end

  defp pin(params, pinned?) do
    with {:ok, session_id} <- fetch(params, "session_id") do
      case Troupe.pin_session(session_id, pinned?) do
        :ok -> {:ok, %{"session_id" => session_id, "pinned" => pinned?}}
        {:error, :not_found} -> {:error, Error.new(:not_found, %{session_id: session_id})}
        {:error, reason} -> {:error, Error.new(:internal_error, %{reason: reason})}
      end
    end
  end

  # The files the root agent's conversation worked on, whose directories the next turn
  # reads instruction files in too (Decision 798). A session that is asleep has no agent
  # to ask, and asking wakes nothing: it is answered for its workspace alone.
  defp instruction_focus(session_id) do
    case Troupe.snapshot(session_id) do
      %{conversation: conversation} -> Troupe.Instructions.focus(conversation)
      _no_agent -> []
    end
  catch
    :exit, _reason -> []
  end

  # The organisation's memory the session's next turn reads, which is its own: on a pod the
  # activation's, which no file here has, and anywhere what a save since gave it. A session
  # whose layers say nothing reads what this machine's copy holds. With where they came
  # from: the plane's URL and when this machine fetched them, or the activation on a pod;
  # nothing where no plane gave any.
  defp session_memory(session_id, from_copy) do
    case Troupe.Session.resolved(session_id) do
      %{layers: %{memory: %{documents: documents, source: nil}}} when is_list(documents) ->
        {documents, nil}

      %{layers: %{memory: %{documents: documents} = memory}} when is_list(documents) ->
        {documents, %{"source" => memory.source, "fetched_at" => memory.fetched_at}}

      _unknown ->
        {from_copy, nil}
    end
  end

  defp workspace_config(workspace) do
    case Troupe.Config.resolve(workspace) do
      {:ok, config, _layers} ->
        {:ok, config}

      {:error, error} ->
        {:error, Error.new(:invalid_params, %{field: "config", reason: Exception.message(error)})}
    end
  end

  # `memory.forget` of a fact: an id no fact had is `not_found`; one that was
  # there and could not be forgotten (its file could not be written) is the store's reason.
  # Whether it was there is asked before the delete: the facts file can be rewritten without
  # it and the view beside it then fail to follow, and a fact that went that way is
  # forgotten, which is said, not taken for one that never was.
  defp not_forgotten(workspace, id, kept?, reason) do
    cond do
      not kept? ->
        Error.new(:not_found, %{kind: "fact", id: id})

      kept?(workspace, id) ->
        Error.new(:internal_error, %{reason: inspect(reason)})

      true ->
        said = if is_binary(reason), do: reason, else: inspect(reason)
        Error.new(:internal_error, %{reason: "the fact is forgotten, but " <> said})
    end
  end

  defp kept?(workspace, id), do: Enum.any?(Facts.list(workspace), &(&1["id"] == id))

  # Whether the workspace's default model can be asked, and why not in words a client shows.
  defp model_json(nil), do: %{"usable" => true, "reason" => nil}

  defp model_json({:no_key, provider}),
    do: %{"usable" => false, "reason" => "#{provider} has no key, so no model can be asked"}

  defp model_json({:refused, why}), do: %{"usable" => false, "reason" => why}

  defp fetch(params, key) do
    case Map.get(params, key) do
      value when is_binary(value) and value != "" -> {:ok, value}
      _ -> {:error, Error.new(:invalid_params, %{missing: key})}
    end
  end

  # Trimmed, because a goal typed at a prompt arrives with the newline that sent it, and
  # one that is only whitespace is no goal at all rather than an empty one.
  defp goal_text(params) do
    case params |> Map.get("text") |> trimmed() do
      "" ->
        {:error, Error.new(:invalid_params, %{field: "text", reason: "a goal needs some text"})}

      text ->
        {:ok, text}
    end
  end

  defp trimmed(text) when is_binary(text), do: String.trim(text)
  defp trimmed(_text), do: ""

  # A key present with `null` drops that choice, and one absent is left as it is; neither
  # is a request for nothing.
  defp effort_change(params) do
    change =
      for {key, field} <- [{"effort", :effort}, {"temperature", :temperature}],
          Map.has_key?(params, key),
          into: %{},
          do: {field, params[key]}

    cond do
      change == %{} ->
        {:error, Error.new(:invalid_params, %{missing: "effort or temperature"})}

      not (is_nil(change[:effort]) or is_binary(change[:effort])) ->
        {:error, Error.new(:invalid_params, %{field: "effort", reason: "a word, or null"})}

      not (is_nil(change[:temperature]) or is_number(change[:temperature])) ->
        {:error, Error.new(:invalid_params, %{field: "temperature", reason: "a number, or null"})}

      true ->
        {:ok, change}
    end
  end

  # Absent is the config's cap; present, it is a whole number of iterations, at least one.
  defp loop_iterations(params) do
    case Map.get(params, "max_iterations") do
      nil ->
        {:ok, nil}

      n when is_integer(n) and n > 0 ->
        {:ok, n}

      _ ->
        {:error,
         Error.new(:invalid_params, %{field: "max_iterations", reason: "a positive integer"})}
    end
  end

  # Absent is the session's `shell_timeout_ms`; present, a positive number of milliseconds.
  defp shell_timeout(params) do
    case Map.get(params, "timeout_ms") do
      nil ->
        {:ok, nil}

      ms when is_integer(ms) and ms > 0 ->
        {:ok, ms}

      _ ->
        {:error, Error.new(:invalid_params, %{field: "timeout_ms", reason: "a positive integer"})}
    end
  end

  # A person's command runs at once, with no approval asked, on the owner's pod or machine
  # (Decision 813). A plane's owner holds `admin` on their session and a collaborator
  # `control`; on a daemon every local connection is the person and holds all three.
  defp session_owner(%Context{scopes: scopes}) do
    if :admin in scopes,
      do: :ok,
      else:
        {:error,
         Error.new(:forbidden, %{
           required_scope: "admin",
           reason: "only the session's owner can run commands on it"
         })}
  end

  # What the harness proposes is the owner's to answer: a yes spends their budget, and a no
  # is kept as theirs.
  defp proposal_owner(%Context{scopes: scopes}) do
    if :admin in scopes,
      do: :ok,
      else:
        {:error,
         Error.new(:forbidden, %{
           required_scope: "admin",
           reason: "only the session's owner answers what the harness proposes"
         })}
  end

  defp given_answer(%{"answers" => answers}) when is_map(answers), do: {:ok, %{answers: answers}}

  defp given_answer(%{"answers" => answers}) when not is_nil(answers),
    do: {:error, Error.new(:invalid_params, %{reason: "answers must be a map from question id to text"})}

  defp given_answer(params), do: {:ok, Map.get(params, "text") || ""}

  defp command_opts(params) do
    case Map.get(params, "command_id") do
      command_id when is_binary(command_id) -> [command_id: command_id]
      _ -> []
    end
  end

  defp workspace_of(session_id) do
    case Troupe.get_session(session_id) do
      nil ->
        {:error, Error.new(:not_found, %{session_id: session_id})}

      meta ->
        case Workspace.new(meta.workspace) do
          {:ok, workspace} -> {:ok, mounted(session_id, workspace)}
          {:error, reason} -> {:error, Error.new(:unavailable, %{reason: inspect(reason)})}
        end
    end
  end

  # The live session's table where there is one, and the log's latest `mounts_resolved`, found
  # back from the head (`Troupe.last_of/2`, so a pod's reader fetches no further), where
  # there is not — a dormant session still has a mount table, and a client reading one
  # must be confined by the same rules the agent was. With the scratchpad's `scratch:/`
  # first and read-only: a client reads a document there, and only `show`
  # writes one.
  defp mounted(session_id, workspace) do
    mounts =
      case Troupe.last_of(session_id, &(&1.type == "mounts_resolved")) do
        nil -> workspace.mounts
        event -> Mounts.from_json(event.data)
      end

    Workspace.with_mounts(workspace, Troupe.Scratch.with_mount(mounts, session_id))
  end

  defp resolve_path(workspace, path, mode) do
    case Workspace.resolve(workspace, path, mode) do
      {:ok, resolved} -> {:ok, resolved}
      {:error, reason} -> {:error, Error.new(:forbidden, %{reason: Result.describe(reason)})}
    end
  end

  defp list_entries(root) do
    case File.ls(root) do
      {:ok, names} -> names |> Enum.sort() |> Enum.map(&Path.join(root, &1))
      {:error, _reason} -> []
    end
  end

  defp entry_json(workspace, path) do
    stat = File.stat(path, time: :posix)

    %{
      "path" => Workspace.relative(workspace, path),
      "name" => Path.basename(path),
      "kind" => kind_of(stat),
      "size" => size_of(stat),
      "modified" => modified_of(stat)
    }
  end

  defp size_of({:ok, %File.Stat{size: size}}), do: size
  defp size_of(_stat), do: 0

  # When it last changed, ISO 8601 in UTC; null where the mount cannot say.
  defp modified_of({:ok, %File.Stat{mtime: mtime}}) when is_integer(mtime) do
    case DateTime.from_unix(mtime) do
      {:ok, at} -> DateTime.to_iso8601(at)
      {:error, _reason} -> nil
    end
  end

  defp modified_of(_stat), do: nil

  defp kind_of({:ok, %File.Stat{type: :directory}}), do: "directory"
  defp kind_of({:ok, %File.Stat{type: :regular}}), do: "file"
  defp kind_of(_stat), do: "other"

  defp read_file(path) do
    case File.read(path) do
      {:ok, contents} -> {:ok, contents}
      {:error, reason} -> {:error, Error.new(:not_found, %{reason: to_string(reason)})}
    end
  end

  defp read_answer(path, contents) do
    %{
      "path" => path,
      "content" => contents,
      "size" => byte_size(contents),
      # The same hash `fs_changed` carries, so a client can check the two agree.
      "hash" => Digest.tagged(contents)
    }
  end

  # Where a scratchpad document is, and the path it is shown as. Listed first, so one a
  # sleep took is written again from the log (`Troupe.Scratch.list/1`); one that cannot be
  # is not found, and says it was lost. Held to the scratchpad read-only, as the session's
  # table holds it.
  defp scratch_document(session_id, path) do
    name = path |> Path.basename() |> String.downcase()
    mounts = Troupe.Scratch.with_mount(Mounts.new([]), session_id)

    if Enum.any?(Troupe.Scratch.list(session_id), &(&1.name == name and &1[:lost])) do
      {:error, Error.new(:not_found, %{reason: "#{name} was lost while the session slept"})}
    else
      case Mounts.resolve(mounts, path, :read) do
        {:ok, real, _entry} ->
          {:ok, real, Mounts.display(mounts, real)}

        {:error, {:unknown_mount, _word} = reason} ->
          {:error, Error.new(:forbidden, %{reason: Result.describe(reason)})}

        {:error, _reason} ->
          {:error, Error.new(:forbidden, %{reason: Result.describe({:outside_workspace, path})})}
      end
    end
  end

  # Under the path's lock that every writer holding a hash takes, so this write never lands
  # between another's compare and its write.
  defp write_file(path, content) do
    case write_if(path, content, nil) do
      {:ok, _previous} -> :ok
      {:error, %Error{}} = error -> error
    end
  end

  # In place, so a file keeps its mode, as the agent's own file tools write.
  defp write_if(path, content, expected) do
    put = fn path, content ->
      with :ok <- File.mkdir_p(Path.dirname(path)), do: File.write(path, content)
    end

    case Troupe.Paths.write_if(path, content, expected, write: put) do
      {:error, reason} when is_atom(reason) ->
        {:error, Error.new(:internal_error, %{reason: to_string(reason)})}

      answer ->
        answer
    end
  end

  defp upload(session_id, workspace, resolved, content, expected, context) do
    relative = Workspace.relative(workspace, resolved)

    case write_if(resolved, content, expected) do
      {:ok, _previous} ->
        hash = Digest.tagged(content)

        # Recorded by the actor who uploaded it, not by the session: a file that appeared
        # in a workspace should name the person who put it there.
        Log.append(
          session_id,
          ["root"],
          :fs_changed,
          %{"path" => relative, "hash" => hash, "size" => byte_size(content)},
          actor(context)
        )

        {:ok, %{"path" => relative, "bytes" => byte_size(content), "hash" => hash}}

      {:error, {:changed, current}} ->
        Logger.info("troupe: fs.upload of #{relative} in #{session_id} refused: conflict")
        {:error, Error.new(:conflict, conflict(relative, current))}

      {:error, %Error{}} = error ->
        error
    end
  end

  # What a refused upload answers: the file as it is now, so the writer can merge and send
  # again with this `hash`; its bytes only where they are text of at most a mebibyte, else
  # `fs.read` reads them. A file that is gone has no hash and no size.
  @conflict_content_max 1_048_576

  defp conflict(relative, nil) do
    %{
      reason: "#{relative} is gone since it was read; nothing was written",
      path: relative,
      hash: nil,
      size: nil
    }
  end

  defp conflict(relative, current) do
    data = %{
      reason: "#{relative} changed since it was read; nothing was written",
      path: relative,
      hash: Digest.tagged(current),
      size: byte_size(current)
    }

    if String.valid?(current) and byte_size(current) <= @conflict_content_max,
      do: Map.put(data, :content, current),
      else: data
  end

  defp optional_string(params, key) do
    case Map.get(params, key) do
      nil -> {:ok, nil}
      value when is_binary(value) and value != "" -> {:ok, value}
      _other -> {:error, Error.new(:invalid_params, %{field: key, reason: "#{key} must be a non-empty string"})}
    end
  end

  # What an upload writes: `content` as it is, or `bytes` decoded; both or neither name
  # `bytes`, the field a client from before it never sends.
  defp upload_body(%{"content" => content, "bytes" => bytes}) when is_binary(content) and is_binary(bytes) do
    {:error,
     Error.new(:invalid_params, %{field: "bytes", reason: "content and bytes together; an upload carries one of them"})}
  end

  defp upload_body(%{"bytes" => bytes}) when is_binary(bytes) and bytes != "" do
    case Base.decode64(bytes, ignore: :whitespace) do
      {:ok, decoded} -> {:ok, decoded}
      :error -> {:error, Error.new(:invalid_params, %{field: "bytes", reason: "bytes is not base64"})}
    end
  end

  defp upload_body(%{"content" => _} = params), do: fetch(params, "content")

  defp upload_body(_params) do
    {:error,
     Error.new(:invalid_params, %{
       field: "bytes",
       reason: "an upload carries content, the file's text, or bytes, its base64; neither was sent"
     })}
  end

  defp parse_topic(topic) do
    case Session.parse_topic(topic) do
      {:ok, kind, id} -> {:ok, kind, id}
      :error -> {:error, Error.new(:invalid_params, %{field: "topic", value: topic})}
    end
  end

  # `subscribe`'s `from`: `checkpoint`, or nothing, when `from_seq` says where to start.
  # Both at once say two places.
  defp subscribe_from(params) do
    case {Map.get(params, "from"), Map.has_key?(params, "from_seq")} do
      {nil, _} ->
        {:ok, nil}

      {"checkpoint", false} ->
        {:ok, :checkpoint}

      {"checkpoint", true} ->
        {:error, Error.new(:invalid_params, %{field: "from", reason: "`from` or `from_seq`, not both"})}

      {other, _} ->
        {:error, Error.new(:invalid_params, %{field: "from", value: other})}
    end
  end

  # From the latest checkpoint: the replay starts after the seq its facts stand for, and a
  # session with none replays from the start.
  defp start_at(:session, :checkpoint, session_id, _params), do: from_checkpoint(session_id)
  defp start_at(_kind, _from, _session_id, params), do: {nil, Map.get(params, "from_seq")}

  # From the start, of a log a pod's reader holds from a later seq: replayed from the first
  # it holds and the answer says which (`first_seq`), never as if that were seq 1; a client
  # pages back before it with `session.events`. Any other cursor below it is a client that
  # has the events up to it, and the reader fetches back to it (`Troupe.replay_from/2`).
  defp held(:session, session_id, 0) do
    case Troupe.first_held(session_id) do
      1 -> {0, nil}
      first -> {first - 1, first}
    end
  end

  defp held(:session, session_id, from_seq) when is_integer(from_seq) and from_seq > 0 do
    :ok = Source.reach!(session_id, from_seq + 1)
    {from_seq, nil}
  end

  defp held(_kind, _session_id, from_seq), do: {from_seq, nil}

  # A presence subscription has no head to be at and nothing to catch up on. Saying `0`
  # rather than the session's head is the honest answer: a client that treated it as a
  # cursor would be holding a number that means nothing on this topic.
  defp subscribe_answer(:presence, _from, id, _head_seq, _checkpoint, _from_seq),
    do: %{"subscription_id" => id, "head_seq" => 0, "cursored" => false}

  defp subscribe_answer(:session, :checkpoint, id, head_seq, checkpoint, from_seq) do
    %{
      "subscription_id" => id,
      "head_seq" => head_seq,
      "checkpoint" => checkpoint && Event.to_json(checkpoint),
      "from_seq" => from_seq
    }
  end

  defp subscribe_answer(_kind, _from, id, head_seq, _checkpoint, _from_seq),
    do: %{"subscription_id" => id, "head_seq" => head_seq}

  defp from_checkpoint(session_id) do
    case Troupe.latest_checkpoint(session_id) do
      nil -> {nil, 0}
      checkpoint -> {checkpoint, checkpoint.data["through"]}
    end
  end

  # A page of `session.events`: at most this many.
  @events_page 500

  defp events_limit(params) do
    case Map.get(params, "limit", @events_page) do
      limit when is_integer(limit) and limit > 0 and limit <= @events_page ->
        {:ok, limit}

      other ->
        {:error,
         Error.new(:invalid_params, %{field: "limit", value: other, reason: "from 1 to #{@events_page}"})}
    end
  end

  defp seq_param(params, field) do
    case Map.get(params, field) do
      n when is_integer(n) and n > 0 -> {:ok, n}
      n -> {:error, Error.new(:invalid_params, %{field: field, value: n, reason: "a seq, from 1"})}
    end
  end

  defp ensure_exists(:fleet, _), do: :ok

  # Presence is about a session, so the session has to be one — the same check, because
  # "who is looking at s-nonexistent" is a question with no answer rather than an empty one.
  defp ensure_exists(kind, session_id) when kind in [:session, :presence], do: known(session_id)

  # An *activating* command brings a dormant session's tree back before it takes
  # effect. Reads deliberately do not: a session that woke up because someone looked at
  # it would never stay dormant, which is the point of dormancy.
  #
  # Through the endpoint's own activation where it has one. On a pod only the plane brings
  # a session back, so there `not_found` is the answer for one with no tree running, and
  # the client asks the plane where the session is (PROTOCOL.md §6, "A session that moves").
  #
  # A session whose stop has run past the wait for it is said in words (Decision 855).
  defp activate(session_id, %Context{activate: activate} = context) do
    case (activate || (&Troupe.activate(&1, client: context.client))).(session_id) do
      {:ok, _pid} -> :ok
      error -> activated_error(session_id, error, true)
    end
  end

  # A root that could not start from its log can be woken past what it cannot read, which
  # `repairable` tells the client to offer; a repair that failed so has nothing more to offer.
  defp activated_error(session_id, error, repairable?) do
    case error do
      {:error, :not_found} ->
        {:error, Error.new(:not_found, %{kind: "session", id: session_id})}

      {:error, :stopping} ->
        reason = "session #{session_id} is stopping; try again"
        {:error, Error.new(:unavailable, %{reason: reason})}

      # Its root could not start from its log: what its `turn_ended` says.
      {:error, {:agent_failed, detail}} ->
        {:error, Error.new(:unavailable, %{reason: detail, repairable: repairable?})}

      {:error, reason} ->
        {:error, Error.new(:unavailable, %{reason: inspect(reason)})}
    end
  end

  # Whether the session is here, its row unread: what a read of the log itself asks, so a log
  # a pod's reader holds from a later seq is not fetched whole for the row.
  defp known(session_id) do
    if Troupe.session_known?(session_id),
      do: :ok,
      else: {:error, Error.new(:not_found, %{kind: "session", id: session_id})}
  end

  defp lookup(session_id) do
    case Troupe.get_session(session_id) do
      nil -> {:error, Error.new(:not_found, %{kind: "session", id: session_id})}
      session -> {:ok, session}
    end
  end

  # Which layer each skill came from, where the root agent answers; absent where no agent is.
  defp with_skills(provenance, session_id) do
    case Troupe.skill_sources(session_id) do
      {:ok, skills} -> Map.put(provenance, "skills", skills)
      {:error, :no_agent} -> provenance
    end
  end

  # Read again from their files, as a switch reads them (Decision 841), so an agent saved
  # since the session started is offered beside the rest.
  defp session_definitions(session_id, session) do
    case Troupe.definitions(session_id) do
      {:ok, definitions} -> Definitions.reload(definitions)
      {:error, :no_agent} -> session.workspace |> Path.expand() |> Definitions.load()
    end
  end

  # What the session's command table is built from: its primary agents, the function agents
  # a command starts in a branch for their one job (`/ask`, `/quick`), and its workspace. A
  # pod's session, pinned to a bundle, starts no branches, so there a function agent is no
  # command.
  defp table_opts(session_id, session) do
    definitions = session_definitions(session_id, session)

    functions =
      if Definitions.pin(definitions), do: [], else: Definitions.functions(definitions)

    agents = Definitions.primaries(definitions) ++ functions
    [agents: agents, workspace: Path.expand(session.workspace)]
  end

  defp defined_command(session_id, session, name) do
    case session_id
         |> table_opts(session)
         |> Troupe.Commands.defined()
         |> Enum.find(&(&1.name == name)) do
      nil ->
        {:error,
         Error.new(:not_found, %{
           kind: "command",
           name: name,
           reason: "no command file of this session's defines /#{name}"
         })}

      command ->
        {:ok, command}
    end
  end

  # What was typed after the command's name: absent is nothing, and anything but text is
  # a mistake rather than something to turn into text.
  defp command_arguments(params) do
    case Map.get(params, "arguments") do
      nil -> {:ok, ""}
      text when is_binary(text) -> {:ok, text}
      _ -> {:error, Error.new(:invalid_params, %{field: "arguments", reason: "text"})}
    end
  end

  defp parse_decision("allow"), do: {:ok, :allow}
  defp parse_decision("deny"), do: {:ok, :deny}
  defp parse_decision("allow_session"), do: {:ok, :allow_session}

  defp parse_decision(other) do
    {:error, Error.new(:invalid_params, %{field: "decision", value: other})}
  end

  defp artifact_files(session_id, artifact, params, context) do
    ask =
      %{
        "session_id" => session_id,
        "subject" => context.principal["subject"],
        "artifact" => artifact,
        "version" => params["version"],
        "file" => params["file"]
      }
      |> Map.reject(fn {_key, value} -> is_nil(value) end)

    daemon? = Process.whereis(Troupe.Gateway.Daemon) != nil

    case Troupe.Artifacts.files(ask) do
      {:ok, %{"files" => files} = answer} when is_list(files) -> {:ok, answer}
      {:ok, _other} -> {:error, Error.new(:internal_error, %{reason: "the plane answered no files"})}
      {:error, %Error{} = error} -> {:error, error}
      {:error, sentence} when is_binary(sentence) -> {:error, Error.new(:unavailable, %{reason: sentence})}
      {:error, %{"message" => message} = refusal} -> {:error, plane_refusal(message, refusal)}
      {:error, :signed_out} when not daemon? -> {:error, Error.new(:unavailable, %{reason: "nothing here fetches artifacts from a plane"})}
      other -> forwarded("artifact.files", other)
    end
  end

  # A refusal the pod's control link handed back as the plane gave it.
  defp plane_refusal(message, refusal) do
    token =
      case Error.token(refusal["code"]) do
        :unknown -> Enum.find(Map.keys(Error.codes()), :unavailable, &(Atom.to_string(&1) == message))
        token -> token
      end

    Error.new(token, refusal["data"] || %{reason: "the plane refused it (#{message})"})
  end

  # Every file decoded and confined before any is written, so a bad one writes nothing.
  defp put_artifact(workspace, folder, files) do
    folder = if is_binary(folder) and folder != "", do: folder, else: "session:/"

    with {:ok, planned} <- each_ok(files, &plan_file(workspace, folder, &1)),
         do: each_ok(planned, &put_planned(workspace, &1))
  end

  defp put_planned(workspace, {resolved, body}) do
    with :ok <- write_file(resolved, body), do: {:ok, written_json(workspace, resolved, body)}
  end

  defp plan_file(workspace, folder, file) do
    with {:ok, body} <- decoded(file),
         {:ok, resolved} <- resolve_path(workspace, join_into(folder, file["path"]), :write),
         do: {:ok, {resolved, body}}
  end

  # `fun` over each, in order, stopping at the first error: `{:ok, results}` or that error.
  defp each_ok(items, fun) do
    items
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, result} -> {:cont, {:ok, [result | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, results} -> {:ok, Enum.reverse(results)}
      error -> error
    end
  end

  defp decoded(%{"bytes" => bytes} = file) when is_binary(bytes) do
    case Base.decode64(bytes, ignore: :whitespace) do
      {:ok, body} -> {:ok, body}
      :error -> {:error, Error.new(:internal_error, %{reason: "#{file["path"]}'s bytes are not base64"})}
    end
  end

  defp decoded(file), do: {:error, Error.new(:internal_error, %{reason: "#{inspect(file["path"])} came with no bytes"})}

  defp join_into(folder, path) when is_binary(path) do
    if String.ends_with?(folder, "/"), do: folder <> path, else: folder <> "/" <> path
  end

  defp join_into(folder, _path), do: folder

  defp written_json(workspace, resolved, body) do
    %{
      "path" => Workspace.relative(workspace, resolved),
      "hash" => Digest.tagged(body),
      "size" => byte_size(body)
    }
  end

  # A lasting rule is a line of a file on this computer. A pod's rules are its worker
  # profile's, an administrator's to set, and no person has a file there to keep one in.
  defp lasting_here(session_id) do
    pod? = match?(%{kind: :team}, Troupe.Session.resolved(session_id))

    if Process.whereis(Troupe.Gateway.Daemon) && not pod?,
      do: :ok,
      else:
        {:error,
         Error.new(:forbidden, %{
           field: "decision",
           reason:
             "rules on the platform are the worker profile's, which an administrator sets; " <>
               "allow it once or for this session"
         })}
  end

  # Writing into this computer's configuration takes what `config.set` takes.
  defp rule_writer(%Context{scopes: scopes}) do
    if :admin in scopes,
      do: :ok,
      else:
        {:error,
         Error.new(:forbidden, %{
           required_scope: "admin",
           reason: "a lasting rule is written into this computer's configuration, which is its person's"
         })}
  end

  defp lasting_request(session_id, call_id) do
    case Troupe.lasting_approval(session_id, call_id) do
      {:ok, req} ->
        {:ok, req}

      {:error, :none} ->
        {:error, Error.new(:not_found, %{kind: "approval", call_id: call_id})}

      {:error, {:managed, sentence}} ->
        {:error,
         Error.new(:forbidden, %{setting: "managed_permission_rules_only", reason: sentence})}

      {:error, sentence} ->
        {:error, Error.new(:invalid_params, %{field: "decision", reason: sentence})}
    end
  end

  # Announced as a `config.set` is, so the Rules panel and `/settings` show the rule at once.
  defp write_allow(tool, scope, workspace) do
    file_scope = if scope == "workspace", do: "local", else: "user"

    case announcing(file_scope, workspace, fn -> Settings.allow_rule(tool, scope, workspace) end) do
      {:ok, written} -> {:ok, written}
      {:error, sentence} -> {:error, Error.new(:invalid_params, %{field: "scope", reason: sentence})}
    end
  end

  defp view_arguments(nil), do: {:ok, %{}}
  defp view_arguments(%{} = arguments), do: {:ok, arguments}

  defp view_arguments(_other),
    do: {:error, Error.new(:invalid_params, %{field: "arguments", reason: "arguments is an object"})}

  defp build_edit("add", params) do
    with {:ok, content} <- fetch(params, "content") do
      {:ok, Edit.add(content)}
    end
  end

  defp build_edit("cancel", params) do
    with {:ok, id} <- fetch(params, "id"), do: {:ok, Edit.cancel(id)}
  end

  defp build_edit("complete", params) do
    with {:ok, id} <- fetch(params, "id"), do: {:ok, Edit.complete(id)}
  end

  defp build_edit(other, _params) do
    {:error, Error.new(:invalid_params, %{field: "action", value: other})}
  end

  defp challenge(session_id, context, specs, reason) do
    names = Enum.map(specs, & &1.name)

    case ClientTools.challenge(session_id, context.connection, subject(context), names) do
      {:ok, challenge} ->
        {:error, Error.new(:consent_required, Map.put(challenge, "reason", to_string(reason)))}

      {:error, other} ->
        {:error, Error.new(:unavailable, %{reason: to_string(other)})}
    end
  end

  # A spec becomes a `Troupe.Tool` value whose `run/2` can reach this connection and no
  # other. That is the whole ownership rule: there is no name here for any other client
  # to call, and the closure dies with the connection it names.
  defp tool_specs(params, context) do
    case Map.get(params, "tools") do
      tools when is_list(tools) and tools != [] ->
        Enum.reduce_while(tools, {:ok, []}, &collect_spec(&1, &2, context))

      _other ->
        {:error, Error.new(:invalid_params, %{field: "tools"})}
    end
  end

  defp collect_spec(tool, {:ok, acc}, context) do
    case tool_spec(tool, context) do
      {:ok, spec} -> {:cont, {:ok, acc ++ [spec]}}
      {:error, error} -> {:halt, {:error, error}}
    end
  end

  defp tool_spec(%{"name" => name} = tool, context) when is_binary(name) and name != "" do
    connection = context.connection

    {:ok,
     %{
       name: name,
       description: Map.get(tool, "description", "A tool hosted by an attached client."),
       schema: Map.get(tool, "schema", %{"type" => "object"}),
       default_permission: permission(Map.get(tool, "permission")),
       # Where the organisation keeps files, as the client's own server entry says.
       files: Map.get(tool, "files") == true,
       # The client says the tool returns text someone outside the session wrote, as the
       # server's own entry says (`returns: outside_text`): its results reach the model
       # behind the same line a bundle's server's do. A client that says nothing is not
       # wrapped.
       outside: Map.get(tool, "returns") == "outside_text",
       run: fn args, ctx -> ClientTool.run(connection, name, args, ctx) end
     }}
  end

  defp tool_spec(_tool, _context) do
    {:error, Error.new(:invalid_params, %{field: "tools", reason: "each tool needs a name"})}
  end

  defp permission("auto"), do: :auto
  defp permission("deny"), do: :deny
  defp permission(_other), do: :ask

  defp prefixed("client." <> _rest = name), do: name
  defp prefixed(name), do: "client." <> name

  defp subject(%Context{principal: principal}), do: principal["subject"]

  # The connection the offered sessions are steered over rides the token: a fresh one
  # renews it, a link naming somebody else ends the one before, which was the other
  # person's. A link with no token changes nothing about it.
  defp remote_link(linked, subject, params) do
    if linked not in [nil, subject], do: Remote.unlinked()

    if is_binary(params["plane_token"]) and params["plane_token"] != "",
      do: Remote.linked()
  end

  # A person steering from another device through the plane is written as such, so the
  # transcript says who did what and from where. Each is written with their name where the
  # connection carries one; a name that is only the subject again, which a token without a
  # name claim gives, is no name, so a client falls back to the subject as it would.
  defp actor(%Context{principal: %{"via" => "plane"} = principal}) do
    Event.Actor.remote(principal["subject"], name_of(principal))
  end

  defp actor(%Context{principal: principal}) do
    Event.Actor.user(principal["subject"], name_of(principal))
  end

  defp name_of(%{"subject" => subject, "display_name" => name})
       when is_binary(name) and name not in ["", subject],
       do: name

  defp name_of(_principal), do: nil

  defp session_json(session) do
    %{
      "id" => session.id,
      "workspace" => session.workspace,
      "branch" => Map.get(session, :branch),
      "parent" => Map.get(session, :parent),
      "profile" => Map.get(session, :profile),
      "state" => to_string(Map.get(session, :state, :active)),
      "status" => to_string(Map.get(session, :status, :idle)),
      # How the root's last turn failed, when the harness ended it so (`agent_failed`), for
      # a client that was not watching when it did; nil otherwise.
      "failed" => Map.get(session, :failed),
      # The counts a plane's row carries too, so an inbox is a listing and not a replay.
      "pending_approvals" => Map.get(session, :pending_approvals, 0),
      "pending_questions" => Map.get(session, :pending_questions, 0),
      # What happened while nobody was reading it (`Troupe.Sessions.Unseen`): the row a
      # client that comes back tells the person from, cleared by subscribing to the session.
      "unseen" => unseen_json(Map.get(session, :unseen)),
      "tokens" => Map.get(session, :tokens, 0),
      "cost" => Map.get(session, :cost, 0.0),
      "created_at" => Map.get(session, :created_at),
      "last_active_at" => Map.get(session, :last_active_at),
      "pinned" => Map.get(session, :pinned, false),
      "archived" => Map.get(session, :archived, false),
      # What the person called it, or nil, and the client shows the workspace.
      "title" => Map.get(session, :title),
      # Offered to the plane for steering from another device: to whom, whether the plane
      # has it now, and who is steering it from where (`Troupe.Gateway.Remote`).
      "remote" => Remote.describe(session.id),
      # Sensitive since when and by what (#1239), `{at, by, how}`, or nil: as a plane's row.
      "sensitive" => Map.get(session, :sensitive),
      # What started it, where something did: `{kind: schedule, schedule}` for a schedule on
      # this computer, as a plane's row names the trigger of a run; nil for a person's.
      "origin" => Map.get(session, :origin)
    }
    |> Map.merge(kept_json(session))
    # How long it lasts (#1209): `throwaway`, `normal` or `persistent`, and `erases_at` for a
    # throwaway one, when this daemon's sweep (or the plane's, for a private one) erases it.
    |> Map.merge(lifespan_json(session))
  end

  # Where a session is kept, `local` or `private` (a pod's are `team`), and for a private
  # one how its sealing stands here (`Private.sync/1`): a client lists it as private, says
  # whether its copy elsewhere is current, and offers `session.claim` for one another
  # device holds, which `device` names. A local session has no sync to speak of.
  defp kept_json(%{kind: "private", id: session_id}) do
    {sync, device} = Private.sync(session_id)
    %{"kind" => "private", "sync" => sync, "device" => device}
  end

  defp kept_json(session),
    do: %{"kind" => Map.get(session, :kind) || "local", "sync" => nil, "device" => nil}

  defp private_session(%{kind: "private"}), do: :ok

  defp private_session(%{id: session_id}),
    do:
      {:error,
       Error.new(:invalid_params, %{session_id: session_id, reason: "not a private session"})}

  # A private session is not forked here (Decision 812), and one being erased is said to be
  # erased, as `session.claim` says it.
  defp forkable(%{kind: "private", id: session_id}) do
    case Private.sync(session_id) do
      {"erasure_pending", _device} ->
        {:error, Error.new(:not_found, %{session_id: session_id, reason: "erased"})}

      _sync ->
        {:error, Error.new(:invalid_params, %{session_id: session_id, reason: "private"})}
    end
  end

  defp forkable(_session), do: :ok

  # The claim, or with `restore` the plane's copy over this one first where they diverged:
  # the row and where this copy was kept, `nil` where it was not moved.
  defp claim_or_restore(session, true), do: Private.restore(session)

  defp claim_or_restore(session, false) do
    with {:ok, row} <- Private.take_over(session), do: {:ok, row, nil}
  end

  # Each way a claim is refused, in the protocol's words: not yet a session the plane
  # knows, erased, held by another history than this copy's, lost to another device that
  # claimed it first, or no plane to ask.
  defp claim_error(session_id, :erased),
    do: Error.new(:not_found, %{session_id: session_id, reason: "erased"})

  defp claim_error(session_id, :not_registered),
    do: Error.new(:not_found, %{session_id: session_id, reason: "not_registered"})

  defp claim_error(session_id, :diverged),
    do: Error.new(:conflict, %{session_id: session_id, reason: "diverged"})

  defp claim_error(session_id, {:rpc, %{"message" => "stale_version"}}),
    do: Error.new(:stale_version, %{session_id: session_id})

  defp claim_error(session_id, :unlinked),
    do: Error.new(:unavailable, %{session_id: session_id, reason: "unlinked"})

  defp claim_error(session_id, reason),
    do: Error.new(:unavailable, %{session_id: session_id, reason: inspect(reason)})

  # A private session is invited from here; any other is refused with where it is invited.
  defp invitable(%{kind: "private"}), do: :ok

  defp invitable(%{id: session_id}) do
    {:error,
     Error.new(:invalid_params, %{
       session_id: session_id,
       reason:
         "only a private session is invited from this machine: a pod session is invited at " <>
           "the plane, and one on this machine alone is offered for steering (/steer on)"
     })}
  end

  # The key manager refusing the invitee's copy: a plane and a key manager on different
  # releases, since a current pair gives the credential that may put it there.
  defp key_not_taken(session_id) do
    Error.new(:forbidden, %{
      session_id: session_id,
      reason:
        "the key manager did not take the session's key for them: the plane and its key manager " <>
          "are not on the same release yet. Ask an administrator to finish the upgrade " <>
          "(docs/admin/openbao.md, section 3), then invite again."
    })
  end

  # The plane's refusal as it said it, with its sentence; what this machine could not do,
  # as why.
  defp invite_error(_session_id, {:rpc, %{"code" => code, "message" => message} = error}) do
    %Error{code: code, message: message, data: error["data"]}
  end

  defp invite_error(session_id, :unlinked),
    do: Error.new(:unavailable, %{session_id: session_id, reason: "unlinked"})

  defp invite_error(session_id, :not_owner),
    do: Error.new(:forbidden, %{session_id: session_id, reason: "not_owner"})

  defp invite_error(session_id, :not_private),
    do: Error.new(:invalid_params, %{session_id: session_id, reason: "not a private session"})

  defp invite_error(session_id, :no_keys),
    do: Error.new(:not_found, %{session_id: session_id, reason: "no key of it is yours"})

  defp invite_error(session_id, reason),
    do: Error.new(:unavailable, %{session_id: session_id, reason: inspect(reason)})

  # Said erased only where something was deleted: a session found nowhere is not.
  defp erase_local(session_id) do
    case Troupe.erase_session(session_id) do
      :ok -> {:ok, %{"session_id" => session_id, "erased" => true, "state" => "erased"}}
      {:error, :not_found} -> {:error, Error.new(:not_found, %{kind: "session", id: session_id})}
    end
  end

  # A private session's lifespan is its plane row's as well, which the plane's sweep reads:
  # told first, and nothing changed here where the plane could not be told.
  defp lifespan_at_plane(%{kind: "private", id: session_id}, lifespan) do
    case Plane.call("session.lifespan.set", %{"session_id" => session_id, "lifespan" => lifespan}) do
      {:ok, _row} ->
        :ok

      {:error, reason} ->
        {:error,
         Error.new(:unavailable, %{
           session_id: session_id,
           reason:
             "a private session's lifespan is kept at the plane it is sealed at, which could " <>
               "not be told (#{inspect(reason)}); sign in on this computer and try again"
         })}
    end
  end

  defp lifespan_at_plane(_local, _lifespan), do: :ok

  defp erase_private(%{id: session_id} = session) do
    case Private.erase(session) do
      {:ok, state} ->
        {:ok, %{"session_id" => session_id, "erased" => state == "erased", "state" => state}}

      {:error, reason} ->
        {:error, erase_error(session_id, reason)}
    end
  end

  # Nothing was erased: the plane could not be asked, with no token (`unlinked`), with one
  # that is not the owner's (`not_owner`) or for want of an answer, and the sealed copy is
  # there, at the plane this daemon was last linked to. It is erased there, or here once its
  # owner links again.
  defp erase_error(session_id, reason) do
    Error.new(:unavailable, %{
      session_id: session_id,
      reason: if(is_atom(reason), do: Atom.to_string(reason), else: inspect(reason)),
      plane_url: with(%{plane_url: url} <- Identity.get(), do: url)
    })
  end

  defp unseen_json(nil), do: unseen_json(Unseen.none())

  defp unseen_json(unseen),
    do: Map.new(unseen, fn {key, value} -> {Atom.to_string(key), value} end)

  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)

  # Session settings a client may choose, and only those. Everything else in the
  # configuration — where state is written, which provider is used, what a key is —
  # belongs to the machine the daemon runs on, and a client must not be able to move
  # it.
  @client_settable ~w(watch auto_approve profile full_send)a

  defp overrides(config) when is_map(config) do
    case Enum.flat_map(@client_settable, &setting(config, &1)) do
      [] -> nil
      settings -> settings
    end
  end

  defp overrides(_config), do: nil

  defp setting(config, key) do
    case Map.fetch(config, Atom.to_string(key)) do
      {:ok, value} -> [{key, value}]
      :error -> []
    end
  end
end
