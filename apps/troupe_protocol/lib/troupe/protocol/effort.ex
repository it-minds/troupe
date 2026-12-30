defmodule Troupe.Protocol.Effort do
  @moduledoc """
  The reasoning effort a model call may ask for: the words, their one order, and what a
  ceiling does to what was asked.

  Here because the core holds every call to it and the plane orders two profiles by it.

  The order is `none < minimal < low < medium < high < xhigh < max`. An effort is one of
  those words, `off` (which reads as `none`), a number of tokens written as a string, or a
  word a gateway made up, which nothing places.
  """

  @words ~w(none minimal low medium high xhigh max)

  # The tokens a word gives the thinking, which is what a number of tokens is compared
  # with. `xhigh` and `max` take the same room and differ only as words.
  @rooms %{
    "minimal" => 1_024,
    "low" => 4_096,
    "medium" => 8_192,
    "high" => 16_384,
    "xhigh" => 32_768,
    "max" => 32_768
  }

  # A budget a provider takes is at least this.
  @least 1_024

  @doc "The words, lowest first."
  @spec words() :: [String.t()]
  def words, do: @words

  @doc "The words, loosest first: the order a ceiling's list is read in."
  @spec loosest_first() :: [String.t()]
  def loosest_first, do: Enum.reverse(@words)

  @doc """
  The tokens a configured effort gives the thinking: the budget itself for a number of
  tokens, `nil` where it asks for none.
  """
  @spec room(String.t() | nil) :: pos_integer() | nil
  def room(effort) when effort in [nil, "none", "off"], do: nil
  def room(word) when is_map_key(@rooms, word), do: Map.fetch!(@rooms, word)

  def room(other) when is_binary(other) do
    case Integer.parse(other) do
      {n, ""} when n >= @least -> n
      _ -> nil
    end
  end

  @doc """
  Where an effort stands among the words: a number of tokens stands at the first word whose
  room holds it, and a word nothing places stands above them all. `nil` for `nil`.
  """
  @spec rank(String.t() | nil) :: non_neg_integer() | nil
  def rank(nil), do: nil
  def rank("off"), do: 0

  def rank(effort) when is_binary(effort) do
    case Enum.find_index(@words, &(&1 == effort)) do
      nil -> number_rank(effort)
      index -> index
    end
  end

  defp number_rank(effort) do
    case Integer.parse(effort) do
      {n, ""} ->
        Enum.find_index(@words, &(Map.get(@rooms, &1, 0) >= n)) || length(@words) - 1

      _ ->
        length(@words)
    end
  end

  @doc "Whether `a` asks for more than `b`."
  @spec higher?(String.t() | nil, String.t() | nil) :: boolean()
  def higher?(nil, _b), do: false
  def higher?(_a, nil), do: false

  def higher?(a, b) do
    case {Integer.parse(a), Integer.parse(b)} do
      {{n, ""}, {m, ""}} -> n > m
      _ -> rank(a) > rank(b)
    end
  end

  @doc "The lower of two words; where they ask for the same, the first."
  @spec lower(String.t(), String.t()) :: String.t()
  def lower(a, b), do: if(higher?(a, b), do: b, else: a)

  @doc """
  What `asked` is held to under `ceiling`. `nil` stays `nil`, and `max` (or no ceiling)
  holds nothing. A number of tokens stays a number, held to the tokens the ceiling's word
  stands for, and `none` where the ceiling is `none`. A word nothing places becomes the
  ceiling's, since nothing says where it lies.
  """
  @spec hold(String.t() | nil, String.t() | nil) :: String.t() | nil
  def hold(nil, _ceiling), do: nil
  def hold(asked, ceiling) when ceiling in [nil, "max"], do: asked
  def hold(_asked, "none"), do: "none"

  def hold(asked, ceiling) when is_binary(asked) do
    cond do
      asked == "off" ->
        "none"

      asked in @words ->
        lower(asked, ceiling)

      match?({_n, ""}, Integer.parse(asked)) ->
        asked |> String.to_integer() |> held_number(ceiling)

      true ->
        ceiling
    end
  end

  defp held_number(asked, ceiling),
    do: asked |> min(Map.fetch!(@rooms, ceiling)) |> Integer.to_string()
end
