defmodule Troupe.Gateway.Daemon do
  @moduledoc """
  The local daemon: it owns every session for the user, and clients attach to it.

  Moving sessions out of the TUI process is the point of this stage. A client is now
  something that connects, subscribes, and steers; it holds no session state and its
  death costs nothing. The built-in TUI has no private access — if it cannot do
  something through the protocol, nobody can.

  The tree:

      Daemon (rest_for_one)
      ├── Commands      idempotency ledger: command_id -> acknowledgement
      ├── LocalOnly     which attached clients are in Local only, and which sessions are theirs
      ├── Plane         where the plane is and how to speak to it, if anybody has said
      ├── Private       a sealer per private session, and the registry that names them
      ├── Setup         the first run's questions, as far as somebody has answered them
      ├── Connections   DynamicSupervisor, one process per attached client
      ├── Remote        the sessions offered to the plane, and the connection they are steered over
      ├── Listener      accepts on the transport and hands sockets to Connections
      ├── Loopback      a WebSocket on 127.0.0.1, which is the only door a browser has
      ├── Idle          shuts the daemon down after a quiet period
      ├── Memory        the organisation's memory, asked for again while a token is held
      ├── Policy        the plane's word on this machine, asked for again while a token is held
      ├── Lifespan      erases the throwaway sessions here whose window has passed
      ├── Schedules     the clock that starts a session on each schedule here at its minute
      └── MCPSessions   the MCP sessions a connection's `mcp.tools` and `mcp.call` hold

  `Troupe.Sessions` and the session trees themselves live in `troupe_core`'s own
  supervision tree, so the daemon can restart its listener without disturbing a
  running agent.
  """

  use Supervisor

  alias Troupe.Gateway.{
    Artifacts,
    Channels,
    Commands,
    Connections,
    Idle,
    Lifespan,
    Listener,
    LocalOnly,
    Loopback,
    MCPSessions,
    Memory,
    Plane,
    Policy,
    Remote,
    Schedules,
    Setup
  }

  alias Troupe.Gateway.Private

  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts \\ []) do
    Supervisor.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @instance_key {__MODULE__, :instance_id}

  @doc """
  This daemon's identity for as long as it is running.

  A client that reconnects and finds a different one is talking to a daemon that has
  been restarted, which means its own view of any session is stale and it must replay
  rather than resume. Without this the client cannot tell a reconnection from a
  restart, and a restart looks exactly like a very quiet session.
  """
  @spec instance_id() :: String.t()
  def instance_id do
    case :persistent_term.get(@instance_key, nil) do
      nil ->
        id = 8 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
        :persistent_term.put(@instance_key, id)
        id

      id ->
        id
    end
  end

  @impl Supervisor
  def init(opts) do
    Process.set_label("troupe daemon")
    :persistent_term.erase(@instance_key)
    _ = instance_id()
    # Where its sessions' `publish_artifact` sends what it publishes: the plane, with this
    # daemon's sign-in, which is what gives those sessions the tool at all.
    :ok = Artifacts.install()
    # And where an agent's post to a chat channel goes, the same way.
    :ok = Channels.install()

    children = [
      {Commands, opts},
      # Before every connection, each of which says at its `initialize` whether its client
      # is in Local only.
      LocalOnly,
      # Before the Listener, because the first thing a client may do is link — and
      # a restart here must not take the sessions with it, which is why it holds a
      # token and nothing else.
      {Plane, Keyword.get(opts, :plane, [])},
      # After Plane, because a sealer with nowhere to report is a sealer that does not
      # start. Shutting this down is what seals every private session one last time.
      {Private.Sealers, opts},
      # The first run in progress, which a connection answers a step of at a time.
      {Setup, opts},
      {Connections, opts},
      # After Connections, which each remote person's view is one of: the sessions offered
      # to the plane, and the one connection to it they are steered over.
      {Remote, Keyword.get(opts, :remote, [])},
      {Listener, opts},
      # After the Listener, so that `rest_for_one` republishes the WebSocket entry if
      # the Listener ever restarts and rewrites the discovery file underneath it.
      {Loopback, Keyword.get(opts, :loopback, [])},
      {Idle, opts},
      # Last, so a poll that fails restarts nothing a client is using: the copy of the
      # organisation's memory, asked for again every few minutes while a token is held,
      # and the plane's version policy and organisation's document, every half minute.
      {Memory, Keyword.get(opts, :memory, [])},
      {Policy, Keyword.get(opts, :policy, [])},
      # The throwaway sessions on this computer whose window has passed, erased every ten
      # minutes; it serves nobody, so a restart of it restarts nothing a client uses.
      {Lifespan, Keyword.get(opts, :lifespan, [])},
      # The schedules on this computer, each a session started at its minute while the
      # daemon is up (#1282). A run is under Local only from before it starts, and the
      # clients attached hear each change; a restart of it restarts nothing a client uses.
      {Troupe.Schedules.Clock,
       Keyword.merge(
         [on_start: &LocalOnly.scheduled/1, on_change: &Schedules.changed/0],
         Keyword.get(opts, :schedules, [])
       )},
      # Last, so a restart of it restarts nothing else, and so it stops first: each
      # connection's MCP sessions are ended while the daemon goes, a short wait at most.
      MCPSessions
    ]

    # rest_for_one: the Listener hands sockets to Connections and the Idle watcher
    # counts them, so anything that restarts must restart what depends on it.
    Supervisor.init(children, strategy: :rest_for_one, max_restarts: 5, max_seconds: 10)
  end
end

defmodule Troupe.Gateway.Connections do
  @moduledoc "The DynamicSupervisor holding one process per attached client."

  use DynamicSupervisor

  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts), do: DynamicSupervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl DynamicSupervisor
  def init(_opts), do: DynamicSupervisor.init(strategy: :one_for_one, max_children: 256)

  @doc "Start a connection process owning an accepted socket."
  @spec attach(keyword()) :: DynamicSupervisor.on_start_child()
  def attach(opts) do
    DynamicSupervisor.start_child(__MODULE__, {Troupe.Gateway.Connection, opts})
  end

  @doc "How many clients are attached."
  @spec count() :: non_neg_integer()
  def count, do: DynamicSupervisor.count_children(__MODULE__).active

  @spec list() :: [pid()]
  def list do
    __MODULE__
    |> DynamicSupervisor.which_children()
    |> Enum.flat_map(fn {_, pid, _, _} -> if is_pid(pid), do: [pid], else: [] end)
  end

  @doc """
  Tell every attached client something that is about none of their sessions, as a
  notification: `config.changed` (#57), `agents.changed` (Decision 841). A connection
  that has not initialised, or speaks ACP, lets it go.
  """
  @spec broadcast(String.t(), map()) :: :ok
  def broadcast(method, params) do
    if Process.whereis(__MODULE__), do: Enum.each(list(), &send(&1, {:notify, method, params}))
    :ok
  end
end
