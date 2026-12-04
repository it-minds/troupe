defmodule Troupe.Worker.ActingFor do
  @moduledoc """
  The assertions that tell an MCP server who a call in a session's turn is for, as this pod
  holds them.

  A server the profile calls as itself and marks `actingFor` is told, on each call in a
  turn with a person or a team behind it, whom the turn is for: an assertion the plane
  signs (`mcp.acting_for {session_id, server, actor}` over the control channel), since the
  plane holds the directory and the key, and decides from its own rows whom it names. The
  pod says which session, which server, and the person whose input started the turn.

  ## One per server and turn's person, reused within its life

  Kept here, by session, server and person, and handed out until a minute before it
  expires; the call after that gets a new one. A server that refuses one as expired gets a
  new one once (`Troupe.MCP.acting_for/3`): the one it refused is dropped first. The plane's
  word that nobody is named is kept the same while, so a trigger's run does not ask before
  every call.

  ## What is never anywhere

  The assertion goes to the server it is for and nowhere else: not a log line, an error or
  the event log. A failure says the server and the plane's reason, which never carries it.
  """

  use GenServer

  alias Troupe.MCP.Server
  alias Troupe.Worker.Plane.Link

  require Logger

  # Reused until this long before it expires, and the plane's "nobody" kept as long.
  @margin_seconds 60
  @none_seconds 540

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc """
  Install this pod as the answer to "what tells this server who the turn is for", which is
  how `Troupe.MCP` reaches an assertion it must not know how to get.
  """
  @spec install(GenServer.server()) :: :ok
  def install(process \\ __MODULE__) do
    Application.put_env(:troupe_core, :acting_for, &assertion(process, &1, &2, &3))
  end

  @doc """
  The assertion for a call to `server` in the turn `turn` (`%{session_id, actor}`):
  `{:ok, assertion}`, `:none` where the plane names nobody, or `{:error, sentence}`.
  `refused` is one the server just refused, which is not handed out again.
  """
  @spec assertion(GenServer.server(), Server.t(), map(), String.t() | nil) ::
          {:ok, String.t()} | :none | {:error, String.t()}
  def assertion(process \\ __MODULE__, %Server{} = server, turn, refused) do
    {table, request} = GenServer.call(process, :table)
    key = {turn.session_id, server.name, turn.actor}
    now = System.system_time(:second)

    case held(table, key, now, refused) do
      {:held, answer} -> answer
      :none_held -> ask(table, request, key, server, turn, now)
    end
  catch
    :exit, _reason ->
      {:error, "mcp server #{server.name}: nothing on this pod asks who a turn is for"}
  end

  defp held(table, key, now, refused) do
    case :ets.lookup(table, key) do
      [{^key, {:ok, assertion}, until}] when until > now and assertion != refused ->
        {:held, {:ok, assertion}}

      [{^key, :none, until}] when until > now ->
        {:held, :none}

      _stale ->
        :ets.delete(table, key)
        :none_held
    end
  end

  defp ask(table, request, key, server, turn, now) do
    params = %{"session_id" => turn.session_id, "server" => server.name, "actor" => turn.actor}

    case request.("mcp.acting_for", params) do
      {:ok, %{"assertion" => assertion, "expires_at" => expires_at}}
      when is_binary(assertion) and is_integer(expires_at) ->
        :ets.insert(table, {key, {:ok, assertion}, expires_at - @margin_seconds})
        {:ok, assertion}

      {:ok, %{"none" => _reason}} ->
        :ets.insert(table, {key, :none, now + @none_seconds})
        :none

      {:ok, _other} ->
        failed(server, "the plane answered something other than an assertion")

      {:error, reason} ->
        failed(server, said(reason))
    end
  end

  defp failed(server, why) do
    sentence =
      "mcp server #{server.name}: is told who a turn is for, and no assertion saying it " <>
        "could be had (#{why}), so the call was not made without it"

    Logger.warning("troupe worker: #{sentence}")
    {:error, sentence}
  end

  # The plane's reason, which never carries an assertion.
  defp said(%{data: %{reason: reason}}) when is_binary(reason), do: reason
  defp said(%{data: %{"reason" => reason}}) when is_binary(reason), do: reason
  defp said(%{"data" => %{"reason" => reason}}) when is_binary(reason), do: reason
  defp said(%{message: message}) when is_binary(message), do: message
  defp said(%{"message" => message}) when is_binary(message), do: message
  defp said(reason), do: inspect(reason)

  # -- server -----------------------------------------------------------------

  @impl GenServer
  def init(opts) do
    Process.set_label("troupe acting for")
    table = :ets.new(__MODULE__, [:set, :public, read_concurrency: true])
    if Keyword.get(opts, :install, true), do: install(Keyword.get(opts, :name, __MODULE__))
    {:ok, %{table: table, request: Keyword.get(opts, :request, &request/2)}}
  end

  @impl GenServer
  def handle_call(:table, _from, state), do: {:reply, {state.table, state.request}, state}

  # A crash report shows the table's name, never what is in it.
  @impl GenServer
  def format_status(status), do: Map.replace_lazy(status, :message, fn _message -> :redacted end)

  defp request(method, params) do
    case Process.whereis(Link) do
      nil -> {:error, "this pod has no link to the plane"}
      link -> Link.request(link, method, params)
    end
  end
end
