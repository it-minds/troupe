defmodule Troupe.Plane.Assistant.Sweep do
  @moduledoc """
  Every hour, the rows of `assistant_calls` older than thirteen months
  (`Troupe.Plane.Assistant.sweep/1`). Thirteen because the ledger's own rows are kept and
  never swept, so there is no longer period to follow, and a year and the month it began
  in is what a reading of last year against this one needs.

  One process across the cluster, registered through `Troupe.Plane.Singleton` and asked for
  by `Keeper` on every replica, as the fleet history's pass is. A pass that ran twice would
  do no harm: a row deleted is not found again.
  """

  use GenServer

  alias Troupe.Plane.Assistant
  alias Troupe.Plane.Singleton

  require Logger

  @interval_ms :timer.hours(1)

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name))
  end

  @doc "The cluster's pass over the assistant's calls, started if nobody has."
  @spec ensure() :: {:ok, pid()} | {:error, term()}
  def ensure, do: Singleton.whereis(__MODULE__, :assistant_calls)

  @impl GenServer
  def init(opts) do
    Process.set_label("troupe assistant sweep")
    send(self(), :pass)
    {:ok, %{interval_ms: Keyword.get(opts, :interval_ms, @interval_ms)}}
  end

  @impl GenServer
  def handle_info(:pass, state) do
    try do
      deleted = Assistant.sweep()

      if deleted > 0,
        do: Logger.info("troupe plane: deleted #{deleted} assistant call(s) past thirteen months")
    rescue
      # A database gone mid-query must not take the process with it; the next pass is an
      # hour away and finds the same rows.
      exception ->
        Logger.error("troupe plane: assistant sweep failed: #{Exception.message(exception)}")
    end

    Process.send_after(self(), :pass, state.interval_ms)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defmodule Keeper do
    @moduledoc """
    Asks for the cluster's pass over the assistant's calls on a timer, from every replica:
    nothing else asks for it, and after the replica holding it dies, the next ask from a
    survivor starts it there.
    """

    use GenServer

    alias Troupe.Plane.Assistant.Sweep

    @ask_ms 30_000

    @spec start_link(keyword()) :: GenServer.on_start()
    def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

    @impl GenServer
    def init(opts) do
      Process.set_label("troupe assistant sweep keeper")
      send(self(), :ask)
      {:ok, %{interval_ms: Keyword.get(opts, :interval_ms, @ask_ms)}}
    end

    @impl GenServer
    def handle_info(:ask, state) do
      Sweep.ensure()
      Process.send_after(self(), :ask, state.interval_ms)
      {:noreply, state}
    end

    def handle_info(_message, state), do: {:noreply, state}
  end
end
