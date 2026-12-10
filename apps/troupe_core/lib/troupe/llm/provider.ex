defmodule Troupe.LLM.Provider do
  @moduledoc """
  What an LLM adapter must do.

  `stream/3` runs inside a task under the calling agent's `Agent.Tasks` supervisor.
  It sends `{:llm_delta, ref, delta}` zero or more times, then exactly one
  `{:llm_done, ref, response}` or `{:llm_error, ref, reason}`. Retries on 429 and 5xx
  happen inside the task; the agent only ever sees a final outcome. Along the way it
  sends `{:llm_usage, ref, usage}` whenever the provider has reported usage, the running
  total so far, which is what a call the agent stops before it answers is counted as.
  An HTTP adapter also sends `{:llm_first_byte, ref}` and
  `{:llm_headers, ref, gateway}` as a response's status and headers arrive, whatever its
  status (`request/4`): the agent's first-byte limit is about a host that says nothing,
  and a 429 being retried is a host that answered.

  Because the task is supervised by the agent, an agent that dies takes its in-flight
  request with it — cancellation needs no cooperation from the adapter. An agent that
  gives up on a call, at its timeout or on a cancel, ends the task, which closes the
  request.
  """

  alias Troupe.Config
  alias Troupe.LLM.{Gateway, Progress, ProviderType, Request}
  alias Troupe.Protocol.Words

  @callback stream(Request.t(), reply_to :: pid(), ref :: reference()) :: :ok

  @doc """
  What an organisation's enforced `max_tokens` (`Request.ceiling`) leaves of the thinking
  the request's reasoning effort asks for, where it leaves less: the tokens asked for and
  those given, 0 where thinking is off for the request. Only an adapter that raises the
  output cap to hold the thinking has anything to say: one whose reasoning spends from
  the cap it was given, as an OpenAI-compatible server's does, leaves it out.
  """
  @callback thinking_held(Request.t()) :: %{asked: pos_integer(), given: non_neg_integer()} | nil
  @optional_callbacks thinking_held: 1

  @doc "`thinking_held/1` of `adapter` for `request`, or `nil` where the adapter has none."
  @spec thinking_held(module(), Request.t()) ::
          %{asked: pos_integer(), given: non_neg_integer()} | nil
  def thinking_held(adapter, %Request{} = request) do
    if Code.ensure_loaded?(adapter) and function_exported?(adapter, :thinking_held, 1),
      do: adapter.thinking_held(request)
  end

  @doc """
  Run one request in a task under `task_sup`, monitored by the caller.

  Returns the monitor reference; the same ref tags every message the task sends, so
  the agent matches `{:llm_delta, ref, _}` and `{:DOWN, ref, ...}` with one binding.
  """
  @spec start_stream(Supervisor.supervisor(), module(), Request.t(), pid()) :: reference()
  def start_stream(task_sup, provider, %Request{} = request, reply_to) do
    ref = make_ref()

    {:ok, pid} =
      Task.Supervisor.start_child(task_sup, fn ->
        provider.stream(request, reply_to, ref)
      end)

    # Monitoring by the task pid but tagging messages with our own ref would give two
    # identifiers to correlate; instead the agent tracks both and matches on either.
    Process.monitor(pid)
    send(reply_to, {:llm_stream_started, ref, pid})
    ref
  end

  @doc """
  Retry helper shared by the HTTP adapters.

  Retries on 429 and 5xx with exponential backoff and full jitter, which spreads a
  thundering herd of parallel subagents hitting the same rate limit. `fun` answers
  `{:retry, reason}` or `{:retry, reason, hint_ms}`; the hint is what a `retry-after`
  header said. A status's reason is `{:http_status, status, detail}`, with what the
  provider said, so the failure the retries outlast is said in its words (Decision 805).

  A rate limit is a wait, not a failure, so it is not treated like one (Decision 659): a
  429 gets more attempts than anything else, and when the response said how long to wait
  that is what is waited — instead of the ~40 s of total backoff that would end a
  three-hour session over a one-minute organisation limit.
  """
  @spec with_retries(
          (-> {:ok, term()} | {:error, term()} | {:retry, term()} | {:retry, term(), pos_integer() | nil}),
          non_neg_integer()
        ) ::
          {:ok, term()} | {:error, term()}
  def with_retries(fun, max_retries) do
    do_retry(fun, 0, max_retries)
  end

  @doc """
  An HTTP adapter's `stream/3`: `attempt` run under `with_retries/2`, and `reply_to` told
  how it ended, `{:llm_done, ref, response}` or `{:llm_error, ref, reason}`.
  """
  @spec reply(pid(), reference(), non_neg_integer(), (-> term())) :: :ok
  def reply(reply_to, ref, max_retries, attempt) do
    case with_retries(attempt, max_retries) do
      {:ok, response} -> send(reply_to, {:llm_done, ref, response})
      {:error, reason} -> send(reply_to, {:llm_error, ref, reason})
    end

    :ok
  end

  # How long a single wait may be: longer than a provider's own rate-limit window would
  # be, and well under the receive timeout of the call it precedes.
  @max_backoff_ms 120_000
  @rate_limit_retries 7

  defp do_retry(fun, attempt, max_retries) do
    case fun.() do
      {:retry, reason} -> retry(fun, attempt, max_retries, reason, nil)
      {:retry, reason, hint_ms} -> retry(fun, attempt, max_retries, reason, hint_ms)
      other -> other
    end
  end

  defp retry(fun, attempt, max_retries, reason, hint_ms) do
    if attempt >= retries_for(max_retries, reason) do
      {:error, {:retries_exhausted, reason}}
    else
      wait = backoff_ms(attempt, hint_ms)

      # Inside the call, so the log never sees it; said here for whoever counts a run's
      # retries, as `troupe bench --live` does (Decision 773).
      :telemetry.execute(
        [:troupe, :llm, :retry],
        %{attempt: attempt + 1, wait_ms: wait},
        %{reason: reason}
      )

      Process.sleep(wait)
      do_retry(fun, attempt + 1, max_retries)
    end
  end

  defp retries_for(max_retries, {:http_status, 429, _said}),
    do: max(max_retries, @rate_limit_retries)

  defp retries_for(max_retries, _reason), do: max_retries

  @doc false
  @spec backoff_ms(non_neg_integer(), pos_integer() | nil) :: pos_integer()
  def backoff_ms(attempt, hint_ms \\ nil)

  def backoff_ms(_attempt, hint_ms) when is_integer(hint_ms) and hint_ms > 0 do
    min(hint_ms, @max_backoff_ms) + :rand.uniform(1_000)
  end

  def backoff_ms(attempt, _hint_ms) do
    base = min(500 * Integer.pow(2, attempt), 20_000)
    1 + :rand.uniform(base)
  end

  @doc """
  What a `retry-after` header asks for, in milliseconds, or `nil` when there is none the
  policy can use. Takes headers as Req hands them over (lowercase name to a list of
  values) or as a list of pairs. Only the delay-in-seconds form is read; the HTTP-date
  form is rare from a model provider and the default backoff covers it.
  """
  @spec retry_after_ms(map() | [{String.t(), String.t() | [String.t()]}]) :: pos_integer() | nil
  def retry_after_ms(headers) do
    value =
      case headers do
        %{} = map -> map |> Map.get("retry-after") |> List.wrap() |> List.first()
        list when is_list(list) -> retry_after_value(list)
        _other -> nil
      end

    case is_binary(value) && Integer.parse(String.trim(value)) do
      {seconds, _rest} when seconds > 0 -> seconds * 1_000
      _other -> nil
    end
  end

  defp retry_after_value(pairs) do
    Enum.find_value(pairs, fn {name, value} ->
      if String.downcase(to_string(name)) == "retry-after", do: value |> List.wrap() |> List.first()
    end)
  end

  @doc """
  Send an HTTP adapter's request and read its answer as `Req.request/1` would with the
  request's `into: fun`: every chunk of the body, whatever the status, handed to the
  function in turn, and the response it leaves returned. A transport that fails part-way
  is `{:error, %Req.TransportError{}}`, as Req says it.

  Two things besides. The request goes with this system's name for the call, as
  `x-request-id` (`Request.request_id`, or a new one where it has none), which a gateway
  can be searched by when nothing came back. And the answer is read from the moment its
  status and headers arrive, not its first chunk: the agent is told then (`first_byte/3`),
  with what the headers said of the gateway, and how far the body got is kept in the
  request's `Troupe.LLM.Progress`, so a call that stalls after its headers, or part-way,
  still has the gateway's id and says how far it came when the agent gives it up.
  """
  @spec request(Req.Request.t(), Request.t(), pid(), reference()) ::
          {:ok, Req.Response.t()} | {:error, Exception.t()}
  def request(%Req.Request{into: into} = req, %Request{} = request, reply_to, ref)
      when is_function(into, 2) do
    Progress.attempt(request.progress)

    req =
      req
      |> Req.Request.put_header("x-request-id", request.request_id || Request.new_id())
      |> Map.put(:into, :self)

    case Req.request(req) do
      {:ok, %Req.Response{} = response} ->
        Progress.headers(request.progress)
        first_byte(response, reply_to, ref)
        read_body(response, req, into, request.progress)

      {:error, _exception} = failed ->
        failed
    end
  end

  # The body as Req's `into: fun` reads it: the chunks in order, `{req, resp}` threaded
  # through, the response starting with an empty body. An exception the transport raised
  # is the error Req would have returned; one the adapter's own function raised is not
  # the transport's, and goes on.
  defp read_body(%Req.Response{body: %Req.Response.Async{} = async} = response, req, into, progress) do
    {_req, response} =
      Enum.reduce_while(async, {req, %{response | body: ""}}, fn chunk, acc ->
        Progress.body(progress, byte_size(chunk))
        into.({:data, chunk}, acc)
      end)

    {:ok, response}
  rescue
    exception -> transport_failed(exception, __STACKTRACE__)
  end

  defp read_body(%Req.Response{} = response, _req, _into, _progress), do: {:ok, response}

  defp transport_failed(%module{reason: reason}, _stacktrace)
       when module in [Mint.TransportError, Req.TransportError, Finch.TransportError],
       do: {:error, %Req.TransportError{reason: reason}}

  defp transport_failed(%module{reason: reason}, _stacktrace)
       when module in [Mint.HTTPError, Req.HTTPError, Finch.HTTPError],
       do: {:error, %Req.HTTPError{protocol: :http1, reason: reason}}

  defp transport_failed(exception, stacktrace), do: reraise(exception, stacktrace)

  @doc """
  Tell the agent a response has begun, once per response, as its status and headers
  arrive and before any chunk of its body is read, so the message precedes any delta or
  usage report made from it: `{:llm_first_byte, ref}`, whatever the status, and
  `{:llm_headers, ref, gateway}`, what the headers said of the gateway in front of the
  provider (`Troupe.LLM.Gateway`). A retried request says both again; the agent, whose
  first-byte timer is already cancelled, keeps the later gateway.
  """
  @spec first_byte(Req.Response.t(), pid(), reference()) :: :ok
  def first_byte(%Req.Response{} = response, reply_to, ref) do
    send(reply_to, {:llm_first_byte, ref})
    send(reply_to, {:llm_headers, ref, Gateway.from_headers(response.headers)})
    :ok
  end

  # More than any provider's error, and a bound on a proxy's page.
  @error_body_limit 65_536

  @doc """
  Keep a piece of a response that is not the event stream, for the adapter to read as the
  provider's error once it has all of it (Decision 791).

  Req hands the body of every response to an adapter's `into` function, whatever its
  status, so that is where an error's body arrives; fed to the event-stream parser, it was
  lost, and a context overflow read as a bare 400.
  """
  @spec collect_error(Req.Response.t(), binary()) :: Req.Response.t()
  def collect_error(%Req.Response{body: body} = response, chunk)
      when is_binary(body) and byte_size(body) < @error_body_limit,
      do: %{response | body: body <> chunk}

  def collect_error(%Req.Response{} = response, _chunk), do: response

  @doc """
  What a provider said about a failed request, as the sentence a person reads carries it
  (Decision 791): trimmed, and with the key the request was sent with masked. A provider,
  or a gateway in front of one, may say a key it refused back in its message, and the
  sentence goes into the session's log and into the conversation, and so to the provider
  again. A key shorter than eight characters is a placeholder a local server takes, such
  as vLLM's `EMPTY`, and masking it would only garble the message.
  """
  @spec error_text(String.t(), String.t() | nil) :: String.t()
  def error_text(text, key) when is_binary(key) and byte_size(key) >= 8,
    do: text |> String.replace(key, Config.mask(key)) |> String.trim()

  def error_text(text, _key), do: String.trim(text)

  @doc """
  Names what a provider failure actually was, so the agent can act on it (Decision 659).

  Every non-retryable 4xx reached the agent as the same opaque term, which made a blown
  context window — recoverable: compact and send the turn again — indistinguishable from
  a typo in a model name, which nothing in the harness can recover. Only
  `:context_overflow` changes control flow; the rest exist so the `llm_error` a person
  reads says something they can act on.
  """
  @spec classify(term()) ::
          {:context_overflow, String.t()}
          | {:auth, String.t()}
          | {:model_not_found, String.t()}
          | {:rate_limited, String.t()}
          | term()
  def classify({:retries_exhausted, {:http_status, 429, detail}}),
    do: {:rate_limited, text(detail)}

  def classify({:http_status, 400, detail}) do
    text = text(detail)
    if context_error?(text), do: {:context_overflow, text}, else: {:http_status, 400, detail}
  end

  def classify({:http_status, status, detail}) when status in [401, 403], do: {:auth, text(detail)}
  def classify({:http_status, 404, detail}), do: {:model_not_found, text(detail)}
  def classify(other), do: other

  # Both providers say this in prose and neither gives it a code of its own.
  @context_patterns [
    "context length",
    "context window",
    "context_length",
    "prompt is too long",
    "too many tokens",
    "maximum context",
    "input length and `max_tokens` exceed",
    "exceeds the maximum"
  ]

  defp context_error?(text) do
    down = String.downcase(text)
    Enum.any?(@context_patterns, &String.contains?(down, &1))
  end

  @doc "A provider failure as one sentence a person reads, and a model can act on."
  @spec describe_error(term()) :: String.t()
  def describe_error(reason), do: reason |> classify() |> sentence()

  defp sentence({:context_overflow, detail}),
    do: "the conversation no longer fits the model's context window" <> detail(detail)

  defp sentence({:auth, detail}), do: "the provider rejected the credentials" <> detail(detail)
  defp sentence({:model_not_found, detail}), do: "the provider does not know that model" <> detail(detail)

  defp sentence({:rate_limited, detail}),
    do: "rate limited, and the backoff ran out before the limit lifted" <> detail(detail)

  # The last failure, said as it would be had it not been retried: a status with the
  # provider's words, a transport error as it came (Decision 805).
  defp sentence({:retries_exhausted, inner}), do: "gave up after retrying: " <> sentence(inner)
  defp sentence({:http_status, status, detail}), do: "the provider answered #{status}" <> detail(detail)

  # A 400 about the thinking a reasoning effort asked for, already said by the adapter in
  # words that name the setting (Decision 780).
  defp sentence({:thinking_refused, what, detail}), do: what <> detail(detail)
  defp sentence({:api_error, message}), do: "the provider reported an error" <> detail(message)
  defp sentence(:missing_api_key), do: "no API key is configured for the provider"
  defp sentence({:refused, why}) when is_binary(why), do: why
  defp sentence({:timeout, _ms}), do: "the model did not answer in time"

  # Nothing came, not a byte: the host, not the model, is the usual reason, and `troupe
  # doctor` tries the same host with the smallest request it takes.
  defp sentence({:first_byte, host, ms}) do
    "the model at #{host} sent nothing for #{Words.duration(ms)}: the address, the key or a proxy " <>
      "between here and there is the usual reason; `troupe doctor` tries a small request"
  end

  defp sentence({:transport, reason}), do: "the connection to the provider failed" <> detail(transport(reason))
  defp sentence(other), do: inspect(other)

  defp transport(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp transport(reason), do: inspect(reason)

  defp text(detail) when is_binary(detail), do: detail
  defp text(detail), do: inspect(detail)

  defp detail(nil), do: ""
  defp detail(""), do: ""
  defp detail(detail), do: " (" <> String.slice(text(detail), 0, 200) <> ")"

  @doc """
  Every provider name a config may use: the types of `Troupe.LLM.ProviderType`. A
  gateway that speaks the OpenAI API — LiteLLM, vLLM — is `openai` with a `base_url`, not
  a name of its own.
  """
  @spec known() :: [atom()]
  def known, do: Enum.map(ProviderType.all(), & &1.name)

  @doc """
  Resolve a provider name from config to its adapter module. A name nobody implements is
  an error, never an atom made from it.
  """
  @spec adapter(String.t() | atom()) :: {:ok, module()} | {:error, {:unknown_provider, term()}}
  def adapter(name), do: ProviderType.adapter(name)
end
