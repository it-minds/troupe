defmodule Troupe.Worker.MCPCalls do
  @moduledoc """
  A turn's MCP tool calls, as the gate decided them, reported to the plane when the turn
  ends.

  The gate (`Troupe.Tools`) hands this collector each verdict as it gives it, from the
  task the call runs in; the session's manager says when the root's turn ended; and the
  turn's calls go up the control channel in one `session.mcp_calls`, so a turn of thirty
  calls is one message and the plane writes one audit row per call. A cast each way:
  neither the gate nor the manager waits on this process, and a pod runs many sessions at
  once.

  What is held is metadata, and little of it: the server, the tool, the verdict and its
  answer, the agent and the time. Never an argument, never a result. A turn holds at most
  `max_calls` of them; past that the calls are counted and not kept, and the report says
  how many it left out, so the audit says where its evidence stops rather than growing
  without bound under a runaway turn.

  A notification rather than a request, unlike `usage.batch`: there is no watermark to
  learn, a row the plane did not get is evidence lost and not money, and the link queues
  what it cannot send yet. A report for a turn with no calls is not sent.
  """

  use GenServer

  @behaviour Troupe.Session.MCPCalls.Sink

  alias Troupe.Session.MCPCalls, as: Calls
  alias Troupe.Worker.Plane.Link

  @max_calls 500

  defstruct send: nil, max_calls: @max_calls, turns: %{}

  @type turn :: %{calls: [Calls.t()], count: non_neg_integer()}

  # -- client -----------------------------------------------------------------

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc """
  Remember one verdict for the turn the session is in. A cast, from the caller's own
  process; with no collector running (a laptop, most tests) it is nothing.
  """
  @impl Troupe.Session.MCPCalls.Sink
  @spec record(String.t(), Calls.t()) :: :ok
  def record(session_id, call), do: GenServer.cast(__MODULE__, {:record, session_id, call})

  @doc "The root's turn ended: report what it called, once, and start the next turn empty."
  @spec turn_ended(GenServer.server(), String.t()) :: :ok
  def turn_ended(server \\ __MODULE__, session_id), do: GenServer.cast(server, {:turn_ended, session_id})

  @doc "What is held for each session, for tests."
  @spec info(GenServer.server()) :: %{String.t() => turn()}
  def info(server \\ __MODULE__), do: GenServer.call(server, :info)

  # -- server -----------------------------------------------------------------

  @impl GenServer
  def init(opts) do
    Process.set_label("troupe mcp calls")

    {:ok,
     %__MODULE__{
       send: Keyword.get(opts, :send, &Link.report/1),
       max_calls: Keyword.get(opts, :max_calls, @max_calls)
     }}
  end

  @impl GenServer
  def handle_cast({:record, session_id, call}, state) do
    turn = Map.get(state.turns, session_id, %{calls: [], count: 0})

    # Kept in the order they were made, up to the bound; counted past it.
    turn =
      if turn.count < state.max_calls,
        do: %{turn | calls: [call | turn.calls], count: turn.count + 1},
        else: %{turn | count: turn.count + 1}

    {:noreply, %{state | turns: Map.put(state.turns, session_id, turn)}}
  end

  def handle_cast({:turn_ended, session_id}, state) do
    case Map.pop(state.turns, session_id) do
      {nil, turns} ->
        {:noreply, %{state | turns: turns}}

      {turn, turns} ->
        state.send.(report(session_id, turn))
        {:noreply, %{state | turns: turns}}
    end
  end

  @impl GenServer
  def handle_call(:info, _from, state), do: {:reply, state.turns, state}

  defp report(session_id, %{calls: calls, count: count}) do
    kept = Enum.reverse(calls)

    %{
      "type" => "session.mcp_calls",
      "session_id" => session_id,
      "calls" => Enum.map(kept, &Calls.to_json/1)
    }
    |> then(fn report ->
      case count - length(kept) do
        0 -> report
        left_out -> Map.put(report, "truncated", left_out)
      end
    end)
  end
end
