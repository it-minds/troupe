defmodule Troupe.Session.Actions do
  @moduledoc """
  The calls a session made, counted from its events by server and tool and by how each
  ended: what a trigger's run says it did, without an argument, a result or an error in it.

  Every agent's `tool_call_completed` is one call. It is `stopped` where the harness closed
  it itself, else `refused` where the gate refused it, else `failed` where it was not ok or
  a shell command its timeout killed, else `ok`. Read from the log, so a woken session
  counts the same again: an event at or before the last one counted is not counted twice.
  The first 100 pairs of server and tool are rows of their own; the rest are summed
  into one, `{"server": null, "tool": "*"}`.
  """

  alias Troupe.Protocol.{Event, Text}

  @max_rows 100
  # A name is the model's own words where it asks for a tool that is not there.
  @max_name 128
  @zero %{ok: 0, failed: 0, refused: 0, stopped: 0}

  defstruct seq: 0, order: [], rows: %{}, rest: nil

  @type t :: %__MODULE__{}

  @spec new() :: t()
  def new, do: %__MODULE__{}

  @spec fold([Event.t()]) :: t()
  def fold(events), do: Enum.reduce(events, new(), &count(&2, &1))

  @spec count(t(), Event.t()) :: t()
  def count(%__MODULE__{seq: last} = actions, %Event{
        type: "tool_call_completed",
        seq: seq,
        data: data
      })
      when not is_integer(seq) or seq > last do
    actions = if is_integer(seq), do: %{actions | seq: seq}, else: actions
    add(actions, where(data["name"]), how(data))
  end

  def count(%__MODULE__{} = actions, _event), do: actions

  @doc "The counts as they are said: one map per server and tool, in the order first seen."
  @spec rows(t()) :: [map()]
  def rows(%__MODULE__{} = actions) do
    rows = actions.order |> Enum.reverse() |> Enum.map(&row(&1, Map.fetch!(actions.rows, &1)))

    if actions.rest, do: rows ++ [row({nil, "*"}, actions.rest)], else: rows
  end

  defp row({server, tool}, counts) do
    %{
      "server" => server,
      "tool" => tool,
      "ok" => counts.ok,
      "failed" => counts.failed,
      "refused" => counts.refused,
      "stopped" => counts.stopped
    }
  end

  defp add(%{rows: rows} = actions, key, how) do
    cond do
      Map.has_key?(rows, key) ->
        %{actions | rows: Map.update!(rows, key, &bump(&1, how))}

      map_size(rows) < @max_rows ->
        %{actions | rows: Map.put(rows, key, bump(@zero, how)), order: [key | actions.order]}

      true ->
        %{actions | rest: bump(actions.rest || @zero, how)}
    end
  end

  defp bump(counts, how), do: Map.update!(counts, how, &(&1 + 1))

  defp how(%{"closed" => closed}) when is_binary(closed), do: :stopped
  defp how(%{"refused" => refused}) when is_binary(refused), do: :refused
  defp how(%{"ok" => false}), do: :failed
  defp how(%{"timed_out" => true}), do: :failed
  defp how(_data), do: :ok

  defp where(name) do
    case String.split(to_string(name), ".", parts: 3) do
      [kind, server, tool] when kind in ["mcp", "client"] -> {cut(server), cut(tool)}
      _built_in -> {nil, cut(to_string(name))}
    end
  end

  defp cut(text), do: Text.cut(text, @max_name)
end
