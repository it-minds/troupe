defmodule Troupe.Session.Log.Source do
  @moduledoc """
  Where the earlier part of a log on disk comes from, when the log there begins after seq 1.

  A log on disk is a session's whole history everywhere but on a pod, where a reader may
  restore it from its latest checkpoint's segment on and fetch what lies before only when a
  read reaches there (`Troupe.Worker.Session.Reader`). Every read of a log with nothing
  running (`Troupe.replay_from/2`, `Troupe.events_between/3`) asks here first for the events
  it needs, so none answers as if a log began at seq 1 when it did not.

  A behaviour rather than a call, as `Troupe.Session.Usage.Sink` is: a pod configures the
  reader as `:history_source`, and with none configured, as on a laptop, every log on disk is
  whole and nothing is asked.
  """

  defmodule Unreachable do
    @moduledoc "The earlier part of a log could not be fetched, so the read is not answered."
    defexception [:session_id, :reason]

    @impl Exception
    def message(%{session_id: session_id, reason: reason}),
      do: "the earlier history of #{session_id} could not be fetched: #{inspect(reason)}"
  end

  @doc "The first seq the session's log on disk holds: 1 for a whole log."
  @callback held_from(session_id :: String.t()) :: pos_integer()

  @doc "Make the session's log on disk hold every event from `seq` on, fetching what it lacks."
  @callback extend(session_id :: String.t(), seq :: pos_integer()) :: :ok | {:error, term()}

  @doc "The first seq the log on disk holds: 1 where no source is configured."
  @spec held_from(String.t()) :: pos_integer()
  def held_from(session_id) do
    case source() do
      nil -> 1
      source -> source.held_from(session_id)
    end
  end

  @doc """
  The log on disk holding every event from `seq` on: at once when it already does, else once
  the source has fetched what lies before its first.
  """
  @spec reach(String.t(), non_neg_integer()) :: :ok | {:error, term()}
  def reach(session_id, seq) do
    case source() do
      nil ->
        :ok

      source ->
        if max(seq, 1) >= source.held_from(session_id),
          do: :ok,
          else: source.extend(session_id, max(seq, 1))
    end
  end

  @doc "`reach/2`, raising `Unreachable` when the earlier part could not be fetched."
  @spec reach!(String.t(), non_neg_integer()) :: :ok
  def reach!(session_id, seq) do
    case reach(session_id, seq) do
      :ok -> :ok
      {:error, reason} -> raise Unreachable, session_id: session_id, reason: reason
    end
  end

  defp source, do: Application.get_env(:troupe_core, :history_source)
end
