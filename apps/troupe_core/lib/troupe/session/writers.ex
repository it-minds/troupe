defmodule Troupe.Session.Writers do
  @moduledoc """
  What a session's writers have read, so a write can be refused when the file changed
  since: the hash each agent's file tools last read or wrote of each path, and the
  `fs.upload` answers already given under an `idempotency_key`.

  It also holds the hashes of files saved from a tool that returns outside text, which
  `read_file` marks; those are read back from the session's log where this has none.

  In memory only, in one table owned by this process, never on disk: an upload key is
  kept an hour, which is longer than any client retries one, and a hash an agent read a
  day from when it was last read or written. A daemon or pod that restarts starts with
  none, and a write with no hash to compare goes ahead as it did before there were any.
  """

  use GenServer

  alias Troupe.Session.Log

  @table __MODULE__
  @key_ttl_ms :timer.hours(1)
  @read_ttl_ms :timer.hours(24)
  @sweep_interval_ms :timer.minutes(1)

  @doc false
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Record that the agent at `agent_path` read, or wrote, `path` in `session_id` as bytes
  whose hash is `hash` (`"sha256:<hex>"`).
  """
  @spec read(String.t() | nil, [String.t()] | nil, Path.t(), String.t()) :: :ok
  def read(session_id, agent_path, path, hash) do
    if table?(), do: :ets.insert(@table, {{:read, session_id, agent_path, path}, hash, now()})
    :ok
  end

  @doc "Forget what the agent at `agent_path` read of `path`: its next write compares nothing."
  @spec forget(String.t() | nil, [String.t()] | nil, Path.t()) :: :ok
  def forget(session_id, agent_path, path) do
    if table?(), do: :ets.delete(@table, {:read, session_id, agent_path, path})
    :ok
  end

  @doc "The hash the agent at `agent_path` last read or wrote of `path`, or `nil`."
  @spec last_read(String.t() | nil, [String.t()] | nil, Path.t()) :: String.t() | nil
  def last_read(session_id, agent_path, path) do
    with true <- table?(),
         [{_key, hash, _at}] <- :ets.lookup(@table, {:read, session_id, agent_path, path}) do
      hash
    else
      _none -> nil
    end
  end

  @doc """
  Record that `session_id` saved bytes whose hash is `hash` from `tool_name`, a tool that
  returns outside text.
  """
  @spec saved(String.t() | nil, String.t(), String.t()) :: :ok
  def saved(nil, _hash, _tool_name), do: :ok

  def saved(session_id, hash, tool_name) do
    if table?(), do: :ets.insert(@table, {{:outside, session_id, hash}, tool_name, now()})
    :ok
  end

  @doc """
  The marked tool `session_id` saved the bytes with `hash` from, or `nil`. The first ask
  after a restart, or a day on, reads them back from the session's log, where each save
  says its hash.
  """
  @spec outside(String.t() | nil, String.t()) :: String.t() | nil
  def outside(nil, _hash), do: nil

  def outside(session_id, hash) do
    # A log that cannot be read leaves what this process recorded itself.
    with true <- table?(),
         _loaded = load(session_id),
         [{_key, tool_name, _at}] <- :ets.lookup(@table, {:outside, session_id, hash}) do
      tool_name
    else
      _none -> nil
    end
  end

  # The entries, then the flag that says they are in, all with one time. A log that cannot
  # be read sets no flag, so the next ask tries again.
  defp load(session_id) do
    flag = {:outside, session_id, :loaded}

    if :ets.member(@table, flag) do
      :ok
    else
      with {:ok, events} <- events(session_id), do: keep_saved(session_id, events, flag)
    end
  end

  defp keep_saved(session_id, events, flag) do
    at = now()

    for %{type: "tool_call_completed", data: %{"saved" => %{"outside" => true} = saved} = data} <-
          events do
      :ets.insert(@table, {{:outside, session_id, saved["hash"]}, data["name"], at})
    end

    :ets.insert(@table, {flag, true, at})
    :ok
  end

  defp events(session_id) do
    {:ok, Log.replay(session_id)}
  rescue
    _no_log -> :error
  catch
    :exit, _reason -> :error
  end

  @doc """
  Run `fun` once for `key` in `session_id`: a second call with the same key and the same
  `fingerprint` (what was asked: the path, the hash it expected, the bytes) answers what
  the first answered and runs nothing, and one with the same key and another fingerprint
  is `{:error, :key_reused}`. Only an `{:ok, _}` answer is kept, so a refused or failed
  call runs again when it is retried. A `nil` key runs `fun` every time.
  """
  @spec once(String.t(), String.t() | nil, term(), (-> term())) :: term()
  def once(_session_id, nil, _fingerprint, fun), do: fun.()

  def once(session_id, key, fingerprint, fun) do
    :global.trans({{__MODULE__, session_id, key}, self()}, fn ->
      case table?() && :ets.lookup(@table, {:key, session_id, key}) do
        [{_key, ^fingerprint, answer, _at}] ->
          answer

        [{_key, _other, _answer, _at}] ->
          {:error, :key_reused}

        _none ->
          answer = fun.()
          keep(session_id, key, fingerprint, answer)
          answer
      end
    end)
  end

  defp keep(session_id, key, fingerprint, {:ok, _} = answer) do
    if table?(), do: :ets.insert(@table, {{:key, session_id, key}, fingerprint, answer, now()})
  end

  defp keep(_session_id, _key, _fingerprint, _answer), do: :ok

  @impl GenServer
  def init(_opts) do
    Process.set_label("troupe session writers")
    :ets.new(@table, [:set, :public, :named_table, read_concurrency: true, write_concurrency: true])
    schedule_sweep()
    {:ok, %{}}
  end

  @impl GenServer
  def handle_info(:sweep, state) do
    at = now()
    keys = at - @key_ttl_ms
    reads = at - @read_ttl_ms

    :ets.select_delete(@table, [
      {{{:key, :_, :_}, :_, :_, :"$1"}, [{:<, :"$1", keys}], [true]},
      {{{:read, :_, :_, :_}, :_, :"$1"}, [{:<, :"$1", reads}], [true]}
    ])

    # The flags in a pass of their own before what they vouch for, so none outlives it.
    :ets.select_delete(@table, [{{{:outside, :_, :loaded}, :_, :"$1"}, [{:<, :"$1", reads}], [true]}])
    :ets.select_delete(@table, [{{{:outside, :_, :_}, :_, :"$1"}, [{:<, :"$1", reads}], [true]}])

    schedule_sweep()
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp table?, do: :ets.whereis(@table) != :undefined
  defp schedule_sweep, do: Process.send_after(self(), :sweep, @sweep_interval_ms)
  defp now, do: System.monotonic_time(:millisecond)
end
