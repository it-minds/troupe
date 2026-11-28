defmodule Troupe.MCP.Sessions do
  @moduledoc """
  The MCP sessions one caller holds with the servers it calls.

  A server that keeps state per client hands one an `Mcp-Session-Id` in its answer to
  `initialize` and wants it on every request after; `Troupe.MCP.Client` opens the session
  and this keeps it, so every call to that server reuses it rather than opening its own.
  The caller is whoever lives as long as the sessions should: a local session keeps one of
  these in its supervision tree, a worker pod one in its application's, the daemon one for
  each connection that calls a person's server through `mcp.tools` and `mcp.call`
  (`owner:`, the process whose end is theirs), and the sessions end when it stops.

  **The key is the server and the credential that went out.** A server binds a session to
  whoever opened it, so a person's token and a profile's are never one session, and a
  credential that changes (a token refreshed) opens a new one. The credential is hashed into
  the key, not held in it.

  **A credential that replaced another ends the other's session.** Each session is also
  kept for a configured server and whose credential it carries (`kept_for/1`), and a
  session kept for the same as an older one, under another key, is a token renewed or a
  sign-in refreshed: the older one is taken out and ended. On a person-mode server every
  person is a caller of their own, so there it is the same person's older session that is
  taken out, told by the owner the call carried (`Troupe.MCP.Server`'s `owner`), and one
  whose owner nobody said is left. A server the caller no longer calls has its sessions
  ended too (`retain/2`).

  **Ending them is best-effort, and waited on once.** When the holder stops, each session
  the server issued is ended with a `DELETE`, all at once, and whatever has not answered
  within one short wait is let go: a slow server costs a stop that wait, never one per
  session, and a server forgets an idle session in time anyway. A `405` is let be. That
  `DELETE` needs the credential the session was opened with, so it is kept beside the
  session, except a person's credential on a pod, which the pod holds only for as long as
  a call takes (`Troupe.MCP.person_credential/2`): that session, taken out or left at the
  end, is left to the server's own expiry.

  An ETS table rather than this process's state, because a lookup is on the path of every
  call to every server and must not queue behind another. It is public: the callers write
  their sessions into it, and the race of two opening at once is settled by
  `:ets.insert_new/2`, the loser ending its own.
  """

  use GenServer

  alias Troupe.MCP.Client

  # How long a stop waits for the `DELETE`s it sends, all of them together.
  @ends_within 1_500

  @typedoc """
  A session, as a server issued it: its id (`nil` when the server keeps none), the
  protocol version it chose, where it is, the headers that end it (`nil` when they are
  not held), what it is kept for, whose a person-mode session is when that was said, and
  whether its server is reached only at an address its name was checked at first.
  """
  @type session :: %{
          required(:id) => String.t() | nil,
          required(:version) => String.t(),
          required(:url) => String.t(),
          required(:ends_with) => [{String.t(), String.t()}] | nil,
          required(:kept_for) => kept_for(),
          optional(:owner) => String.t() | nil,
          optional(:pinned) => boolean()
        }

  @typedoc "A configured server, by URL and name, and whose credential it carries."
  @type kept_for :: {String.t(), String.t(), atom()}

  @type table :: :ets.tid() | nil

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  @doc "The table a `Troupe.MCP.Server` carries as its `sessions`; `nil` when there is no holder."
  @spec table(GenServer.server() | nil) :: table()
  def table(nil), do: nil

  def table(holder) do
    GenServer.call(holder, :table)
  catch
    :exit, _ -> nil
  end

  @doc "Where a server's session is filed: its URL and the headers a call to it carries, hashed."
  @spec key(String.t(), [{String.t(), String.t()}]) :: {String.t(), binary()}
  def key(url, headers), do: {url, :crypto.hash(:sha256, :erlang.term_to_binary(headers))}

  @doc """
  What a server's session is kept for besides its credential: the server's URL, its name,
  and whose credential a call to it carries. Two names for one URL are two callers, as are
  a person-mode server and a profile's.
  """
  @spec kept_for(Troupe.MCP.Server.t()) :: kept_for()
  def kept_for(%{url: url, name: name, credential_mode: mode}), do: {url, name, mode}

  @doc "The session kept under a key, or `nil`."
  @spec lookup(table(), term()) :: session() | nil
  def lookup(nil, _key), do: nil

  def lookup(table, key) do
    case :ets.lookup(table, key) do
      [{^key, session}] -> session
      [] -> nil
    end
  rescue
    # The holder has gone, and its table with it: there is nothing kept.
    ArgumentError -> nil
  end

  @doc """
  Keep a session just opened: `:kept`, `{:taken, session}` when another call kept one
  under the same key first, or `:not_kept` when there is nowhere to keep it.
  """
  @spec keep(table(), term(), session()) :: :kept | {:taken, session()} | :not_kept
  def keep(nil, _key, _session), do: :not_kept

  def keep(table, key, session) do
    if :ets.insert_new(table, {key, session}) do
      :kept
    else
      case lookup(table, key) do
        nil -> keep(table, key, session)
        other -> {:taken, other}
      end
    end
  rescue
    ArgumentError -> :not_kept
  end

  @doc "Drop a session the server has forgotten, unless another call has already replaced it."
  @spec forget(table(), term(), session()) :: :ok
  def forget(nil, _key, _session), do: :ok

  def forget(table, key, session) do
    :ets.delete_object(table, {key, session})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Take out the sessions a session just kept under `key` replaces, for the caller to end:
  those kept for the same server and caller under another credential, which a renewed
  token or a refreshed sign-in leaves behind. On a person-mode server, whose credentials
  are as many people's, only the same owner's, and none when nobody said whose it is.
  """
  @spec superseded(table(), term(), session()) :: [session()]
  def superseded(nil, _key, _session), do: []

  def superseded(table, key, %{kept_for: kept_for} = session) do
    owner = Map.get(session, :owner)

    if match?({_url, _name, :person}, kept_for) and not is_binary(owner) do
      []
    else
      table
      |> entries()
      |> Enum.filter(fn {other, older} ->
        other != key and older.kept_for == kept_for and Map.get(older, :owner) == owner
      end)
      |> take(table)
    end
  end

  @doc """
  Keep only the sessions of these servers, and end the others: what a caller does when a
  server it called is no longer one it calls. Each is taken out, and ended as the holder's
  stopping ends them, with the one short wait.
  """
  @spec retain(table(), [Troupe.MCP.Server.t()]) :: :ok
  def retain(nil, _servers), do: :ok

  def retain(table, servers) do
    kept = MapSet.new(servers, &kept_for/1)

    table
    |> entries()
    |> Enum.reject(fn {_key, session} -> MapSet.member?(kept, session.kept_for) end)
    |> take(table)
    |> end_all()
  end

  defp entries(table) do
    :ets.tab2list(table)
  rescue
    ArgumentError -> []
  end

  # Each exactly as it was found, so a session another call has just kept under the same
  # key stays.
  defp take(entries, table) do
    Enum.each(entries, &:ets.delete_object(table, &1))
    Enum.map(entries, fn {_key, session} -> session end)
  rescue
    # The holder has gone, and ended them as it went.
    ArgumentError -> []
  end

  # Every `DELETE` at once, and one wait for them all: a slow server's is let go when the
  # wait is up, so a stop takes that wait however many sessions it ends, and one server
  # that does not answer does not hold up another's. A request cut off there takes its
  # connection with it: the pool watches whoever checked a connection out, and closes
  # one whose holder died rather than lending it again.
  defp end_all(sessions) do
    sessions
    |> Enum.filter(&(is_binary(&1.id) and is_list(&1.ends_with)))
    |> Enum.map(&Task.async(Client, :end_session, [&1]))
    |> Task.yield_many(timeout: @ends_within, on_timeout: :kill_task)

    :ok
  end

  # -- the holder ---------------------------------------------------------------

  @impl GenServer
  def init(opts) do
    Process.set_label("troupe mcp sessions")
    # Trapped, so a supervisor's shutdown runs `terminate/2`, which is where they end.
    Process.flag(:trap_exit, true)

    # A holder kept for another process ends with it: a connection's, when it closes.
    owner =
      case Keyword.get(opts, :owner) do
        pid when is_pid(pid) -> Process.monitor(pid)
        _none -> nil
      end

    {:ok, {:ets.new(__MODULE__, [:set, :public, read_concurrency: true]), owner}}
  end

  @impl GenServer
  def handle_call(:table, _from, {table, _owner} = state), do: {:reply, table, state}

  @impl GenServer
  def handle_info({:DOWN, owner, :process, _pid, _reason}, {_table, owner} = state)
      when is_reference(owner),
      do: {:stop, :normal, state}

  def handle_info(_message, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, {table, _owner}) do
    table
    |> :ets.tab2list()
    |> Enum.map(fn {_key, session} -> session end)
    |> end_all()
  end
end
