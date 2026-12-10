defmodule Troupe.LLM.Progress do
  @moduledoc """
  How far the answer to one model call had come: whether its status and headers arrived,
  how many bytes of its body followed, and when the first and the last of them came.

  The call's task writes it as the answer arrives and the agent reads it once the call
  has ended, however it ended: a call the agent gives up on is stopped by ending that
  task, which takes the task's own state with it, so what it had received is kept in an
  `:atomics` the agent made and handed over with the request. Counting a chunk costs the
  task no message to the agent.

  Each attempt of a call starts from nothing (`attempt/1`): what a failed call says it
  received is what its last attempt did. An adapter that sends no HTTP request, the
  `fake` provider's, never begins an attempt, and nothing is said of it. Nothing of the
  answer's content is kept.
  """

  @sent 1
  @headers 2
  @bytes 3
  @first 4
  @last 5

  @opaque t :: :atomics.atomics_ref()

  @doc "A new record, for one call."
  @spec new() :: t()
  def new, do: :atomics.new(5, signed: true)

  @doc "An attempt of the call is about to be sent: nothing of it has come yet."
  @spec attempt(t() | nil) :: :ok
  def attempt(nil), do: :ok

  def attempt(progress) do
    Enum.each([@headers, @bytes, @first, @last], &:atomics.put(progress, &1, 0))
    :atomics.put(progress, @sent, 1)
  end

  @doc "The answer's status and headers arrived."
  @spec headers(t() | nil) :: :ok
  def headers(nil), do: :ok
  def headers(progress), do: :atomics.put(progress, @headers, 1)

  @doc "A piece of the answer's body arrived, `size` bytes of it."
  @spec body(t() | nil, non_neg_integer()) :: :ok
  def body(nil, _size), do: :ok

  def body(progress, size) do
    now = System.system_time(:millisecond)
    :atomics.add(progress, @bytes, size)
    _ = :atomics.compare_exchange(progress, @first, 0, now)
    :atomics.put(progress, @last, now)
  end

  @doc """
  What the call had received, in the words an `llm_error` says it with: `received` is
  `none` (not a byte), `headers` (a status and headers and nothing after) or `body`, with
  `bytes`, `seconds` from the first byte of the body to the last, and `last_byte_at`.
  Empty where no attempt was sent.
  """
  @spec read(t() | nil) :: map()
  def read(nil), do: %{}

  def read(progress) do
    case {:atomics.get(progress, @sent), :atomics.get(progress, @headers),
          :atomics.get(progress, @bytes)} do
      {0, _headers, _bytes} ->
        %{}

      {_sent, 0, 0} ->
        %{"received" => "none"}

      {_sent, _headers, 0} ->
        %{"received" => "headers"}

      {_sent, _headers, bytes} ->
        first = :atomics.get(progress, @first)
        last = :atomics.get(progress, @last)

        %{
          "received" => "body",
          "bytes" => bytes,
          "seconds" => Float.round((last - first) / 1000, 1),
          "last_byte_at" => last |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
        }
    end
  end
end
