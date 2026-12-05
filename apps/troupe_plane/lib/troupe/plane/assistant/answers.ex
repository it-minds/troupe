defmodule Troupe.Plane.Assistant.Answers do
  @moduledoc """
  An answer the plane's model gave, kept ten minutes under the question it answered, so a
  second click within them is served the first answer and spends nothing.

  A table owned by this process, read by request processes; the process sweeps what has
  aged. Not running, as in a test that starts none, every ask is a new one.
  """

  use GenServer

  @table __MODULE__
  @ttl_seconds 600
  @sweep_every :timer.minutes(5)

  @spec start_link(term()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "The answer kept for `key`, or `:error`."
  @spec fetch(term()) :: {:ok, term()} | :error
  def fetch(key) do
    case :ets.lookup(@table, key) do
      [{^key, value, expires_at}] -> if expires_at > now(), do: {:ok, value}, else: :error
      [] -> :error
    end
  rescue
    ArgumentError -> :error
  end

  @doc "Keep an answer for ten minutes."
  @spec put(term(), term()) :: :ok
  def put(key, value) do
    :ets.insert(@table, {key, value, now() + @ttl_seconds})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Forget every answer. For a test."
  @spec clear() :: :ok
  def clear do
    :ets.delete_all_objects(@table)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @impl GenServer
  def init(_opts) do
    Process.set_label("troupe assistant answers")
    _table = :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    Process.send_after(self(), :sweep, @sweep_every)
    {:ok, %{}}
  end

  @impl GenServer
  def handle_info(:sweep, state) do
    :ets.select_delete(@table, [{{:_, :_, :"$1"}, [{:<, :"$1", now()}], [true]}])
    Process.send_after(self(), :sweep, @sweep_every)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp now, do: System.system_time(:second)
end
