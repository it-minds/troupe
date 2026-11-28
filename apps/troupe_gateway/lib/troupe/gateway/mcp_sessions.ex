defmodule Troupe.Gateway.MCPSessions do
  @moduledoc """
  The MCP sessions `mcp.tools` and `mcp.call` hold with a person's own servers, one
  `Troupe.MCP.Sessions` for each connection that calls them and workspace it names.

  A client that offers a person's server to a session on a pod calls it through the daemon
  for as long as it is attached, so the MCP session the server issues is that connection's:
  opened by its first call, used by every call after, and ended with a `DELETE` when the
  connection closes, as a local session's are when it stops. Per workspace too, because a
  workspace's file may give a name another meaning, and its servers are kept only while
  that workspace's files still name them (`retain/1`). A connection that calls nothing
  holds nothing, and a call with no connection to keep it for opens a session for its one
  request and ends it after.

  A holder is started for a connection on its first call, under this supervisor, and
  watches the connection: it stops when the connection does, which is where its sessions
  end. Never restarted, since what it held ended with it.
  """

  use Supervisor

  alias Troupe.MCP.{Server, Sessions}

  @registry __MODULE__.Registry
  @holders __MODULE__.Holders

  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts \\ []), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl Supervisor
  def init(_opts) do
    children = [
      {Registry, keys: :unique, name: @registry},
      {DynamicSupervisor, strategy: :one_for_one, name: @holders}
    ]

    Supervisor.init(children, strategy: :one_for_all)
  end

  @doc """
  The table a connection's calls to the servers of a workspace (`nil`, the person's own
  files alone) keep their sessions in, its holder started on the first; `nil` with no
  connection, or where nothing holds them (a daemon not running).
  """
  @spec table(pid() | nil, Path.t() | nil) :: Sessions.table()
  def table(connection, workspace) when is_pid(connection) do
    key = {connection, workspace}

    case Registry.lookup(@registry, key) do
      [{holder, _}] -> Sessions.table(holder)
      [] -> key |> start() |> Sessions.table()
    end
  catch
    :exit, _ -> nil
  end

  def table(_connection, _workspace), do: nil

  @doc """
  Keep only the sessions of the servers each workspace's files still name, and end the
  rest: what `mcp.remove` and `mcp.add` do once a file has changed. `servers` is what a
  workspace's files name now.
  """
  @spec retain((Path.t() | nil -> [Server.t()])) :: :ok
  def retain(servers) do
    @registry
    |> Registry.select([{{{:"$1", :"$2"}, :"$3", :_}, [], [{{:"$2", :"$3"}}]}])
    |> Enum.each(fn {workspace, holder} ->
      Sessions.retain(Sessions.table(holder), servers.(workspace))
    end)
  rescue
    # Nothing holds any: a daemon not running.
    ArgumentError -> :ok
  end

  defp start({connection, _workspace} = key) do
    spec =
      Supervisor.child_spec(
        {Sessions, owner: connection, name: {:via, Registry, {@registry, key}}},
        restart: :temporary
      )

    case DynamicSupervisor.start_child(@holders, spec) do
      {:ok, holder} -> holder
      {:error, {:already_started, holder}} -> holder
      {:error, _reason} -> nil
    end
  end
end
