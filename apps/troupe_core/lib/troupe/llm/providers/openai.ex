defmodule Troupe.LLM.Providers.OpenAI do
  @moduledoc """
  OpenAI-compatible Chat Completions: function calling, streamed over SSE.

  Written against the shape rather than the vendor, so it works unchanged against
  LiteLLM, vLLM, Mistral and anything else that speaks `/v1/chat/completions` — point
  `base_url` at it. The provider types that speak the same shape with differences of
  their own — `ollama`, `openrouter`, `azure_openai`, `gemini` — come through here too,
  and what each does differently is `Troupe.LLM.Providers.Compatible`, by the request's
  `type`.

  Two shape differences from the Anthropic adapter drive the translation here.
  Function arguments arrive as a JSON *string* rather than an object, so tool calls
  are reassembled from streamed fragments and parsed at the end. And tool results are
  their own `role: "tool"` messages rather than blocks inside a user message, so one
  internal message can expand into several.
  """

  @behaviour Troupe.LLM.Provider

  alias Troupe.LLM.{
    Delta,
    Gateway,
    Message,
    Provider,
    Reasoning,
    Request,
    SSE,
    Text,
    ToolResult,
    ToolUse,
    Usage
  }

  alias Troupe.LLM.{Catalog, Endpoint, Identify}
  alias Troupe.LLM.Providers.Compatible
  alias Troupe.LLM.Providers.OpenAI.Collector

  @impl Troupe.LLM.Provider
  def stream(%Request{} = request, reply_to, ref),
    do:
      Provider.reply(reply_to, ref, request.max_retries, fn -> attempt(request, reply_to, ref) end)

  defp attempt(%Request{api_key: {:refused, _why} = refused}, _reply_to, _ref),
    do: {:error, refused}

  defp attempt(request, reply_to, ref), do: post(request, body(request), reply_to, ref, :first)

  defp post(request, body, reply_to, ref, pass) do
    type = Compatible.type(request)

    options = [
      url: Compatible.url(request),
      method: :post,
      json: body,
      headers: headers(request),
      receive_timeout: request.timeout_ms,
      retry: false,
      # An error's body is read here, JSON or not (Decision 791).
      decode_body: false,
      into: fn {:data, chunk}, {req, resp} ->
        {:cont, {req, read_chunk(resp, chunk, %{reply_to: reply_to, ref: ref, type: type})}}
      end
    ]

    case options |> Req.new() |> with_transport(request) |> Provider.request(request, reply_to, ref) do
      {:ok, %Req.Response{status: 200} = response} ->
        finish(response)

      # A rate limit says how long to wait, when it says anything; the retry policy
      # takes the hint (Decision 659). What the server said goes with the status, so one
      # the retries outlast says it (Decision 805).
      {:ok, %Req.Response{status: 429, body: refused} = response} ->
        {:retry, {:http_status, 429, detail(refused, request)},
         Provider.retry_after_ms(response.headers)}

      {:ok, %Req.Response{status: status, body: refused}} when status >= 500 ->
        {:retry, {:http_status, status, detail(refused, request)}}

      # A reasoning model refuses `max_tokens` and asks for `max_completion_tokens` by
      # name; a plain compatible server knows only the first. Nothing in a model id says
      # which, but the 400 says exactly which — so the request that found out goes again
      # with the other field, once, instead of every user discovering this and
      # configuring it (Decision 658).
      {:ok, %Req.Response{status: 400, body: refused}} ->
        refused(request, body, detail(refused, request), reply_to, ref, pass)

      {:ok, %Req.Response{status: status, body: refused}} ->
        {:error, {:http_status, status, detail(refused, request)}}

      {:error, %Req.TransportError{reason: reason}} ->
        {:retry, {:transport, reason}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp refused(request, body, detail, reply_to, ref, :first) do
    case output_cap_retry(body, detail) do
      nil -> {:error, {:http_status, 400, detail}}
      swapped -> post(request, swapped, reply_to, ref, :second)
    end
  end

  defp refused(_request, _body, detail, _reply_to, _ref, :second),
    do: {:error, {:http_status, 400, detail}}

  @spec output_cap_retry(map(), term()) :: map() | nil
  defp output_cap_retry(body, detail) when is_binary(detail) do
    cond do
      String.contains?(detail, "max_completion_tokens") and Map.has_key?(body, :max_tokens) ->
        body |> Map.delete(:max_tokens) |> Map.put(:max_completion_tokens, body.max_tokens)

      String.contains?(detail, "max_tokens") and Map.has_key?(body, :max_completion_tokens) ->
        body
        |> Map.delete(:max_completion_tokens)
        |> Map.put(:max_tokens, body.max_completion_tokens)

      true ->
        nil
    end
  end

  defp output_cap_retry(_body, _detail), do: nil

  # A test supplies its own transport here rather than a socket, so the request goes
  # through Req's real pipeline while the bytes are scripted.
  defp with_transport(req, %Request{extra: extra}) do
    case Map.get(extra, :req_adapter) do
      nil ->
        req

      {module, config} ->
        %{req | adapter: module} |> Req.Request.put_private(:troupe_fake, config)
    end
  end

  # A local vLLM or Ollama often needs no key at all, so a missing one is not an error
  # here the way it is for a hosted API.
  defp headers(request) do
    type = Compatible.type(request)

    Compatible.auth_headers(request, api_key(request)) ++
      [{"accept", "text/event-stream"} | cost_headers(request, type)] ++
      Identify.headers(request, type)
  end

  # A gateway's headers go out before the first token, so a streamed call's cost is not
  # in them; LiteLLM puts it in the stream's usage when asked, per request, which spares
  # its administrator a setting. Asked whether or not the request identifies: it says
  # nothing about who calls. A gateway that is not LiteLLM ignores a header it does not
  # know; a vendor's API and OpenRouter are not asked.
  defp cost_headers(request, type) do
    if Identify.gateway?(request, type),
      do: [{"x-litellm-include-cost-in-streaming-usage", "true"}],
      else: []
  end

  # Req hands `into` the body of every response, whatever its status. Only a 200's is the
  # event stream; any other's is the provider's error, kept for `post/5` to read rather
  # than fed to the parser, where it was lost. That the host answered was said as the
  # response's headers came (`Provider.request/4`).
  defp read_chunk(%Req.Response{status: status} = resp, chunk, _sink)
       when status != 200,
       do: Provider.collect_error(resp, chunk)

  defp read_chunk(resp, chunk, sink) do
    state = resp.private[:troupe] || %{acc: Collector.new(sink.type), sse: SSE.new()}
    {events, sse} = SSE.feed(state.sse, chunk)

    acc =
      Enum.reduce(events, state.acc, fn event, acc ->
        case SSE.decode(event) do
          {:ok, decoded} -> acc |> Collector.seen() |> apply_event(decoded, sink)
          :done -> Collector.seen(acc)
          :error -> acc
        end
      end)

    Req.Response.put_private(resp, :troupe, %{acc: acc, sse: sse})
  end

  defp finish(%Req.Response{} = response) do
    case response.private[:troupe] do
      nil ->
        {:error, :no_stream_received}

      %{acc: acc, sse: sse} ->
        # The gateway's headers are read here rather than in the collector because they
        # belong to the HTTP response and not to the event stream: a gateway sends them
        # once, before the first chunk, and the collector never sees them. What the stream
        # said the call cost goes beside them.
        acc = whole_body(acc, sse)

        gateway =
          response.headers
          |> Gateway.from_headers()
          |> Gateway.with_reported_cost(acc.cost_micros)

        {:ok, %{Collector.to_response(acc) | gateway: gateway}}
    end
  end

  # A server that answered a streamed request with one JSON body, as a gateway in front
  # of a model that does not stream may, leaves it unread in the event parser: no blank
  # line ever ended an event. It is read as the completion it is, its usage and cost
  # with it.
  defp whole_body(%Collector{seen: false} = acc, %SSE{buffer: buffer}) do
    case Jason.decode(buffer) do
      {:ok, %{"choices" => choices} = body} when is_list(choices) ->
        acc = Collector.add_reported(acc, body["usage"], usage(body["usage"]))

        Enum.reduce(choices, acc, fn choice, acc ->
          acc
          |> apply_message(choice["message"])
          |> apply_finish(choice["finish_reason"])
        end)

      _not_a_completion ->
        acc
    end
  end

  defp whole_body(acc, _sse), do: acc

  # A whole message is the stream's deltas at once, its tool calls by their place in it.
  defp apply_message(acc, %{} = message) do
    calls =
      (message["tool_calls"] || [])
      |> Enum.with_index()
      |> Enum.map(fn {call, index} -> Map.put_new(call, "index", index) end)

    acc =
      if is_binary(message["content"]),
        do: Collector.append_text(acc, message["content"]),
        else: acc

    reasoning = message["reasoning_content"] || message["reasoning"]
    acc = if is_binary(reasoning), do: Collector.append_reasoning(acc, reasoning), else: acc

    Enum.reduce(calls, acc, fn call, acc ->
      function = call["function"] || %{}

      acc
      |> Collector.open_tool(call["index"], call["id"], function["name"])
      |> Collector.append_tool_arguments(call["index"], function["arguments"] || "")
      |> Collector.put_tool_extra(call["index"], call["extra_content"])
    end)
  end

  defp apply_message(acc, _none), do: acc

  # -- streaming events -------------------------------------------------------

  defp apply_event(acc, %{"choices" => choices} = event, sink) do
    acc = add_usage(acc, event["usage"], sink)

    Enum.reduce(choices, acc, fn choice, acc ->
      acc
      |> apply_delta(choice["delta"] || %{}, sink)
      |> apply_finish(choice["finish_reason"])
    end)
  end

  defp apply_event(acc, %{"usage" => usage}, sink), do: add_usage(acc, usage, sink)
  defp apply_event(acc, _event, _sink), do: acc

  # What the provider has reported so far goes to the agent as it comes, so a call the
  # agent stops before it answers is counted for what it used (Decision 788). Most say it
  # only in the last chunk, so a call stopped before then has reported nothing.
  # A gateway asked to (`cost_headers/2`) writes what the call cost beside the tokens, in
  # the same chunk.
  defp add_usage(acc, reported, %{reply_to: reply_to, ref: ref}) do
    added = Collector.add_reported(acc, reported, usage(reported))
    if added.usage != acc.usage, do: send(reply_to, {:llm_usage, ref, added.usage})
    added
  end

  defp apply_delta(acc, delta, sink) do
    acc
    |> apply_content(delta["content"], sink)
    |> apply_reasoning(delta["reasoning_content"] || delta["reasoning"], sink)
    |> apply_tool_calls(delta["tool_calls"], sink)
  end

  defp apply_content(acc, content, sink) when is_binary(content) and content != "" do
    emit(sink, Delta.text(content))
    Collector.append_text(acc, content)
  end

  defp apply_content(acc, _content, _sink), do: acc

  # Reasoning arrives as a sibling of `content` (DeepSeek, vLLM, LiteLLM, Mistral, GLM…):
  # shown live under its own kind so a client can fold it, and kept, because a thinking
  # model that has made one tool call rejects every later turn that does not hand its
  # reasoning back (Decision 658).
  defp apply_reasoning(acc, reasoning, sink) when is_binary(reasoning) and reasoning != "" do
    emit(sink, Delta.reasoning(reasoning))
    Collector.append_reasoning(acc, reasoning)
  end

  defp apply_reasoning(acc, _reasoning, _sink), do: acc

  defp apply_tool_calls(acc, nil, _sink), do: acc

  defp apply_tool_calls(acc, calls, sink) do
    Enum.reduce(calls, acc, &apply_tool_call(&1, &2, sink))
  end

  # What the provider attached to the call to have it back (Gemini's thought signature, in
  # `extra_content`) is kept with it, whichever chunk it came in.
  defp apply_tool_call(call, acc, sink) do
    index = call["index"] || 0
    function = call["function"] || %{}

    acc
    |> open_tool(index, call["id"], function["name"], sink)
    |> append_arguments(index, function["arguments"], sink)
    |> Collector.put_tool_extra(index, call["extra_content"])
  end

  defp open_tool(acc, _index, nil, nil, _sink), do: acc

  defp open_tool(acc, index, id, name, sink) do
    if name, do: emit(sink, %Delta{kind: :tool_use_start, id: id, name: name})
    Collector.open_tool(acc, index, id, name)
  end

  defp append_arguments(acc, _index, nil, _sink), do: acc

  defp append_arguments(acc, index, fragment, sink) do
    emit(sink, %Delta{kind: :tool_input, fragment: fragment})
    Collector.append_tool_arguments(acc, index, fragment)
  end

  defp apply_finish(acc, nil), do: acc
  defp apply_finish(acc, reason), do: Collector.put_stop_reason(acc, stop_reason(reason))

  defp emit(%{reply_to: reply_to, ref: ref}, delta), do: send(reply_to, {:llm_delta, ref, delta})

  # -- request shaping --------------------------------------------------------

  defp body(%Request{} = request) do
    %{
      model: request.model,
      stream: true,
      messages: encode_messages(request)
    }
    # A configured effort goes out verbatim — "none" is as meaningful as "xhigh", and
    # only the model knows which levels it has — in the field and beside the output cap
    # the type takes.
    |> Compatible.put_output(request)
    |> maybe_put(:temperature, temperature(request))
    |> maybe_put(:tools, encode_tools(request.tools))
    # Usage is not reported in a stream unless it is asked for; providers that do not
    # know the option ignore it, and the ones that do give the agent real numbers to
    # budget with.
    |> maybe_put(:stream_options, stream_options(request))
    # Who this call is for. `user` is the OpenAI-compatible field every gateway
    # understands; `metadata` is what LiteLLM records alongside its own request id, which
    # is what lets the plane's ledger and the gateway's spend records be reconciled
    # against each other rather than compared by timestamp. A local session has nobody
    # to bill and names nobody: its `metadata` is the session and the software
    # (Decision 787), and a `user` naming the software would make every person one end
    # user at the gateway, under one end user's budget.
    |> Compatible.put_identity(request)
  end

  # A model that reasons takes no temperature beside its effort, and Claude's newest take none
  # at all, whatever gateway is in front of them.
  defp temperature(%Request{reasoning_effort: effort} = request) when effort in [nil, "none", "off"] do
    if Catalog.thinking(request.model) != :adaptive, do: request.temperature
  end

  defp temperature(_reasoning), do: nil

  defp stream_options(%Request{}), do: %{include_usage: true}

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, []), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp encode_tools([]), do: nil

  defp encode_tools(tools) do
    Enum.map(tools, fn tool ->
      %{
        type: "function",
        function: %{
          name: tool.name,
          description: tool.description,
          parameters: tool.schema
        }
      }
    end)
  end

  # The system prompt goes as one message, its tail included. An OpenAI-compatible
  # provider that caches does so by itself, on whatever prefix repeats; there is nothing
  # to mark (Decision 770).
  defp encode_messages(%Request{messages: messages} = request) do
    system = Request.system_text(request)
    system_messages = if system, do: [%{role: "system", content: system}], else: []
    type = Compatible.type(request)
    system_messages ++ Enum.flat_map(messages, &encode_message(&1, type))
  end

  # A user message holding tool results becomes one `role: "tool"` message per result,
  # which is the shape this API expects; anything else keeps its role.
  defp encode_message(%Message{role: :user, content: content}, _type) do
    {results, rest} = Enum.split_with(content, &match?(%ToolResult{}, &1))

    tool_messages =
      Enum.map(results, fn %ToolResult{} = result ->
        %{role: "tool", tool_call_id: result.tool_use_id, content: result.content}
      end)

    text = join_text(rest)
    tool_messages ++ if(text == "", do: [], else: [%{role: "user", content: text}])
  end

  defp encode_message(%Message{role: :assistant, content: content}, type) do
    tool_calls =
      content
      |> Enum.filter(&match?(%ToolUse{}, &1))
      |> Enum.map(fn %ToolUse{} = call ->
        %{
          id: call.id,
          type: "function",
          function: %{name: call.name, arguments: Jason.encode!(call.input)}
        }
        |> put_extra(call.extra, type)
      end)

    message = %{role: "assistant", content: join_text(content)} |> put_reasoning(content, type)
    [if(tool_calls == [], do: message, else: Map.put(message, :tool_calls, tool_calls))]
  end

  defp encode_message(%Message{role: role, content: content}, _type) do
    [%{role: Atom.to_string(role), content: join_text(content)}]
  end

  # What a provider attached to a call goes back to a provider of the type that attached
  # it, and to no other, which may refuse a field it does not know.
  defp put_extra(call, %{} = extra, type) do
    case Map.fetch(extra, Atom.to_string(type)) do
      {:ok, attached} -> Map.put(call, :extra_content, attached)
      :error -> call
    end
  end

  defp put_extra(call, _none, _type), do: call

  # Reasoning goes back where it came from: a sibling of `content`, and only what a
  # provider of this type produced. DeepSeek's thinking mode is all-or-nothing — once one
  # assistant message in the history carried `reasoning_content`, one that omits it fails
  # the request with a 400 — and another provider's reasoning is not ours to replay.
  defp put_reasoning(message, content, type) do
    case Message.reasoning_of(content, type) do
      [] -> message
      reasoning -> Map.put(message, :reasoning_content, Enum.map_join(reasoning, & &1.text))
    end
  end

  defp join_text(content) do
    content
    |> Enum.flat_map(fn
      %Text{text: text} -> [text]
      _ -> []
    end)
    |> Enum.join("\n")
  end

  defp usage(nil), do: %Usage{}

  # `prompt_tokens` counts the cached tokens too, so they come back out of it and the
  # three input figures stay disjoint (Decision 657). `completion_tokens` includes the
  # reasoning tokens of a model that reasons — DeepSeek and the OpenAI reasoning models
  # bill them as output, and so does the budget.
  #
  # A gateway serving an Anthropic model this way (LiteLLM) also reports what Anthropic
  # wrote to its cache, which it bills above fresh input: `cache_creation_tokens` in
  # `prompt_tokens_details` and `cache_creation_input_tokens` beside it, counted in
  # `prompt_tokens` like the reads. Those come out of it as writes, priced at the write
  # rate (Decision 780); OpenAI's own API reports neither.
  defp usage(map) do
    details = if is_map(map["prompt_tokens_details"]), do: map["prompt_tokens_details"], else: %{}
    prompt = count(map["prompt_tokens"])
    cached = count(details["cached_tokens"] || map["cache_read_input_tokens"])
    written = count(details["cache_creation_tokens"] || map["cache_creation_input_tokens"])

    %Usage{
      input_tokens: max(prompt - cached - written, 0),
      output_tokens: count(map["completion_tokens"]),
      cache_read: cached,
      cache_write: written
    }
  end

  defp count(n) when is_integer(n) and n >= 0, do: n
  defp count(_other), do: 0

  defp stop_reason("stop"), do: :end_turn
  defp stop_reason("tool_calls"), do: :tool_use
  defp stop_reason("function_call"), do: :tool_use
  defp stop_reason("length"), do: :max_tokens
  defp stop_reason("content_filter"), do: :refusal
  defp stop_reason(_), do: :other

  # `OPENAI_API_KEY` is OpenAI's key, so it goes to OpenAI's endpoint and nowhere else, as
  # each vendor's variable goes to its own: a gateway or a local server configured without
  # a key is sent none.
  defp api_key(%Request{api_key: key}) when is_binary(key) and key != "", do: key

  defp api_key(%Request{base_url: url} = request) do
    if var = Endpoint.vendor_key_var(Compatible.type(request), url), do: System.get_env(var)
  end

  # What an error response said, as a person reads it: no key in it (Decision 791).
  defp detail(body, request), do: body |> describe() |> Provider.error_text(api_key(request))

  # OpenAI's error is `{"error": {"message": …}}`, and so is most compatible servers';
  # vLLM puts `message` at the top, and Gemini's endpoint sends a list of one such error.
  # It arrives as the text `into` collected.
  defp describe(%{"error" => %{"message" => message}}) when is_binary(message), do: message
  defp describe(%{"message" => message}) when is_binary(message), do: message
  defp describe([%{} = first | _rest]), do: describe(first)

  defp describe(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{} = decoded} -> describe(decoded)
      {:ok, [%{} | _] = decoded} -> describe(decoded)
      _not_json -> String.slice(body, 0, 400)
    end
  end

  defp describe(body), do: body |> inspect() |> String.slice(0, 400)
end

defmodule Troupe.LLM.Providers.OpenAI.Collector do
  @moduledoc """
  Accumulates a streamed Chat Completions response.

  Tool calls arrive by index across many chunks — an id and name in one, argument
  fragments in others — so they are reassembled by index and parsed once at the end.
  `type` is the provider type the response came from, which its reasoning and what a
  provider attached to a call are bound to.
  """

  alias Troupe.LLM.{Gateway, Reasoning, Response, Text, ToolUse, Usage}

  defstruct type: :openai,
            text: "",
            reasoning: "",
            tools: %{},
            usage: %Usage{},
            cost_micros: nil,
            seen: false,
            stop_reason: :end_turn

  @type t :: %__MODULE__{}

  @spec new(atom()) :: t()
  def new(type \\ :openai), do: %__MODULE__{type: type}

  @spec append_text(t(), String.t()) :: t()
  def append_text(acc, text), do: %{acc | text: acc.text <> text}

  @spec append_reasoning(t(), String.t()) :: t()
  def append_reasoning(acc, text), do: %{acc | reasoning: acc.reasoning <> text}

  @spec open_tool(t(), non_neg_integer(), String.t() | nil, String.t() | nil) :: t()
  def open_tool(acc, index, id, name) do
    tools =
      Map.update(acc.tools, index, %{id: id, name: name, arguments: ""}, fn existing ->
        %{existing | id: existing.id || id, name: existing.name || name}
      end)

    %{acc | tools: tools}
  end

  @spec append_tool_arguments(t(), non_neg_integer(), String.t()) :: t()
  def append_tool_arguments(acc, index, fragment) do
    tools =
      Map.update(acc.tools, index, %{id: nil, name: nil, arguments: fragment}, fn existing ->
        %{existing | arguments: existing.arguments <> fragment}
      end)

    %{acc | tools: tools}
  end

  @doc "Keep what the provider attached to the call at `index`, when it attached anything."
  @spec put_tool_extra(t(), non_neg_integer(), term()) :: t()
  def put_tool_extra(acc, index, %{} = extra) when map_size(extra) > 0 do
    opened = %{id: nil, name: nil, arguments: "", extra: extra}
    %{acc | tools: Map.update(acc.tools, index, opened, &Map.put(&1, :extra, extra))}
  end

  def put_tool_extra(acc, _index, _none), do: acc

  @doc "Note that the body was an event stream: at least one event in it was read."
  @spec seen(t()) :: t()
  def seen(acc), do: %{acc | seen: true}

  @spec add_usage(t(), Usage.t()) :: t()
  def add_usage(acc, %Usage{input_tokens: 0, output_tokens: 0, cache_read: 0, cache_write: 0}),
    do: acc

  def add_usage(acc, usage), do: %{acc | usage: usage}

  @doc """
  The usage a chunk or a body reported: its tokens, read as `usage`, and the `cost` a
  gateway wrote beside them, in dollars, as micro-units. A chunk that names no cost keeps
  the one an earlier chunk named.
  """
  @spec add_reported(t(), map() | nil, Usage.t()) :: t()
  def add_reported(acc, reported, usage) do
    acc = add_usage(acc, usage)

    case is_map(reported) && Gateway.to_micros(cost(reported["cost"])) do
      micros when is_integer(micros) -> %{acc | cost_micros: micros}
      _none -> acc
    end
  end

  defp cost(amount) when is_number(amount) or is_binary(amount), do: amount
  defp cost(_other), do: nil

  @spec put_stop_reason(t(), atom()) :: t()
  def put_stop_reason(acc, reason), do: %{acc | stop_reason: reason}

  @spec to_response(t()) :: Response.t()
  def to_response(%__MODULE__{} = acc) do
    text_blocks = if acc.text == "", do: [], else: [%Text{text: acc.text}]

    reasoning_blocks =
      if acc.reasoning == "",
        do: [],
        else: [%Reasoning{provider: acc.type, text: acc.reasoning}]

    tool_blocks =
      acc.tools
      |> Enum.sort_by(fn {index, _} -> index end)
      |> Enum.flat_map(fn {index, tool} -> materialise(index, tool, acc.type) end)

    stop_reason = if tool_blocks == [], do: acc.stop_reason, else: :tool_use

    %Response{
      content: reasoning_blocks ++ text_blocks ++ tool_blocks,
      stop_reason: stop_reason,
      usage: acc.usage
    }
  end

  defp materialise(index, %{name: name} = tool, type) when is_binary(name) do
    [
      %ToolUse{
        # Some compatible servers omit the id; the model still needs a stable one to
        # match a result against, so the index supplies it.
        id: tool.id || "call_#{index}",
        name: name,
        input: decode_arguments(tool.arguments),
        extra: if(extra = tool[:extra], do: %{Atom.to_string(type) => extra})
      }
    ]
  end

  defp materialise(_index, _tool, _type), do: []

  # Malformed arguments still reach the agent, which turns them into an error tool
  # result the model can see and correct — better than dropping the call.
  defp decode_arguments(""), do: %{}

  defp decode_arguments(raw) do
    case Jason.decode(raw) do
      {:ok, decoded} when is_map(decoded) -> decoded
      _ -> %{"__malformed_arguments__" => raw}
    end
  end
end
