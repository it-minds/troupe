defmodule Troupe.Plane.Assistant do
  @moduledoc """
  A model of the plane's own to ask: off until an administrator turns it on, keyed by the
  deployment, and spending on the deployment's key.

  Every model call before this was a session's, from a pod or a person's machine. This is
  the plane's: a small number of things the plane does for its administrators, before or
  beside any session, each a purpose (`Troupe.Plane.Assistant.Purpose`) with a switch of
  its own under `assistant`. The rule every purpose keeps is that the plane hands a model
  what the plane already holds, never a session's words, and no session reaches this
  model.

  ## Configured by settings, keyed by the deployment

  `assistant` turns it on; `assistant_provider` (a type that speaks OpenAI's Chat
  Completions, not `anthropic`), `assistant_base_url`, `assistant_auth` and
  `assistant_model` say what to ask. The key is `TROUPE_ASSISTANT_KEY`, read from the
  environment into `:assistant_key` and nowhere else: never a setting, never a row, never
  in a log line or an error. On with the key, the address or the model missing, every ask
  answers `assistant_not_configured` and the settings screen says which is missing.

  ## Every call is kept

  One row in `assistant_calls` per ask that reached for the provider, whatever happened
  (`Troupe.Plane.Assistant.Call`), removed past thirteen months. Not `usage_records`: a plane
  call is no team's or person's spend and no budget counts it. An ask refused before any
  request (off, not configured) writes none, and nor does an answer served again from the
  ten minutes a purpose's answer is kept.
  """

  import Ecto.Query

  alias Troupe.Plane.Assistant.{Answers, Call, Client, Purpose, UsageAnalysis}
  alias Troupe.Plane.{Ledger, Repo, Settings}
  alias Troupe.Protocol.{Error, ProviderTypes}

  @purposes [UsageAnalysis]

  @type class ::
          :assistant_off
          | :assistant_not_configured
          | :provider_refused
          | :provider_unreachable
          | :malformed_answer

  @doc "Every purpose there is, in the order the settings list their switches."
  @spec purposes() :: [module()]
  def purposes, do: @purposes

  @doc "The provider types it may be: those that speak OpenAI's Chat Completions."
  @spec providers() :: [atom()]
  def providers do
    for name <- ProviderTypes.named(), name != "anthropic", do: String.to_atom(name)
  end

  @doc "Whether the plane may ask its model at all."
  @spec on?() :: boolean()
  def on?, do: Settings.get("assistant") == true

  @doc "Whether the plane may ask its model for this purpose: both switches on."
  @spec on?(module()) :: boolean()
  def on?(purpose), do: on?() and Settings.get(Purpose.setting(purpose)) == true

  @doc "The names of the purposes that may be asked now; none while `assistant` is off."
  @spec asks() :: [String.t()]
  def asks, do: for(p <- @purposes, on?(p), do: p.name())

  @doc "What is missing for an ask to be made: the key, the address, the model."
  @spec missing() :: [:key | :url | :model]
  def missing do
    provider = Settings.get("assistant_provider")
    type = ProviderTypes.fetch(provider)

    [
      {:key, not keyless?(provider) and blank?(key())},
      # A type with no address of its own (Azure), or whose own is a person's machine
      # (Ollama at localhost, which the plane may not reach), needs one set.
      {:url,
       type != nil and type.url in [:required, :server] and
         blank?(Settings.get("assistant_base_url"))},
      {:model, blank?(Settings.get("assistant_model"))}
    ]
    |> Enum.filter(&elem(&1, 1))
    |> Enum.map(&elem(&1, 0))
  end

  @doc """
  What the settings screen says under the group: whether the deployment set a key, and,
  while `assistant` is on, what is missing. Never the key.
  """
  @spec note() :: String.t()
  def note do
    key = if blank?(key()), do: "Key: missing.", else: "Key: set."

    case {on?(), missing()} do
      {true, []} ->
        key <> " Every piece is there."

      {true, missing} ->
        key <>
          " Not configured: every ask answers so until " <>
          Enum.map_join(missing, ", ", &missing_words/1) <>
          " " <> if(length(missing) == 1, do: "is", else: "are") <> " set."

      {false, _missing} ->
        key
    end
  end

  defp missing_words(:key),
    do: "the key (TROUPE_ASSISTANT_KEY, from the chart's plane.assistant.secretName)"

  defp missing_words(:url), do: "the address (assistant_base_url)"
  defp missing_words(:model), do: "the model (assistant_model)"

  @doc """
  Ask the model for `purpose`, handing it what the purpose builds from `input`.

  `opts`: `:actor`, who asked (a subject, or `plane` where nobody did); `:cache`, a key under
  which the answer is kept ten minutes and served again without a call. Answers
  `{:ok, answer, usage}`, usage `%{model, cost_micros, priced, asked_at, ...}`, or
  `{:error, class}`, or the purpose's own refusal of its input.
  """
  @spec ask(module(), map(), keyword()) ::
          {:ok, map(), map()} | {:error, class()} | {:error, Error.t()}
  def ask(purpose, input, opts \\ []) do
    cache = Keyword.get(opts, :cache) && {purpose.name(), Keyword.fetch!(opts, :cache)}

    cond do
      not on?(purpose) ->
        {:error, :assistant_off}

      missing() != [] ->
        {:error, :assistant_not_configured}

      true ->
        case cache && Answers.fetch(cache) do
          {:ok, {answer, usage}} -> {:ok, answer, usage}
          _miss -> call(purpose, input, Keyword.get(opts, :actor, "plane"), cache)
        end
    end
  end

  defp call(purpose, input, actor, cache) do
    with {:ok, handed} <- purpose.input(input) do
      asked_at = DateTime.utc_now()

      ask = %{
        purpose: purpose.name(),
        instructions: purpose.instructions(),
        schema: purpose.schema(),
        input: handed
      }

      {result, row} =
        case Client.call(config(), ask) do
          {:ok, answer, row} -> {{:ok, answer}, row}
          {:error, class, row} -> {{:error, class}, row}
        end

      %Call{}
      |> Call.changeset(
        Map.merge(row, %{purpose: purpose.name(), actor: actor, occurred_at: asked_at})
      )
      |> Repo.insert!()

      answered(result, row, asked_at, cache)
    end
  end

  defp answered({:error, class}, _row, _asked_at, _cache), do: {:error, class}

  defp answered({:ok, answer}, row, asked_at, cache) do
    usage = row |> Map.take([:model, :cost_micros, :priced]) |> Map.put(:asked_at, asked_at)
    if cache, do: Answers.put(cache, {answer, usage})
    {:ok, answer, usage}
  end

  defp config do
    %{
      provider: Settings.get("assistant_provider"),
      base_url: Settings.get("assistant_base_url"),
      auth: Settings.get("assistant_auth"),
      model: Settings.get("assistant_model"),
      key: key()
    }
  end

  defp key, do: Application.get_env(:troupe_plane, :assistant_key)

  defp keyless?(provider), do: ProviderTypes.keyless?(provider)

  defp blank?(nil), do: true
  defp blank?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank?(_value), do: false

  @doc """
  The calendar month's calls in UTC: how many, what they cost, how many nobody priced, and
  since when. Zeros where there were none.
  """
  @spec month() :: %{
          calls: non_neg_integer(),
          cost_micros: non_neg_integer(),
          unpriced: non_neg_integer(),
          since: DateTime.t()
        }
  def month do
    since = Ledger.month_start()

    from(c in Call,
      where: c.occurred_at >= ^since,
      select: %{
        calls: count(c.id),
        cost_micros: type(coalesce(sum(c.cost_micros), 0), :integer),
        unpriced:
          type(coalesce(sum(fragment("CASE WHEN ? THEN 0 ELSE 1 END", c.priced)), 0), :integer)
      }
    )
    |> Repo.one()
    |> Map.put(:since, since)
  end

  @doc "Delete every call older than thirteen months, and say how many went."
  @spec sweep(DateTime.t()) :: non_neg_integer()
  def sweep(now \\ DateTime.utc_now()) do
    cutoff = DateTime.shift(now, month: -13)
    {deleted, _} = Repo.delete_all(from(c in Call, where: c.occurred_at < ^cutoff))
    deleted
  end

  @doc "A class as the admin API answers it: its name, and the sentence a console shows."
  @spec error(class()) :: Error.t()
  def error(class),
    do: Error.new(:unavailable, %{class: Atom.to_string(class), reason: sentence(class)})

  @doc "The sentence a person reads for a class."
  @spec sentence(class()) :: String.t()
  def sentence(:assistant_off),
    do:
      "The plane may not ask its model for this: assistant, or this purpose's switch, is off on Policy."

  def sentence(:assistant_not_configured),
    do:
      "The plane's model is not configured: " <>
        Enum.map_join(missing(), ", ", &missing_words/1) <> " missing. Policy says which."

  def sentence(:provider_refused),
    do:
      "The model's provider refused the request. Check the key, the model and the address on Policy."

  def sentence(:provider_unreachable),
    do:
      "The model's provider did not answer, or its address is one the plane may not reach. Try again in a moment."

  def sentence(:malformed_answer),
    do:
      "The model answered, but not in the shape asked for. Nothing was shown; try again, or choose another model."
end
