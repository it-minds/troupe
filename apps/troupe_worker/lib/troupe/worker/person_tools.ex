defmodule Troupe.Worker.PersonTools do
  @moduledoc """
  The tools of person-mode servers that list only to somebody signed in.

  The pod lists every server once, with no credential, and a server that answers that with
  a refusal or an empty list has no tools for anybody. For those, each session lists with
  its own credential as a turn begins: its owner's slot, or, for a run, one the plane
  lends for the listing. What is listed is held for the session and built from the server
  without its credential, so a call fetches its own, as any other does.

  A listing that fails is tried again at the next turn. That a server has no tools because
  nothing is connected is said once in the session.
  """

  use GenServer

  alias Troupe.MCP
  alias Troupe.MCP.Server

  @table __MODULE__
  @listing_timeout 10_000

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "Install this pod's answers to what a session's own tools are, and to listing them."
  @spec install() :: :ok
  def install do
    Application.put_env(:troupe_core, :person_tools, &__MODULE__.held/1)
    Application.put_env(:troupe_core, :take_person_tools, &__MODULE__.take/2)
  end

  @doc "What is held for a session. Lists nothing."
  @spec held(String.t()) :: [Troupe.MCP.Tool.t()]
  def held(session_id) do
    case :ets.whereis(@table) do
      :undefined ->
        []

      _table ->
        @table
        |> :ets.match_object({{session_id, :_}, {:ok, :_}})
        |> Enum.sort()
        |> Enum.flat_map(fn {_key, {:ok, tools}} -> tools end)
    end
  end

  @doc """
  List what this session has not listed yet, and answer what is to be said in its
  transcript: each server that has nothing here, once.
  """
  @spec take(String.t(), map()) :: [String.t()]
  def take(session_id, config) do
    if :ets.whereis(@table) == :undefined do
      []
    else
      ctx = %{session_id: session_id, config: config, use: "list"}

      unlisted()
      |> Enum.reject(&match?([{_, {:ok, _}}], :ets.lookup(@table, {session_id, &1.name})))
      |> Task.async_stream(&{&1, list(&1, ctx)},
        timeout: @listing_timeout,
        on_timeout: :kill_task
      )
      |> Enum.flat_map(fn
        {:ok, {server, answer}} -> keep(session_id, server, answer)
        {:exit, _timeout} -> []
      end)
    end
  end

  @spec forget(String.t()) :: :ok
  def forget(session_id) do
    if :ets.whereis(@table) != :undefined,
      do: :ets.match_delete(@table, {{session_id, :_}, :_})

    :ok
  end

  @doc "Give up every listing, because the servers have changed."
  @spec clear() :: :ok
  def clear do
    if :ets.whereis(@table) != :undefined, do: :ets.delete_all_objects(@table)
    :ok
  end

  @impl GenServer
  def init(opts) do
    Process.set_label("troupe person tools")
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    if Keyword.get(opts, :install, true), do: install()
    {:ok, %{}}
  end

  # The person-mode servers the pod's own listing got nothing from.
  defp unlisted do
    pod =
      case Application.get_env(:troupe_core, :remote_tools) do
        tools when is_list(tools) -> MapSet.new(tools, & &1.server)
        _none -> MapSet.new()
      end

    case Application.get_env(:troupe_core, :mcp_servers) do
      servers when is_list(servers) ->
        Enum.filter(
          servers,
          &(match?(%Server{credential_mode: :person}, &1) and not MapSet.member?(pod, &1.name))
        )

      _none ->
        []
    end
  end

  defp list(server, ctx) do
    with {:ok, credential} <- MCP.person_credential(server, ctx) do
      MCP.discover(server, %{server | credential: credential, owner: MCP.owner_of(ctx)})
    end
  end

  defp keep(session_id, server, {:ok, tools}) do
    :ets.insert(@table, {{session_id, server.name}, {:ok, tools}})
    []
  end

  defp keep(session_id, server, {:error, :not_connected}) do
    once(
      session_id,
      server,
      "#{server.name} has no tools here until you connect it under Connections."
    )
  end

  defp keep(session_id, server, {:error, {:not_approved, why}}),
    do: once(session_id, server, "#{server.name} has no tools in this run: #{why}.")

  defp keep(_session_id, _server, {:error, _reason}), do: []

  defp once(session_id, server, note) do
    if :ets.insert_new(@table, {{session_id, server.name}, :told}), do: [note], else: []
  end
end
