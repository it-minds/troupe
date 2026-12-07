defmodule Troupe.Client.NotWoken do
  @moduledoc """
  A pod session its pods could not wake (root #1459): the plane keeps what failed on its row
  (`activation_error`: `class`, `message`, `attempts`, `last_at`, `next_at`), tries it again
  with a wait that doubles up to ten minutes, and parks it read-only after three tries where
  another could not go differently.

  The line the session screen's status area says it in, the same the desktop app says under
  the session's head, and what `/retry` says; `/retry` is the desktop's Try again
  (`session.retry`).
  """

  @doc "The failure a plane's row or answer carries, or nil for none."
  @spec of(map() | nil) :: map() | nil
  def of(%{"activation_error" => %{"message" => message} = error}) when is_binary(message),
    do: error

  def of(_none), do: nil

  @doc """
  The line: what failed, how many times, and when the plane tries next, or, `parked`, that
  it is read-only now.
  """
  @spec line(map(), boolean(), DateTime.t()) :: String.t()
  def line(error, parked?, now \\ DateTime.utc_now())

  def line(%{"message" => message} = error, true, _now),
    do: "Could not wake: #{what(message)}. #{tried(error)}, and it is read-only now."

  def line(%{"message" => message} = error, false, now),
    do: "Could not wake: #{what(message)}. #{tried(error)}, next #{next(error["next_at"], now)}."

  @doc "What `/retry` says once the plane has tried it."
  @spec retried(:ok | {:waiting, String.t()}) :: String.t()
  def retried(:ok), do: "tried again; the session is awake"
  def retried({:waiting, line}), do: "tried again; #{line}"

  @doc "What `/retry` says of a session on this computer, which no plane wakes."
  @spec local() :: String.t()
  def local,
    do:
      "this session runs on this computer, which wakes it itself: /retry tries again a session " <>
        "on the platform its pods could not wake"

  @doc "What the plane's refusal of a retry says: its own words where it gave some."
  @spec refusal(map()) :: String.t()
  def refusal(%{data: %{"reason" => said}}) when is_binary(said), do: said
  def refusal(%{code: -32_601}), do: "this plane does not try a session again on request yet"
  def refusal(%{message: said}) when is_binary(said), do: said
  def refusal(other), do: inspect(other)

  defp what(message), do: String.trim_trailing(message, ".")

  defp tried(%{"attempts" => 1}), do: "Tried 1 time"
  defp tried(%{"attempts" => n}) when is_integer(n), do: "Tried #{n} times"
  defp tried(_error), do: "Tried"

  # How long until the next try, as `in 12 s`, `in 3 min`, `in 2 h`; `now` once it is due.
  defp next(at, now) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, at, _offset} -> until(ceil_seconds(DateTime.diff(at, now, :millisecond)))
      _unreadable -> "now"
    end
  end

  defp next(_none, _now), do: "now"

  defp ceil_seconds(ms), do: div(ms + 999, 1000)

  defp until(s) when s <= 0, do: "now"
  defp until(s) when s < 60, do: "in #{s} s"
  defp until(s) when s < 3600, do: "in #{div(s + 59, 60)} min"
  defp until(s) when s < 86_400, do: "in #{round(s / 3600)} h"
  defp until(s), do: "in #{round(s / 86_400)} days"
end
