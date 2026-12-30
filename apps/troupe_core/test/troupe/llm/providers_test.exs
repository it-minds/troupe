defmodule Troupe.LLM.ProvidersTest do
  @moduledoc """
  The HTTP adapters, driven through Req with a scripted transport.

  The socket is replaced, not the client: the request goes through Req's real
  pipeline and the `:into` callback is fed chunk by chunk, so SSE framing,
  accumulation and the request shaping are all exercised. Chunk boundaries are
  deliberately awkward — events split mid-line, several events in one chunk —
  because that is what a network does and it is where a streaming client breaks.
  """

  use ExUnit.Case, async: true

  alias Troupe.LLM.{
    Gateway,
    Message,
    Reasoning,
    Request,
    Response,
    SSE,
    Text,
    ToolResult,
    ToolUse,
    Usage
  }
  alias Troupe.LLM.Providers.{Anthropic, OpenAI}
  alias Troupe.Test.FakeTransport

  describe "SSE framing" do
    test "reassembles events split across chunk boundaries" do
      {events, sse} = SSE.feed(SSE.new(), "event: message_start\ndata: {\"a\":")
      assert events == []

      {events, _sse} = SSE.feed(sse, "1}\n\nevent: ping\ndata: {}\n\n")

      assert [first, second] = events
      assert first.event == "message_start"
      assert {:ok, %{"a" => 1}} = SSE.decode(first)
      assert second.event == "ping"
    end

    test "handles CRLF, comments and the [DONE] sentinel" do
      {events, _} = SSE.feed(SSE.new(), ": keepalive\r\n\r\ndata: [DONE]\r\n\r\n")
      assert [done] = events
      assert SSE.decode(done) == :done
    end

    test "joins multi-line data fields" do
      {[event], _} = SSE.feed(SSE.new(), "data: {\"x\":\ndata: 2}\n\n")
      assert {:ok, %{"x" => 2}} = SSE.decode(event)
    end
  end

  describe "anthropic adapter" do
    test "streams text and a tool call, reporting usage" do
      chunks = anthropic_stream() |> Enum.chunk_every(2) |> Enum.map(&Enum.join/1)

      assert {:ok, %Response{} = response} = run(Anthropic, request(chunks: chunks))

      assert [%Text{text: text}, %ToolUse{} = tool] = response.content
      assert text == "Let me look."
      assert tool.name == "read_file"
      assert tool.input == %{"path" => "lib/a.ex"}
      assert response.stop_reason == :tool_use
      assert response.usage.input_tokens == 25
      assert response.usage.output_tokens == 7

      assert_received {:llm_delta, _ref, %{kind: :text, text: "Let me "}}
      assert_received {:llm_delta, _ref, %{kind: :tool_use_start, name: "read_file"}}

      [sent] = FakeTransport.drain_requests()
      assert sent.method == :post
      assert to_string(sent.url) =~ "/v1/messages"
      assert Req.Request.get_header(sent, "x-api-key") == ["test-key"]
      assert Req.Request.get_header(sent, "anthropic-version") == ["2023-06-01"]

      body = FakeTransport.body(sent)
      assert body["model"] == "claude-sonnet-5"
      assert body["stream"] == true
      assert body["system"] =~ "You are a test"
      assert [%{"name" => "read_file", "input_schema" => _}] = body["tools"]
    end

    test "cache reads and writes are reported beside the billed input, and message_delta corrects" do
      chunks = [
        ~s(event: message_start\ndata: {"type":"message_start","message":{"usage":{"input_tokens":12,"cache_read_input_tokens":180000,"cache_creation_input_tokens":2000,"output_tokens":1}}}\n\n),
        ~s(event: content_block_start\ndata: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}\n\n),
        ~s(event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hi."}}\n\n),
        ~s(event: message_delta\ndata: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":40}}\n\n)
      ]

      assert {:ok, %Response{usage: usage}} = run(Anthropic, request(chunks: chunks))

      assert usage == %Usage{input_tokens: 12, output_tokens: 40, cache_read: 180_000, cache_write: 2_000}
      assert Usage.billed_input(usage) == 2_012
      assert Usage.total_input(usage) == 182_012

      # And each figure reached the agent as it came, the prompt's before the reply's first
      # word, so a call stopped part-way is counted for what it used (Decision 788).
      prompt = %Usage{input_tokens: 12, output_tokens: 1, cache_read: 180_000, cache_write: 2_000}
      assert reported() == [{:llm_usage, prompt}, :llm_delta, {:llm_usage, usage}]
    end

    test "a cached request marks the last tool, the system prompt and the last two user messages" do
      messages = [
        Message.user("read both"),
        Message.assistant([%ToolUse{id: "t1", name: "read_file", input: %{"path" => "a"}}]),
        Message.tool_results([
          %ToolResult{tool_use_id: "t1", content: "a's contents", error?: false}
        ]),
        Message.assistant([
          %Text{text: "and b"},
          %ToolUse{id: "t2", name: "read_file", input: %{"path" => "b"}}
        ]),
        Message.tool_results([
          %ToolResult{tool_use_id: "t2", content: "b's contents", error?: false}
        ])
      ]

      tail = "<task_list>\n[~] [a] read both\n</task_list>"
      request = request(chunks: anthropic_text_only(), messages: messages)

      tools = [
        %{name: "grep", description: "Search.", schema: %{"type" => "object"}} | request.tools
      ]

      assert {:ok, _} = run(Anthropic, %{request | cache: true, system_tail: tail, tools: tools})
      [sent] = FakeTransport.drain_requests()
      body = FakeTransport.body(sent)
      mark = %{"type" => "ephemeral"}

      assert [%{"name" => "grep"} = first, %{"name" => "read_file", "cache_control" => ^mark}] =
               body["tools"]

      refute Map.has_key?(first, "cache_control")

      # The task list changes within a turn, so it comes after the mark rather than
      # taking the system prompt and everything behind it out of the cache.
      assert body["system"] == [
               %{"type" => "text", "text" => "You are a test.", "cache_control" => mark},
               %{"type" => "text", "text" => tail}
             ]

      marked =
        for {message, index} <- Enum.with_index(body["messages"]),
            {block, at} <- Enum.with_index(message["content"]),
            Map.has_key?(block, "cache_control"),
            do: {index, at, block["type"]}

      # The newest user message, and the one the previous call ended on.
      assert marked == [{2, 0, "tool_result"}, {4, 0, "tool_result"}]

      assert length(Regex.scan(~r/cache_control/, Jason.encode!(body))) == 4,
             "four marks, Anthropic's limit"
    end

    test "a request not to be cached marks nothing and sends the system prompt as one text" do
      tail = "<task_list>\n[ ] [a] summarise\n</task_list>"
      request = request(chunks: anthropic_text_only())

      assert {:ok, _} = run(Anthropic, %{request | system_tail: tail})
      [sent] = FakeTransport.drain_requests()
      body = FakeTransport.body(sent)

      assert body["system"] == "You are a test.\n\n" <> tail
      refute Jason.encode!(body) =~ "cache_control"
    end

    test "captures thinking, its signature and redacted thinking, and replays them when thinking is on" do
      assert {:ok, %Response{content: content} = response} =
               run(Anthropic, request(chunks: anthropic_thinking_stream()))

      assert [
               %Reasoning{provider: :anthropic, text: "I should read the file.", signature: "sig123", redacted: false},
               %Reasoning{provider: :anthropic, text: "ENCRYPTED", redacted: true},
               %Text{text: "Let me look."},
               %ToolUse{id: "toolu_1"}
             ] = content

      assert_received {:llm_delta, _ref, %{kind: :reasoning, text: "I should "}}
      assert Message.text(Response.to_message(response)) == "Let me look."
      FakeTransport.drain_requests()

      # The second request of a tool-using conversation is where a dropped block fails.
      messages = [
        Message.user("read it"),
        Response.to_message(response),
        Message.tool_results([%ToolResult{tool_use_id: "toolu_1", content: "contents", error?: false}])
      ]

      assert {:ok, _} =
               run(Anthropic, request(chunks: anthropic_text_only(), messages: messages, reasoning_effort: "medium"))

      [sent] = FakeTransport.drain_requests()
      body = FakeTransport.body(sent)
      # Sonnet 5 takes adaptive thinking; the forms per model are `ThinkingTest`'s.
      assert body["thinking"] == %{"type" => "adaptive", "display" => "summarized"}
      assert body["output_config"] == %{"effort" => "medium"}
      assert body["max_tokens"] == 8_192 + 4_096, "the cap grows to hold the thinking"

      [_user, assistant, _results] = body["messages"]

      assert [
               %{"type" => "thinking", "thinking" => "I should read the file.", "signature" => "sig123"},
               %{"type" => "redacted_thinking", "data" => "ENCRYPTED"},
               %{"type" => "text"},
               %{"type" => "tool_use"}
             ] = assistant["content"]
    end

    test "with thinking off its own blocks are dropped, and another provider's always" do
      thought = %Reasoning{provider: :anthropic, text: "I should read it.", signature: "sig123"}
      foreign = %Reasoning{provider: :openai, text: "deepseek thought this"}

      turn = fn block ->
        [
          Message.user("read it"),
          Message.assistant([block, %Text{text: "on it"}, %ToolUse{id: "t1", name: "read_file", input: %{}}]),
          Message.tool_results([%ToolResult{tool_use_id: "t1", content: "x", error?: false}])
        ]
      end

      # Off is a model that does not think unless asked; Sonnet 5 does (Decision 805).
      assert {:ok, _} =
               run(
                 Anthropic,
                 request(
                   chunks: anthropic_text_only(),
                   messages: turn.(thought),
                   model: "claude-opus-4-8"
                 )
               )

      [sent] = FakeTransport.drain_requests()
      body = FakeTransport.body(sent)
      refute Map.has_key?(body, "thinking")
      assert body["max_tokens"] == 8_192
      assert Enum.map(Enum.at(body["messages"], 1)["content"], & &1["type"]) == ["text", "tool_use"]

      assert {:ok, _} =
               run(Anthropic, request(chunks: anthropic_text_only(), messages: turn.(foreign), reasoning_effort: "medium"))

      [sent] = FakeTransport.drain_requests()
      body = FakeTransport.body(sent)
      assert Enum.map(Enum.at(body["messages"], 1)["content"], & &1["type"]) == ["text", "tool_use"]
    end

    test "encodes tool results as content blocks on a user message" do
      messages = [
        Message.user("read it"),
        Message.assistant([%ToolUse{id: "t1", name: "read_file", input: %{"path" => "a"}}]),
        Message.tool_results([%ToolResult{tool_use_id: "t1", content: "contents", error?: false}])
      ]

      assert {:ok, _response} =
               run(Anthropic, request(chunks: anthropic_text_only(), messages: messages))

      [sent] = FakeTransport.drain_requests()
      [_user, assistant, results] = FakeTransport.body(sent)["messages"]

      assert %{"role" => "assistant", "content" => [%{"type" => "tool_use"}]} = assistant
      assert %{"role" => "user", "content" => [block]} = results
      assert block["type"] == "tool_result"
      assert block["tool_use_id"] == "t1"
      assert block["is_error"] == false
    end

    test "retries a 429, then a transport error, then succeeds" do
      request =
        request(
          chunks: anthropic_text_only(),
          fail_first: 1,
          fail_status: 429,
          transport_error: 1,
          max_retries: 3
        )

      assert {:ok, %Response{}} = run(Anthropic, request)

      # One transport failure, one 429, and the attempt that worked.
      assert length(FakeTransport.drain_requests()) == 3
    end

    test "gives up after the retry budget and reports an error" do
      request =
        request(
          chunks: [],
          fail_first: 99,
          fail_status: 503,
          fail_body: " busy\n",
          max_retries: 1
        )

      # With what the provider said the last time (Decision 805).
      assert {:error, {:retries_exhausted, {:http_status, 503, "busy"}}} = run(Anthropic, request)
      assert length(FakeTransport.drain_requests()) == 2
    end

    test "a 400 is not retried" do
      request = request(chunks: [], fail_first: 99, fail_status: 400, max_retries: 3)

      assert {:error, {:http_status, 400, _}} = run(Anthropic, request)
      assert length(FakeTransport.drain_requests()) == 1
    end

    test "an api error inside the stream is reported, not returned as a response" do
      chunk = ~s(event: error\ndata: {"type":"error","error":{"message":"overloaded"}}\n\n)

      assert {:error, {:api_error, "overloaded"}} = run(Anthropic, request(chunks: [chunk]))
    end

    test "a missing api key fails without making a request" do
      # Guard against a developer's own key in the environment changing the outcome.
      if System.get_env("ANTHROPIC_API_KEY") in [nil, ""] do
        assert {:error, :missing_api_key} = run(Anthropic, request(chunks: [], api_key: nil))
        assert FakeTransport.drain_requests() == []
      end
    end
  end

  describe "openai-compatible adapter" do
    test "streams text and reassembles a tool call from argument fragments" do
      assert {:ok, %Response{} = response} = run(OpenAI, request(chunks: openai_stream()))

      assert [%Text{text: "Checking."}, %ToolUse{} = tool] = response.content
      assert tool.id == "call_abc"
      assert tool.name == "read_file"
      assert tool.input == %{"path" => "lib/a.ex"}
      assert response.stop_reason == :tool_use
      assert response.usage.input_tokens == 31
      assert response.usage.output_tokens == 9

      assert_received {:llm_delta, _ref, %{kind: :text, text: "Check"}}

      [sent] = FakeTransport.drain_requests()
      assert to_string(sent.url) =~ "/v1/chat/completions"
      assert Req.Request.get_header(sent, "authorization") == ["Bearer test-key"]
    end

    test "cached prompt tokens come out of the billed input" do
      chunk =
        ~s(data: {"choices":[{"delta":{"content":"Hello."}}]}\n\ndata: {"choices":[{"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":150000,"completion_tokens":9,"prompt_tokens_details":{"cached_tokens":149000}}}\n\ndata: [DONE]\n\n)

      assert {:ok, %Response{usage: usage}} = run(OpenAI, request(chunks: [chunk]))

      # `prompt_tokens` counted the cached ones too; the three input figures are disjoint.
      assert usage == %Usage{input_tokens: 1_000, output_tokens: 9, cache_read: 149_000, cache_write: 0}
      assert Usage.total_input(usage) == 150_000

      # Reported to the agent when it came, which on this wire is at the end (Decision 788).
      assert reported() == [:llm_delta, {:llm_usage, usage}]
    end

    test "a gateway's cache writes for an Anthropic model are cache writes, not fresh input" do
      # The last chunk of a LiteLLM stream for an Anthropic model it marked for caching:
      # Anthropic's three input figures, all counted in `prompt_tokens`, reported both in
      # `prompt_tokens_details` and in Anthropic's own names beside it.
      chunk =
        ~s(data: {"id":"chatcmpl-1","object":"chat.completion.chunk","model":"claude-sonnet-5","choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"usage":{"completion_tokens":9,"prompt_tokens":150000,"total_tokens":150009,"prompt_tokens_details":{"cached_tokens":120000,"cache_creation_tokens":29000,"text_tokens":1000},"cache_creation_input_tokens":29000,"cache_read_input_tokens":120000}}\n\ndata: [DONE]\n\n)

      text =
        ~s(data: {"choices":[{"index":0,"delta":{"role":"assistant","content":"Hello."}}]}\n\n)

      assert {:ok, %Response{usage: usage}} = run(OpenAI, request(chunks: [text, chunk]))

      assert usage == %Usage{
               input_tokens: 1_000,
               output_tokens: 9,
               cache_read: 120_000,
               cache_write: 29_000
             }

      assert Usage.total_input(usage) == 150_000

      # Either spelling alone is enough.
      for details <- [
            ~s("prompt_tokens_details":{"cached_tokens":0,"cache_creation_tokens":4000}),
            ~s("prompt_tokens_details":{"cached_tokens":0},"cache_creation_input_tokens":4000)
          ] do
        chunk =
          ~s(data: {"choices":[{"delta":{"content":"Hi."},"finish_reason":"stop"}],"usage":{"prompt_tokens":5000,"completion_tokens":2,#{details}}}\n\ndata: [DONE]\n\n)

        assert {:ok, %Response{usage: usage}} = run(OpenAI, request(chunks: [chunk]))

        assert usage == %Usage{
                 input_tokens: 1_000,
                 output_tokens: 2,
                 cache_read: 0,
                 cache_write: 4_000
               }
      end
    end

    test "accumulates reasoning_content beside a tool call and hands it back as a sibling of content" do
      chunks = [
        ~s(data: {"choices":[{"delta":{"role":"assistant","reasoning_content":"The user wants "}}]}\n\n),
        ~s(data: {"choices":[{"delta":{"reasoning_content":"mix.exs."}}]}\n\n),
        ~s(data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_1","type":"function","function":{"name":"read_file","arguments":"{\\"path\\":\\"mix.exs\\"}"}}]}}]}\n\n),
        ~s(data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}],"usage":{"prompt_tokens":3,"completion_tokens":2}}\n\ndata: [DONE]\n\n)
      ]

      assert {:ok, %Response{content: content} = response} = run(OpenAI, request(chunks: chunks))
      assert [%Reasoning{provider: :openai, text: "The user wants mix.exs."}, %ToolUse{id: "call_1"}] = content
      assert_received {:llm_delta, _ref, %{kind: :reasoning, text: "The user wants "}}
      FakeTransport.drain_requests()

      messages = [
        Message.user("read mix.exs"),
        Response.to_message(response),
        Message.tool_results([%ToolResult{tool_use_id: "call_1", content: "defmodule", error?: false}])
      ]

      assert {:ok, _} = run(OpenAI, request(chunks: [openai_text_only()], messages: messages))
      [sent] = FakeTransport.drain_requests()
      assistant = Enum.find(FakeTransport.body(sent)["messages"], &(&1["role"] == "assistant"))
      assert assistant["reasoning_content"] == "The user wants mix.exs."
      assert assistant["content"] == ""
      assert [%{"id" => "call_1"}] = assistant["tool_calls"]
    end

    test "the `reasoning` spelling is accepted, and another provider's reasoning is not replayed" do
      chunk =
        ~s(data: {"choices":[{"delta":{"reasoning":"thought"}}]}\n\ndata: {"choices":[{"delta":{"content":"Hi."}}]}\n\ndata: {"choices":[{"delta":{},"finish_reason":"stop"}]}\n\ndata: [DONE]\n\n)

      assert {:ok, %Response{content: [%Reasoning{text: "thought"}, %Text{text: "Hi."}]}} =
               run(OpenAI, request(chunks: [chunk]))

      FakeTransport.drain_requests()

      foreign =
        Message.assistant([
          %Reasoning{provider: :anthropic, text: "claude thought this", signature: "sig"},
          %Text{text: "plain"}
        ])

      messages = [Message.user("hi"), foreign, Message.user("go on")]
      assert {:ok, _} = run(OpenAI, request(chunks: [openai_text_only()], messages: messages))
      [sent] = FakeTransport.drain_requests()
      assistant = Enum.find(FakeTransport.body(sent)["messages"], &(&1["role"] == "assistant"))
      refute Map.has_key?(assistant, "reasoning_content")
      assert assistant["content"] == "plain"
    end

    test "a reasoning effort asks for max_completion_tokens, and a plain server gets max_tokens" do
      assert {:ok, _} = run(OpenAI, request(chunks: [openai_text_only()], reasoning_effort: "high"))
      [sent] = FakeTransport.drain_requests()
      body = FakeTransport.body(sent)
      assert body["max_completion_tokens"] == 8_192
      assert body["reasoning_effort"] == "high"
      refute Map.has_key?(body, "max_tokens")

      assert {:ok, _} = run(OpenAI, request(chunks: [openai_text_only()]))
      [sent] = FakeTransport.drain_requests()
      body = FakeTransport.body(sent)
      assert body["max_tokens"] == 8_192
      refute Map.has_key?(body, "max_completion_tokens")
    end

    # Issue #644: an organisation's enforced `max_tokens` is the request's `ceiling`.
    test "under an organisation's ceiling a high effort asks for no more than it, either field" do
      ceiled = &%{&1 | ceiling: 1_000}

      assert {:ok, _} =
               run(
                 OpenAI,
                 ceiled.(request(chunks: [openai_text_only()], reasoning_effort: "high"))
               )

      [sent] = FakeTransport.drain_requests()
      body = FakeTransport.body(sent)
      assert body["max_completion_tokens"] == 1_000
      assert body["reasoning_effort"] == "high"

      refusal =
        "Unsupported parameter: 'max_completion_tokens' is not supported. Use 'max_tokens' instead."

      request =
        request(
          chunks: [openai_text_only()],
          reasoning_effort: "high",
          fail_first: 1,
          fail_status: 400,
          fail_body: refusal
        )

      assert {:ok, _} = run(OpenAI, ceiled.(request))
      [_first, second] = FakeTransport.drain_requests()
      assert FakeTransport.body(second)["max_tokens"] == 1_000
    end

    test "a 400 that asks for max_completion_tokens by name is answered by asking again with it" do
      refusal = "Unsupported parameter: 'max_tokens' is not supported with this model. Use 'max_completion_tokens' instead."

      request =
        request(chunks: [openai_text_only()], fail_first: 1, fail_status: 400, fail_body: refusal)

      assert {:ok, %Response{}} = run(OpenAI, request)
      [first, second] = FakeTransport.drain_requests()
      assert Map.has_key?(FakeTransport.body(first), "max_tokens")
      assert FakeTransport.body(second)["max_completion_tokens"] == 8_192
      refute Map.has_key?(FakeTransport.body(second), "max_tokens")

      # Any other 400 is still an error, asked once.
      request = request(chunks: [], fail_first: 99, fail_status: 400, fail_body: "bad tool schema")
      assert {:error, {:http_status, 400, "bad tool schema"}} = run(OpenAI, request)
      assert length(FakeTransport.drain_requests()) == 1
    end

    test "a base url that already ends in /v1 does not get a second one" do
      # What every OpenAI-compatible gateway documents, LiteLLM included.
      request =
        request(chunks: [openai_text_only()], base_url: "https://gateway.example/v1")

      assert {:ok, _response} = run(OpenAI, request)

      [sent] = FakeTransport.drain_requests()
      assert to_string(sent.url) == "https://gateway.example/v1/chat/completions"
    end

    test "what a gateway's stream says a call cost is the call's cost" do
      # LiteLLM's last chunk, asked for the cost: `usage.cost` in dollars, beside the tokens.
      chunk =
        ~s(data: {"choices":[{"delta":{"content":"Hello."}}]}\n\ndata: {"id":"c1","choices":[],"usage":{"prompt_tokens":3,"completion_tokens":2,"cost":1.0500000000000001e-05}}\n\ndata: [DONE]\n\n)

      assert {:ok, %Response{} = response} =
               run(OpenAI, request(chunks: [chunk], headers: %{"x-litellm-call-id" => ["c1"]}))

      assert response.gateway == %Gateway{request_id: "c1", cost_micros: 10}
      assert response.usage == %Usage{input_tokens: 3, output_tokens: 2}
    end

    test "a cost written in the chunk that finishes the stream counts the same" do
      chunk =
        ~s(data: {"choices":[{"delta":{"content":"Hi."},"finish_reason":"stop"}],"usage":{"prompt_tokens":3,"completion_tokens":2,"cost":0.000123450000000001}}\n\ndata: [DONE]\n\n)

      assert {:ok, %Response{gateway: %Gateway{cost_micros: 123}}} =
               run(OpenAI, request(chunks: [chunk]))
    end

    test "a body that did not stream is read as the completion it is, its cost with it" do
      body =
        Jason.encode!(%{
          "id" => "c2",
          "choices" => [
            %{
              "index" => 0,
              "message" => %{
                "role" => "assistant",
                "content" => "Reading.",
                "tool_calls" => [
                  %{
                    "id" => "call_1",
                    "type" => "function",
                    "function" => %{"name" => "read_file", "arguments" => ~s({"path":"a"})}
                  }
                ]
              },
              "finish_reason" => "tool_calls"
            }
          ],
          "usage" => %{"prompt_tokens" => 40, "completion_tokens" => 6, "cost" => 0.00042}
        })

      assert {:ok, %Response{} = response} = run(OpenAI, request(chunks: [body]))

      assert [%Text{text: "Reading."}, %ToolUse{id: "call_1", input: %{"path" => "a"}}] =
               response.content

      assert response.stop_reason == :tool_use
      assert response.usage == %Usage{input_tokens: 40, output_tokens: 6}
      assert response.gateway.cost_micros == 420
    end

    test "the cost header counts as before where the stream names none" do
      request =
        request(
          chunks: [openai_text_only()],
          headers: %{"x-litellm-response-cost" => ["0.018400"]}
        )

      assert {:ok, %Response{gateway: %Gateway{cost_micros: 18_400}}} = run(OpenAI, request)
    end

    test "where the header and the stream both say, the stream's figure is counted" do
      for {header, stream, counted} <- [{"0.0005", "0.0005", 500}, {"0.0005", "0.00052", 520}] do
        chunk =
          ~s(data: {"choices":[{"delta":{"content":"Hi."},"finish_reason":"stop"}],"usage":{"prompt_tokens":3,"completion_tokens":2,"cost":#{stream}}}\n\ndata: [DONE]\n\n)

        request = request(chunks: [chunk], headers: %{"x-litellm-response-cost" => [header]})
        assert {:ok, %Response{gateway: %Gateway{cost_micros: ^counted}}} = run(OpenAI, request)
      end
    end

    test "a gateway is asked for the cost in the stream; a vendor's API and OpenRouter are not" do
      for {base_url, asked} <- [
            {"https://gateway.example/v1", ["true"]},
            {nil, []},
            {"https://api.openai.com/v1", []},
            {"https://openrouter.ai/api/v1", []}
          ] do
        assert {:ok, _response} =
                 run(OpenAI, request(chunks: [openai_text_only()], base_url: base_url))

        [sent] = FakeTransport.drain_requests()

        assert Req.Request.get_header(sent, "x-litellm-include-cost-in-streaming-usage") == asked,
               inspect(base_url)
      end

      # Whether or not the request identifies: it says nothing about who calls.
      gateway = request(chunks: [openai_text_only()], base_url: "https://gateway.example/v1")
      assert {:ok, _response} = run(OpenAI, %{gateway | identify: false})

      [sent] = FakeTransport.drain_requests()
      assert Req.Request.get_header(sent, "x-litellm-include-cost-in-streaming-usage") == ["true"]
      assert Req.Request.get_header(sent, "x-litellm-tags") == []
    end

    test "turns tool results into role:tool messages and system into a message" do
      messages = [
        Message.user("read it"),
        Message.assistant([
          %Text{text: "on it"},
          %ToolUse{id: "t1", name: "read_file", input: %{"path" => "a"}}
        ]),
        Message.tool_results([%ToolResult{tool_use_id: "t1", content: "contents", error?: false}])
      ]

      assert {:ok, _response} =
               run(OpenAI, request(chunks: [openai_text_only()], messages: messages))

      [sent] = FakeTransport.drain_requests()
      body = FakeTransport.body(sent)
      [system, user, assistant, tool] = body["messages"]

      assert system["role"] == "system"
      assert system["content"] =~ "You are a test"
      assert user["role"] == "user"
      assert assistant["role"] == "assistant"
      assert assistant["content"] == "on it"

      assert [%{"function" => %{"name" => "read_file", "arguments" => args}}] =
               assistant["tool_calls"]

      assert Jason.decode!(args) == %{"path" => "a"}
      assert tool["role"] == "tool"
      assert tool["tool_call_id"] == "t1"
      assert tool["content"] == "contents"

      assert [%{"type" => "function", "function" => %{"parameters" => _}}] = body["tools"]
      assert body["stream_options"]["include_usage"] == true
    end

    test "the task list ends the system message, and nothing is marked for a cache" do
      tail = "<task_list>\n[ ] [a] read it\n</task_list>"
      request = %{request(chunks: [openai_text_only()]) | cache: true, system_tail: tail}

      assert {:ok, _response} = run(OpenAI, request)
      [sent] = FakeTransport.drain_requests()
      body = FakeTransport.body(sent)

      assert [%{"role" => "system", "content" => "You are a test.\n\n" <> ^tail} | _] =
               body["messages"]

      refute Jason.encode!(body) =~ "cache_control"
    end

    test "works against any base url without an api key" do
      request =
        request(chunks: [openai_text_only()], api_key: nil, base_url: "http://localhost:8000")

      assert {:ok, %Response{content: [%Text{text: "Hello."}]}} = run(OpenAI, request)

      [sent] = FakeTransport.drain_requests()
      assert to_string(sent.url) == "http://localhost:8000/v1/chat/completions"
      assert Req.Request.get_header(sent, "authorization") == []
    end

    test "malformed tool arguments still reach the agent" do
      chunk = """
      data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"grep","arguments":"{not json"}}]}}]}

      data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}]}

      data: [DONE]

      """

      assert {:ok, %Response{content: [%ToolUse{} = tool]}} =
               run(OpenAI, request(chunks: [chunk]))

      assert tool.name == "grep"
      assert tool.input == %{"__malformed_arguments__" => "{not json"}
    end

    test "a tool call with no id still gets one the model can match against" do
      chunk = """
      data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"name":"grep","arguments":"{}"}}]}}]}

      data: [DONE]

      """

      assert {:ok, %Response{content: [%ToolUse{id: id}]}} = run(OpenAI, request(chunks: [chunk]))
      assert id == "call_0"
    end
  end

  describe "auth schemes" do
    test "anthropic sends its own header by default and a bearer token when asked" do
      chunks = anthropic_stream()

      assert {:ok, %Response{}} = run(Anthropic, request(chunks: chunks))
      [sent] = FakeTransport.drain_requests()
      assert Req.Request.get_header(sent, "x-api-key") == ["test-key"]
      assert Req.Request.get_header(sent, "authorization") == []

      assert {:ok, %Response{}} = run(Anthropic, %{request(chunks: chunks) | auth: :bearer})
      [sent] = FakeTransport.drain_requests()
      assert Req.Request.get_header(sent, "authorization") == ["Bearer test-key"]
      assert Req.Request.get_header(sent, "x-api-key") == []
    end
  end

  # The agent's first-byte limit is met by any response, the stream's or an error's: the
  # adapter says so before it reads the chunk, so the message precedes every delta.
  describe "the first byte" do
    test "is announced before anything is read from a stream, by both adapters" do
      assert {:ok, %Response{}} = run(Anthropic, request(chunks: anthropic_stream()))
      assert first_message() == :llm_first_byte

      assert {:ok, %Response{}} =
               run(OpenAI, %{request(chunks: ["data: [DONE]\n\n"]) | model: "gpt-5"})

      assert first_message() == :llm_first_byte
    end

    test "is announced for an error's body too, once per response" do
      request = request(chunks: anthropic_stream(), fail_first: 1, fail_status: 500, max_retries: 1)
      assert {:ok, %Response{}} = run(Anthropic, request)

      {:messages, messages} = Process.info(self(), :messages)
      assert Enum.count(messages, &match?({:llm_first_byte, _ref}, &1)) == 2
      assert Enum.count(messages, &match?({:llm_headers, _ref, %Gateway{}}, &1)) == 2
    end
  end

  # A call goes with a name a gateway's log can be searched by: the request's own, on every
  # attempt of the call, and a new one for a request that has none.
  describe "the call's name" do
    test "is sent as x-request-id on every attempt, by both adapters" do
      anthropic = request(chunks: anthropic_stream(), fail_first: 1, fail_status: 500, max_retries: 1)
      openai = request(chunks: ["data: [DONE]\n\n"], fail_first: 1, fail_status: 500, max_retries: 1)

      for {adapter, request} <- [{Anthropic, anthropic}, {OpenAI, %{openai | model: "gpt-5"}}] do
        request = %{request | request_id: "call-1"}

        assert {:ok, %Response{}} = run(adapter, request)
        sent = FakeTransport.drain_requests()
        assert length(sent) == 2
        assert Enum.all?(sent, &(Req.Request.get_header(&1, "x-request-id") == ["call-1"]))
      end
    end

    test "is made where the request has none, new each time" do
      assert {:ok, %Response{}} = run(Anthropic, request(chunks: anthropic_stream()))
      assert {:ok, %Response{}} = run(Anthropic, request(chunks: anthropic_stream()))
      [first, second] = FakeTransport.drain_requests()

      assert [id] = Req.Request.get_header(first, "x-request-id")
      assert Req.Request.get_header(second, "x-request-id") != [id]
    end
  end

  describe "temperature" do
    defp body_of(adapter, model, overrides) do
      chunks = if adapter == OpenAI, do: openai_stream(), else: anthropic_stream()
      request = %Request{request(chunks: chunks, model: model) | temperature: 0.2}
      {:ok, _response} = run(adapter, struct!(request, overrides))
      [sent] = FakeTransport.drain_requests()
      FakeTransport.body(sent)
    end

    test "no temperature goes beside thinking" do
      body = body_of(Anthropic, "claude-opus-4-6", reasoning_effort: "low")
      assert body["thinking"]
      refute Map.has_key?(body, "temperature")
    end

    test "none goes to a model that takes adaptive thinking, asked to think or not" do
      refute Map.has_key?(body_of(Anthropic, "claude-opus-5-6", reasoning_effort: "low"), "temperature")
      refute Map.has_key?(body_of(Anthropic, "claude-opus-5-6", []), "temperature")
      refute Map.has_key?(body_of(Anthropic, "house-model", thinking: :adaptive), "temperature")
      refute Map.has_key?(body_of(OpenAI, "claude-opus-5-6", []), "temperature")
    end

    test "one goes to Opus 4.6 with no effort" do
      assert body_of(Anthropic, "claude-opus-4-6", [])["temperature"] == 0.2
      assert body_of(OpenAI, "gpt-4o", [])["temperature"] == 0.2
    end

    test "the compatible adapter sends none beside an effort, and one beside effort none" do
      refute Map.has_key?(body_of(OpenAI, "gpt-5", reasoning_effort: "high"), "temperature")
      assert body_of(OpenAI, "gpt-5", reasoning_effort: "none")["temperature"] == 0.2
    end
  end

  defp first_message do
    {:messages, messages} = Process.info(self(), :messages)

    messages
    |> Enum.find_value(fn
      {kind, _ref} when kind in [:llm_first_byte] -> kind
      {kind, _ref, _payload} when kind in [:llm_delta, :llm_usage] -> kind
      _other -> nil
    end)
    |> tap(fn _ -> flush() end)
  end

  defp flush do
    receive do
      _message -> flush()
    after
      0 -> :ok
    end
  end

  # -- helpers ----------------------------------------------------------------

  defp run(adapter, request) do
    ref = make_ref()
    :ok = adapter.stream(request, self(), ref)

    receive do
      {:llm_done, ^ref, response} -> {:ok, response}
      {:llm_error, ^ref, reason} -> {:error, reason}
    after
      15_000 -> {:error, :timeout}
    end
  end

  # What the stream told the agent before its answer, in order: each usage report, and that
  # a delta came between them.
  defp reported do
    {:messages, messages} = Process.info(self(), :messages)

    for {kind, _ref, payload} when kind in [:llm_usage, :llm_delta] <- messages do
      if kind == :llm_usage, do: {kind, payload}, else: kind
    end
  end

  defp request(opts) do
    transport =
      FakeTransport.adapter(
        chunks: Keyword.get(opts, :chunks, []),
        fail_first: Keyword.get(opts, :fail_first, 0),
        fail_status: Keyword.get(opts, :fail_status, 429),
        fail_body: Keyword.get(opts, :fail_body, "slow down"),
        transport_error: Keyword.get(opts, :transport_error, 0),
        headers: Keyword.get(opts, :headers, %{}),
        record: self()
      )

    %Request{
      model: Keyword.get(opts, :model, "claude-sonnet-5"),
      messages: Keyword.get(opts, :messages, [Message.user("hello")]),
      system: "You are a test.",
      tools: [
        %{
          name: "read_file",
          description: "Read a file.",
          schema: %{"type" => "object", "properties" => %{"path" => %{"type" => "string"}}}
        }
      ],
      base_url: Keyword.get(opts, :base_url),
      api_key: Keyword.get(opts, :api_key, "test-key"),
      reasoning_effort: Keyword.get(opts, :reasoning_effort),
      max_retries: Keyword.get(opts, :max_retries, 0),
      timeout_ms: 10_000,
      extra: %{req_adapter: transport}
    }
  end

  defp anthropic_stream do
    [
      ~s(event: message_start\ndata: {"type":"message_start","message":{"usage":{"input_tokens":25,"output_tokens":1}}}\n\n),
      ~s(event: content_block_start\ndata: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}\n\n),
      ~s(event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Let me "}}\n\n),
      ~s(event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"look."}}\n\n),
      ~s(event: content_block_start\ndata: {"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"toolu_1","name":"read_file"}}\n\n),
      ~s(event: content_block_delta\ndata: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\\"path\\":"}}\n\n),
      ~s(event: content_block_delta\ndata: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"\\"lib/a.ex\\"}"}}\n\n),
      ~s(event: message_delta\ndata: {"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":7}}\n\n),
      ~s(event: message_stop\ndata: {"type":"message_stop"}\n\n)
    ]
  end

  defp anthropic_thinking_stream do
    [
      ~s(event: message_start\ndata: {"type":"message_start","message":{"usage":{"input_tokens":25,"output_tokens":1}}}\n\n),
      ~s(event: content_block_start\ndata: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}\n\n),
      ~s(event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"I should "}}\n\n),
      ~s(event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"read the file."}}\n\n),
      ~s(event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"sig123"}}\n\n),
      ~s(event: content_block_start\ndata: {"type":"content_block_start","index":1,"content_block":{"type":"redacted_thinking","data":"ENCRYPTED"}}\n\n),
      ~s(event: content_block_start\ndata: {"type":"content_block_start","index":2,"content_block":{"type":"text","text":""}}\n\n),
      ~s(event: content_block_delta\ndata: {"type":"content_block_delta","index":2,"delta":{"type":"text_delta","text":"Let me look."}}\n\n),
      ~s(event: content_block_start\ndata: {"type":"content_block_start","index":3,"content_block":{"type":"tool_use","id":"toolu_1","name":"read_file"}}\n\n),
      ~s(event: content_block_delta\ndata: {"type":"content_block_delta","index":3,"delta":{"type":"input_json_delta","partial_json":"{\\"path\\":\\"lib/a.ex\\"}"}}\n\n),
      ~s(event: message_delta\ndata: {"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":7}}\n\n)
    ]
  end

  defp anthropic_text_only do
    [
      ~s(event: message_start\ndata: {"type":"message_start","message":{"usage":{"input_tokens":5,"output_tokens":1}}}\n\n),
      ~s(event: content_block_start\ndata: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}\n\n),
      ~s(event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hello."}}\n\n),
      ~s(event: message_delta\ndata: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":2}}\n\n)
    ]
  end

  defp openai_stream do
    [
      ~s(data: {"choices":[{"delta":{"role":"assistant","content":"Check"}}]}\n\ndata: {"choices":[{"delta":{"content":"ing."}}]}\n\n),
      ~s(data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_abc","type":"function","function":{"name":"read_file","arguments":""}}]}}]}\n\n),
      ~s(data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\\"path\\":"}}]}}]}\n\n),
      ~s(data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\\"lib/a.ex\\"}"}}]}}]}\n\n),
      ~s(data: {"choices":[{"delta":{},"finish_reason":"tool_calls"}],"usage":{"prompt_tokens":31,"completion_tokens":9}}\n\n),
      ~s(data: [DONE]\n\n)
    ]
  end

  defp openai_text_only do
    ~s(data: {"choices":[{"delta":{"content":"Hello."}}]}\n\ndata: {"choices":[{"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":3,"completion_tokens":2}}\n\ndata: [DONE]\n\n)
  end
end
