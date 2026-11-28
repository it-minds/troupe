defmodule Troupe.LLM.AnthropicGatewayTest do
  @moduledoc """
  The `anthropic` provider pointed at a gateway that speaks Anthropic's Messages API (issue
  #1048), on a real socket: what reaches the gateway is what the provider sends to
  Anthropic itself. A LiteLLM proxy takes such a call in two places, its own `/v1/messages`
  at the proxy's root and its `/anthropic` pass-through, and both are here.

  Three things a gateway has to pass on for prompt caching and thinking to work as they do
  direct: the `cache_control` marks, the `output_config` that carries adaptive thinking's
  effort, and the `anthropic-beta` header that the thinking-binding field needs beside it.
  What a gateway does with them after that is the gateway's (`docs/admin/integrations.md`
  §5 says what LiteLLM needs); these tests say none of them is lost on Troupe's side.
  """

  use ExUnit.Case, async: true

  alias Troupe.LLM.{Message, Reasoning, Request, ToolResult, ToolUse}
  alias Troupe.LLM.Providers.Anthropic
  alias Troupe.Test.LoopbackHTTP

  @binding_beta "thinking-binding-controls-2026-08-01"
  @mark %{"type" => "ephemeral"}

  setup do
    gateway = start_gateway()
    on_exit(fn -> :gen_tcp.close(gateway.listener) end)
    %{gateway: gateway}
  end

  for {route, prefix, auth} <- [
        {"LiteLLM's /v1/messages", "", :bearer},
        {"LiteLLM's /anthropic pass-through", "/anthropic", :api_key}
      ] do
    describe "through #{route}" do
      setup %{gateway: gateway} do
        %{base_url: gateway.base_url <> unquote(prefix), path: unquote(prefix) <> "/v1/messages"}
      end

      test "the cache marks reach the gateway where they are put direct", context do
        {head, body} = call(context.base_url, cached(unquote(auth)))

        assert path(head) == context.path

        # The tools' last, the system prompt's stable part with the task list after it, and
        # the last block of each of the last two user messages: nothing else is marked.
        assert List.last(body["tools"])["cache_control"] == @mark
        refute Map.has_key?(hd(body["tools"]), "cache_control")

        assert [%{"cache_control" => @mark, "text" => "You are a test."}, tail] = body["system"]
        refute Map.has_key?(tail, "cache_control")

        marked =
          for {message, index} <- Enum.with_index(body["messages"]),
              block <- message["content"],
              Map.has_key?(block, "cache_control"),
              do: {index, block["cache_control"]}

        assert marked == [{0, @mark}, {2, @mark}]
      end

      test "adaptive thinking's output_config and the binding beta reach the gateway", context do
        {head, body} = call(context.base_url, bound(unquote(auth)))
        headers = LoopbackHTTP.headers(head)

        assert headers["anthropic-beta"] == @binding_beta
        assert headers["anthropic-version"] == "2023-06-01"
        assert auth_sent(headers) == unquote(auth)

        assert body["output_config"] == %{"effort" => "high"}

        assert body["thinking"] == %{
                 "type" => "adaptive",
                 "display" => "summarized",
                 "block_binding" => %{"prefix_mismatch_behavior" => "drop_block"}
               }

        # The kept thinking goes back with its signature, which is what the binding is about.
        assert [%{"type" => "thinking", "signature" => "sig-opus-1"}, %{"type" => "tool_use"}] =
                 Enum.at(body["messages"], 1)["content"]
      end
    end
  end

  # -- the gateway -------------------------------------------------------------

  # One loopback port that answers every request with one short streamed reply and tells
  # the test what it was sent, head and decoded body.
  defp start_gateway do
    {:ok, listener} =
      :gen_tcp.listen(0, [
        :binary,
        active: false,
        packet: :raw,
        reuseaddr: true,
        ip: {127, 0, 0, 1}
      ])

    {:ok, port} = :inet.port(listener)
    test = self()
    acceptor = spawn(fn -> accept(listener, test) end)
    :ok = :gen_tcp.controlling_process(listener, acceptor)
    %{base_url: "http://127.0.0.1:#{port}", listener: listener}
  end

  defp accept(listener, test) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        with {:ok, request} <- LoopbackHTTP.read_request(socket) do
          [head, body] = String.split(request, "\r\n\r\n", parts: 2)
          send(test, {:gateway_request, head, Jason.decode!(body)})
          :gen_tcp.send(socket, LoopbackHTTP.respond(200, "text/event-stream", reply()))
        end

        :gen_tcp.close(socket)
        accept(listener, test)

      {:error, _closed} ->
        :ok
    end
  end

  defp reply do
    [
      LoopbackHTTP.event("message_start", %{
        type: "message_start",
        message: %{usage: %{input_tokens: 5, output_tokens: 1}}
      }),
      LoopbackHTTP.event("content_block_start", %{
        type: "content_block_start",
        index: 0,
        content_block: %{type: "text", text: ""}
      }),
      LoopbackHTTP.event("content_block_delta", %{
        type: "content_block_delta",
        index: 0,
        delta: %{type: "text_delta", text: "Hello."}
      }),
      LoopbackHTTP.event("message_delta", %{
        type: "message_delta",
        delta: %{stop_reason: "end_turn"},
        usage: %{output_tokens: 2}
      })
    ]
  end

  defp call(base_url, %Request{} = request) do
    ref = make_ref()
    :ok = Anthropic.stream(%{request | base_url: base_url}, self(), ref)

    assert_receive {:llm_done, ^ref, _response}, 10_000
    assert_received {:gateway_request, head, body}
    {head, body}
  end

  defp path(head), do: head |> String.split(" ", parts: 3) |> Enum.at(1)

  defp auth_sent(%{"authorization" => "Bearer gateway-key"} = headers),
    do: if(Map.has_key?(headers, "x-api-key"), do: :both, else: :bearer)

  defp auth_sent(%{"x-api-key" => "gateway-key"}), do: :api_key

  # -- requests ----------------------------------------------------------------

  # A tool-use turn's request as the agent makes one: caching on, a task list after the
  # system prompt, two tools.
  defp cached(auth) do
    %{
      request(auth)
      | cache: true,
        system_tail: "<task_list>\n[~] [a] read notes\n</task_list>",
        messages: tool_turn(Message.assistant([tool_use()]))
    }
  end

  # The same turn on a model that thinks adaptively, at an effort, with its signed thinking
  # handed back under `thinking_binding: drop_block`.
  defp bound(auth) do
    thought =
      Message.assistant([
        %Reasoning{provider: :anthropic, text: "", signature: "sig-opus-1"},
        tool_use()
      ])

    %{
      request(auth)
      | model: "claude-opus-5-5",
        reasoning_effort: "high",
        thinking_binding: "drop_block",
        messages: tool_turn(thought)
    }
  end

  defp tool_use, do: %ToolUse{id: "toolu_1", name: "read_file", input: %{"path" => "notes.txt"}}

  defp tool_turn(assistant) do
    [
      Message.user("read notes.txt"),
      assistant,
      Message.tool_results([
        %ToolResult{tool_use_id: "toolu_1", content: "a tab is two spaces", error?: false}
      ])
    ]
  end

  defp request(auth) do
    %Request{
      model: "claude-sonnet-5",
      messages: [Message.user("hello")],
      system: "You are a test.",
      tools: [
        %{name: "grep", description: "Search.", schema: %{"type" => "object"}},
        %{name: "read_file", description: "Read a file.", schema: %{"type" => "object"}}
      ],
      api_key: "gateway-key",
      auth: auth,
      max_retries: 0,
      timeout_ms: 10_000
    }
  end
end
