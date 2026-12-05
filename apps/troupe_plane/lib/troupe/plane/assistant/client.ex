defmodule Troupe.Plane.Assistant.Client do
  @moduledoc """
  The one HTTP call the plane makes to a model: OpenAI's Chat Completions, not streamed,
  answering JSON to a schema the caller gives.

  The smallest thing that makes that call, written in the plane's own words: the plane
  does not depend on the core at run time, and this is not a copy of the core's adapters.
  A gateway, OpenAI, Ollama, OpenRouter, Azure OpenAI and Gemini's OpenAI endpoint are all
  reached this way; a provider that speaks only its own API is reached through a gateway.

  ## What goes out

    * To the type's address, or the `base_url` set: `/v1/chat/completions` joined as the
      types expect it (Gemini's root carries its own version; Azure's has the deployment,
      which is the model, and an `api-version` in it).
    * The key in the type's header: Azure's `api-key` unless `bearer` is asked for, a
      bearer token everywhere else, none where there is no key.
    * `User-Agent: troupe-plane/<version>` on every request. To a gateway, an `openai`
      provider at a `base_url`, LiteLLM's `metadata.tags` and `metadata.spend_logs_metadata`
      naming `troupe-plane`, the version and the purpose; a provider's own API gets the
      User-Agent alone.
    * `response_format` with the schema, and the schema in the instructions as well. A
      provider that refuses the request with a 400 is asked once more without it, and the
      answer is parsed and held to the schema whatever the provider did.

  Through `Troupe.Plane.Triggers.Notify.request/2`, so the address is held to everything a
  trigger's `notify_url` is, at the moment of sending: absolute, not loopback, link-local,
  unspecified or a metadata address by name and by every address the name answers, the
  request sent to the address that passed, no redirect followed.

  One timeout, sixty seconds. One retry on a 429 or a 5xx, a moment later.
  The cost is the gateway's: `usage.cost` in the answer, else its `x-litellm-response-cost`
  header, read whatever the type, else none and the call is unpriced. No price table.

  The key goes in one header and nowhere else: never into an error, a log line or a row.
  """

  alias Troupe.Plane.Assistant.Schema
  alias Troupe.Plane.Build
  alias Troupe.Plane.Triggers.Notify
  alias Troupe.Protocol.ProviderTypes

  require Logger

  @timeout 60_000
  @azure_api_version "2024-10-21"

  @typedoc "Where and how to ask: the settings and the deployment's key."
  @type config :: %{
          provider: atom(),
          base_url: String.t() | nil,
          auth: :api_key | :bearer,
          model: String.t(),
          key: String.t() | nil
        }

  @typedoc "What to ask: the purpose's name, its instructions, its schema and the input."
  @type ask :: %{purpose: String.t(), instructions: String.t(), schema: map(), input: map()}

  @type class :: :provider_refused | :provider_unreachable | :malformed_answer

  @doc "The timeout of one request, in milliseconds."
  @spec timeout() :: pos_integer()
  def timeout, do: @timeout

  @doc """
  Ask once, with at most the one retry each kind of failure is allowed. Answers the parsed
  answer and what the call was, or the class of the failure and what the call was; the
  call is `%{model, input_tokens, output_tokens, cost_micros, priced, request_id,
  duration_ms, outcome}`, a row's worth.
  """
  @spec call(config(), ask()) :: {:ok, map(), map()} | {:error, class(), map()}
  def call(config, ask) do
    started = System.monotonic_time(:millisecond)
    result = attempt(config, ask, %{format: true, retried: false})
    duration = System.monotonic_time(:millisecond) - started

    case result do
      {:ok, answer, call} -> {:ok, answer, Map.put(call, :duration_ms, duration)}
      {:error, class, call} -> {:error, class, Map.put(call, :duration_ms, duration)}
    end
  end

  defp attempt(config, ask, state) do
    case send_request(config, ask, state.format) do
      {:ok, %{status: status} = response} when status in 200..299 ->
        answered(config, ask, response, state)

      {:ok, %{status: 400}} when state.format ->
        attempt(config, ask, %{state | format: false})

      {:ok, %{status: status}} when (status == 429 or status >= 500) and not state.retried ->
        Process.sleep(Application.get_env(:troupe_plane, :assistant_retry_ms, 1_000))
        attempt(config, ask, %{state | retried: true})

      {:ok, %{status: status}} when status >= 500 ->
        failed(:provider_unreachable, "answered #{status}", config, ask, state)

      {:ok, %{status: status}} ->
        failed(:provider_refused, "answered #{status}", config, ask, state)

      {:error, reason} ->
        failed(:provider_unreachable, reason, config, ask, state)
    end
  end

  defp answered(config, ask, response, state) do
    body = decoded(response.body)
    call = usage(config, response, body)

    case parse(body, ask.schema) do
      {:ok, answer} ->
        {:ok, answer, Map.put(call, :outcome, outcome("answered", state))}

      :error ->
        Logger.warning(
          "troupe plane: the assistant's #{ask.purpose} answer does not hold to its schema"
        )

        {:error, :malformed_answer, Map.put(call, :outcome, outcome("malformed", state))}
    end
  end

  # Only the status or the refusal Notify words, which name an address and never a header.
  defp failed(class, reason, config, ask, state) do
    Logger.warning("troupe plane: the assistant's #{ask.purpose} call failed: #{reason}")

    word = if class == :provider_refused, do: "refused", else: "unreachable"
    {:error, class, Map.put(empty(config), :outcome, outcome(word, state))}
  end

  defp outcome(word, state) do
    word
    |> then(&if(state.format, do: &1, else: &1 <> "_unformatted"))
    |> then(&if(state.retried, do: &1 <> "_retried", else: &1))
  end

  # -- the request --------------------------------------------------------------

  defp send_request(config, ask, format?) do
    Notify.request(url(config),
      method: :post,
      headers: headers(config),
      json: body(config, ask, format?),
      receive_timeout: @timeout
    )
  end

  @doc "Where a provider's chat completion is, from its type and the base URL set."
  @spec url(config()) :: String.t()
  def url(%{provider: :azure_openai} = config) do
    resource = config |> base() |> String.replace_suffix("/openai", "")

    resource <>
      "/openai/deployments/" <>
      URI.encode(config.model, &URI.char_unreserved?/1) <>
      "/chat/completions?api-version=" <> @azure_api_version
  end

  def url(%{provider: :gemini} = config), do: base(config) <> "/chat/completions"

  def url(config) do
    base = base(config)

    if String.ends_with?(base, "/v1"),
      do: base <> "/chat/completions",
      else: base <> "/v1/chat/completions"
  end

  defp base(config) do
    case present(config.base_url) do
      nil -> (ProviderTypes.fetch(config.provider) || %{default_url: nil}).default_url || ""
      url -> url
    end
    |> String.trim_trailing("/")
  end

  @doc "Whether a call goes to a gateway: an `openai` provider at a base URL of its own."
  @spec gateway?(config()) :: boolean()
  def gateway?(config), do: config.provider == :openai and present(config.base_url) != nil

  defp headers(config) do
    [{"user-agent", "troupe-plane/" <> Build.version()} | key_header(config)]
  end

  defp key_header(%{key: key}) when key in [nil, ""], do: []

  defp key_header(%{provider: :azure_openai, auth: :api_key, key: key}),
    do: [{"api-key", key}]

  defp key_header(%{key: key}), do: [{"authorization", "Bearer " <> key}]

  defp body(config, ask, format?) do
    schema = Jason.encode!(ask.schema)

    %{
      model: config.model,
      messages: [
        %{
          role: "system",
          content:
            ask.instructions <>
              "\n\nAnswer with one JSON object and nothing else. It must hold to this JSON schema:\n" <>
              schema
        },
        %{role: "user", content: Jason.encode!(ask.input)}
      ]
    }
    |> then(
      &if format?,
        do:
          Map.put(&1, :response_format, %{
            type: "json_schema",
            json_schema: %{name: ask.purpose, schema: ask.schema, strict: true}
          }),
        else: &1
    )
    |> then(&if gateway?(config), do: Map.put(&1, :metadata, metadata(ask)), else: &1)
  end

  # LiteLLM's: tags it puts on the spend log, and metadata it keeps beside the request id.
  defp metadata(ask) do
    version = Build.version()

    %{
      tags: ["troupe-plane", "troupe-plane-" <> version, "troupe-plane-" <> ask.purpose],
      spend_logs_metadata: %{client: "troupe-plane", version: version, purpose: ask.purpose}
    }
  end

  # -- the answer ---------------------------------------------------------------

  defp decoded(body) when is_map(body), do: body

  defp decoded(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, map} when is_map(map) -> map
      _other -> %{}
    end
  end

  defp decoded(_body), do: %{}

  defp parse(body, schema) do
    with [%{"message" => %{"content" => content}} | _rest] when is_binary(content) <-
           body["choices"],
         {:ok, answer} <- Jason.decode(unfenced(content)),
         :ok <- Schema.check(answer, schema) do
      {:ok, answer}
    else
      _other -> :error
    end
  end

  # A model asked without `response_format` may wrap its JSON in a Markdown fence.
  defp unfenced(content) do
    case Regex.run(~r/\A\s*```(?:json)?\s*(.*?)\s*```\s*\z/s, content) do
      [_whole, inner] -> inner
      nil -> content
    end
  end

  defp usage(config, response, body) do
    tokens = if is_map(body["usage"]), do: body["usage"], else: %{}
    cost = micros(tokens["cost"]) || micros(header(response, "x-litellm-response-cost"))

    %{
      model: string(body["model"]) || config.model,
      input_tokens: count(tokens["prompt_tokens"]),
      output_tokens: count(tokens["completion_tokens"]),
      cost_micros: cost || 0,
      priced: cost != nil,
      request_id:
        header(response, "x-litellm-call-id") || header(response, "x-request-id") ||
          string(body["id"])
    }
  end

  defp empty(config) do
    %{
      model: config.model,
      input_tokens: 0,
      output_tokens: 0,
      cost_micros: 0,
      priced: false,
      request_id: nil
    }
  end

  defp header(%{headers: headers}, name) do
    case Map.get(headers, name) do
      [value | _rest] -> value
      _none -> nil
    end
  end

  defp count(n) when is_integer(n) and n >= 0, do: n
  defp count(_other), do: 0

  defp string(s) when is_binary(s) and s != "", do: s
  defp string(_other), do: nil

  defp present(s) when is_binary(s) do
    case String.trim(s) do
      "" -> nil
      s -> s
    end
  end

  defp present(_other), do: nil

  @doc """
  A cost in dollars as millionths: integer arithmetic on the digits, never a float, six
  places kept and the rest cut. A JSON number is read as the shortest decimal that writes
  it; `1.05e-05` as the decimal it is. `nil` for anything that is not a cost.
  """
  @spec micros(term()) :: non_neg_integer() | nil
  def micros(n) when is_integer(n), do: max(n, 0) * 1_000_000
  def micros(n) when is_float(n), do: n |> Float.to_string() |> micros()

  def micros(text) when is_binary(text) do
    number = ~r/\A(?<sign>[+-]?)(?<whole>\d*)(?:\.(?<fraction>\d*))?(?:e(?<exponent>[+-]?\d+))?\z/

    case Regex.named_captures(number, String.downcase(String.trim(text))) do
      %{"whole" => whole, "fraction" => fraction} = parts when whole != "" or fraction != "" ->
        # The digits with a zero after them, so that "5." and ".5" are numbers too.
        digits = String.to_integer(whole <> fraction <> "0")
        shift = exponent(parts["exponent"]) - String.length(fraction) - 1 + 6

        value = if shift >= 0, do: digits * pow10(shift), else: div(digits, pow10(-shift))
        if parts["sign"] == "-", do: 0, else: value

      _other ->
        nil
    end
  end

  def micros(_other), do: nil

  defp exponent(""), do: 0
  defp exponent(e), do: String.to_integer(e)

  defp pow10(n), do: Integer.pow(10, n)
end
