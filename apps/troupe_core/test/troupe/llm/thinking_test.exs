defmodule Troupe.LLM.ThinkingTest do
  @moduledoc """
  The thinking a reasoning effort sends to Anthropic, in the form each model takes
  (Decision 780): adaptive thinking with an effort level for the models that refuse a
  budget, a `budget_tokens` for those that still take one, and a refusal said in words
  that name the setting to change.

  The request bodies are compared against bodies written out in full, the way the API's
  documentation of 2026-10-05 has each form, through the adapter's real Req pipeline.
  """

  use ExUnit.Case, async: true

  alias Troupe.LLM.{Catalog, Message, Provider, Reasoning, Request, Response, ToolResult, ToolUse}
  alias Troupe.LLM.Providers.Anthropic
  alias Troupe.Test.FakeTransport

  # What a request for Claude Opus 5.5 at `reasoning_effort: high` goes out as.
  @opus_5_5_high ~S"""
  {
    "model": "claude-opus-5-5",
    "max_tokens": 20480,
    "stream": true,
    "system": "You are a test.",
    "messages": [{"role": "user", "content": [{"type": "text", "text": "hello"}]}],
    "thinking": {"type": "adaptive", "display": "summarized"},
    "output_config": {"effort": "high"}
  }
  """

  # And for Claude Haiku 4.5 at `reasoning_effort: medium`, as it went before.
  @haiku_4_5_medium ~S"""
  {
    "model": "claude-haiku-4-5",
    "max_tokens": 12288,
    "stream": true,
    "system": "You are a test.",
    "messages": [{"role": "user", "content": [{"type": "text", "text": "hello"}]}],
    "thinking": {"type": "enabled", "budget_tokens": 8192}
  }
  """

  # The second request of a tool-use turn to Claude Opus 5.5 with no `reasoning_effort`
  # (#427, Decision 805): the thinking the first call streamed goes back as it came, its
  # text empty as the newest models send it unless asked for a summary, with its signature,
  # and the request still asks for nothing.
  @opus_5_5_tool_turn ~S"""
  {
    "model": "claude-opus-5-5",
    "max_tokens": 8192,
    "stream": true,
    "system": "You are a test.",
    "messages": [
      {"role": "user", "content": [{"type": "text", "text": "read notes.txt"}]},
      {"role": "assistant", "content": [
        {"type": "thinking", "thinking": "", "signature": "sig-opus-1"},
        {"type": "tool_use", "id": "toolu_1", "name": "read_file", "input": {"path": "notes.txt"}}
      ]},
      {"role": "user", "content": [
        {"type": "tool_result", "tool_use_id": "toolu_1", "content": "a tab is two spaces", "is_error": false}
      ]}
    ]
  }
  """

  # What the API answers a request whose thinking block a changed conversation no longer
  # vouches for, as its documentation had it on 2026-10-06.
  @bound_elsewhere "messages.1.content.0: Invalid `signature` in `thinking` block. The block " <>
                     "is bound to a different conversation. Remove the block, or set " <>
                     "`thinking.block_binding.prefix_mismatch_behavior` to \"drop_block\"."

  describe "a model that thinks without being asked" do
    test "a tool-use turn with no reasoning_effort sends the previous call's thinking back" do
      assert {:ok, response} =
               run(request("claude-opus-5-5", nil, chunks: thinking_then_tool("sig-opus-1")))

      assert [%Reasoning{provider: :anthropic, text: "", signature: "sig-opus-1"}, %ToolUse{}] =
               response.content

      FakeTransport.drain_requests()

      second = %{request("claude-opus-5-5", nil) | messages: tool_turn(response)}
      assert sent(second) == Jason.decode!(@opus_5_5_tool_turn)
    end

    test "every model that thinks unasked keeps its thinking, and one that does not drops it" do
      for model <- [
            "claude-opus-5-5",
            "claude-opus-5",
            "claude-sonnet-5-5",
            "claude-sonnet-5",
            "claude-fable-5-1",
            "claude-fable-5",
            "claude-mythos-5-1",
            "eu.anthropic.claude-opus-5",
            "anthropic/claude-sonnet-5-5"
          ] do
        body = sent(%{request(model, nil) | messages: tool_turn(thought())})
        assert replayed(body) == ["thinking", "tool_use"], model
        refute Map.has_key?(body, "thinking"), model
      end

      for model <- [
            "claude-opus-4-8",
            "claude-opus-4-7",
            "claude-opus-4-6",
            "claude-sonnet-4-6",
            "claude-haiku-4-5",
            "claude-3-7-sonnet-20250219",
            "house-model"
          ] do
        assert replayed(sent(%{request(model, nil) | messages: tool_turn(thought())})) ==
                 ["tool_use"],
               model
      end
    end

    # Decision 867: the ones whose blocks are bound to the conversation, the tools among it,
    # by name as `thinks_unasked?/1` reads it.
    test "Haiku from 5 thinks unasked, 4.5 does not" do
      assert Catalog.thinks_unasked?("claude-haiku-5-5")
      assert Catalog.thinks_unasked?("eu.anthropic.claude-haiku-5")
      refute Catalog.thinks_unasked?("claude-haiku-4-5")
    end

    test "every listing shape says whether a model reasons, and the cache file keeps it" do
      anthropic = fn capabilities ->
        [entry] = Catalog.parse(:anthropic, %{"data" => [%{"id" => "m", "capabilities" => capabilities}]})
        entry.reasoning
      end

      assert anthropic.(%{"thinking" => %{"supported" => false}}) == false
      assert anthropic.(%{"thinking" => %{"types" => %{"adaptive" => %{"supported" => true}}}}) == true
      assert anthropic.(%{}) == nil

      litellm = fn flag ->
        row = %{"model_group" => "m", "mode" => "chat", "max_input_tokens" => 1000}
        row = if flag == :absent, do: row, else: Map.put(row, "supports_reasoning", flag)
        [entry] = Catalog.parse(:litellm, %{"data" => [row]})
        entry.reasoning
      end

      assert litellm.(true) == true
      assert litellm.(false) == false
      assert litellm.(:absent) == nil

      for shape <- [:openai, :openrouter], flag <- [true, false, nil] do
        row =
          case {shape, flag} do
            {:openai, nil} -> %{"id" => "m"}
            {:openai, _} -> %{"id" => "m", "supports_reasoning" => flag}
            {:openrouter, nil} -> %{"id" => "m"}
            {:openrouter, true} -> %{"id" => "m", "supported_parameters" => ["temperature", "reasoning"]}
            {:openrouter, false} -> %{"id" => "m", "supported_parameters" => ["temperature"]}
          end

        [entry] = Catalog.parse(shape, %{"data" => [row]})
        assert entry.reasoning == flag, "#{shape} #{inspect(flag)}"
        assert Catalog.from_map("m", Catalog.to_map(entry)).reasoning == flag
      end
    end

    test "Fable from 5.1, Opus and Sonnet from 5.5 bind their thinking, and later versions" do
      for model <- [
            "claude-opus-5-5",
            "claude-sonnet-5-5",
            "claude-fable-5-1",
            "claude-opus-6",
            "claude-sonnet-5-6-20261101",
            "eu.anthropic.claude-sonnet-5-5-v1:0",
            "anthropic/claude-fable-5-1"
          ] do
        assert Catalog.binds_thinking?(model), model
      end

      for model <- [
            "claude-opus-5",
            "claude-opus-5-20260301",
            "claude-sonnet-5",
            "claude-fable-5",
            "claude-mythos-5-1",
            "claude-opus-4-8",
            "claude-haiku-5-5",
            "qwen3-235b",
            nil
          ] do
        refute Catalog.binds_thinking?(model), inspect(model)
      end
    end

    # Decision 871: a name that hides the model is said to bind by its entry, its provider
    # or the provider's own list, in that order, before the name is read.
    test "binds_thinking on a model's entry, its provider or its listing comes before its name" do
      smart = %{id: "smart", context: nil, max_output: nil, reasoning_effort: nil}
      said = Map.put(smart, :binds_thinking, true)
      sonnet = %{smart | id: "eu.anthropic.claude-sonnet-5-5"}
      listed = %{"gw/smart" => %Catalog{id: "gw/smart", binds_thinking: true}}

      binds? = fn provider_flag, models, catalog ->
        provider =
          %{type: :anthropic, base_url: "https://gw.example.test", api_key: "k", auth: :api_key}
          |> Map.merge(%{source: :yaml, models: models})

        provider =
          if is_boolean(provider_flag),
            do: Map.put(provider, :binds_thinking, provider_flag),
            else: provider

        config = %Troupe.Config{providers: %{"gw" => provider}, catalog: catalog}
        Troupe.Config.binds_thinking?(config, "gw/" <> hd(Map.keys(models)))
      end

      refute binds?.(nil, %{"smart" => smart}, %{})
      assert binds?.(true, %{"smart" => smart}, %{})
      assert binds?.(nil, %{"smart" => said}, %{})
      refute binds?.(true, %{"smart" => %{said | binds_thinking: false}}, %{})
      assert binds?.(nil, %{"smart" => smart}, listed)
      refute binds?.(false, %{"smart" => smart}, listed)

      # Its name, last: the wire id a gateway renamed it to, and a bare id.
      assert binds?.(nil, %{"sonnet" => sonnet}, %{})
      refute binds?.(false, %{"sonnet" => sonnet}, %{})
      assert Troupe.Config.binds_thinking?(%Troupe.Config{}, "claude-opus-5-5")
      refute Troupe.Config.binds_thinking?(%Troupe.Config{}, "claude-opus-5")
    end

    test "binds_thinking is read from a provider's and a model's entry, and a listing's" do
      dir = Path.join(System.tmp_dir!(), "troupe-binds-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)

      File.write!(Path.join(dir, "config.yaml"), """
      providers:
        gw:
          type: anthropic
          base_url: https://gw.example.test
          binds_thinking: true
          models:
            smart: {id: smart}
            plain: {id: plain, binds_thinking: false}
      """)

      config = Troupe.Config.load(nil, [], user_path: Path.join(dir, "config.yaml"))
      assert config.providers["gw"].binds_thinking
      assert Troupe.Config.binds_thinking?(config, "gw/smart")
      refute Troupe.Config.binds_thinking?(config, "gw/plain")
      refute Map.has_key?(config.providers["gw"].models["smart"], :binds_thinking)

      group = %{"model_group" => "smart", "mode" => "chat", "max_input_tokens" => 1000}
      [entry] = Catalog.parse(:litellm, %{"data" => [Map.put(group, "binds_thinking", true)]})
      assert entry.binds_thinking
      assert [%Catalog{binds_thinking: nil}] = Catalog.parse(:litellm, %{"data" => [group]})
      assert %Catalog{binds_thinking: true} = Catalog.from_map("smart", Catalog.to_map(entry))
      assert %Catalog{binds_thinking: nil} = Catalog.from_map("smart", %{"context" => 1000})
    end

    test "an effort of none sends no thinking field, and the thinking the model did goes back" do
      for effort <- ["none", "off"] do
        body = sent(%{request("claude-opus-5-5", effort) | messages: tool_turn(thought())})
        assert replayed(body) == ["thinking", "tool_use"], effort
        refute Map.has_key?(body, "thinking"), effort
      end
    end

    test "a block bound to another conversation sends the call once more, without the thinking" do
      for effort <- [nil, "high"] do
        refused_once =
          request("claude-opus-5-5", effort, fail: @bound_elsewhere, fail_first: 1)

        assert {:ok, _response} = run(%{refused_once | messages: tool_turn(thought())})
        [refused, resent] = Enum.map(FakeTransport.drain_requests(), &FakeTransport.body/1)

        assert replayed(refused) == ["thinking", "tool_use"], inspect(effort)
        assert replayed(resent) == ["tool_use"], inspect(effort)
        assert Map.delete(refused, "messages") == Map.delete(resent, "messages")
      end

      # Once: a second refusal is the turn's error, said in the provider's words.
      refused = request("claude-opus-5-5", nil, fail: @bound_elsewhere)
      assert {:error, reason} = run(%{refused | messages: tool_turn(thought())})
      assert length(FakeTransport.drain_requests()) == 2
      assert Provider.describe_error(reason) =~ "the provider answered 400 (messages.1.content.0"

      # And a 400 about anything else is not sent again.
      refused = request("claude-opus-5-5", nil, fail: "tools.0: bad schema")

      assert {:error, {:http_status, 400, "tools.0: bad schema"}} =
               run(%{refused | messages: tool_turn(thought())})

      assert length(FakeTransport.drain_requests()) == 1
    end
  end

  # Issue #465's first option (Decision 815): Anthropic's thinking-binding beta, sent only
  # when `thinking_binding` asks for it, and then only on a request that hands thinking back.
  describe "the thinking-binding beta" do
    @drop_block %{"prefix_mismatch_behavior" => "drop_block"}

    test "is not sent unless asked for, whatever the model and the effort" do
      for model <- ["claude-opus-5-5", "claude-sonnet-5-5", "claude-opus-4-8"],
          effort <- [nil, "high"],
          binding <- [nil, "default"] do
        sent = sent_request(bound(model, effort, binding))
        assert Req.Request.get_header(sent, "anthropic-beta") == [], "#{model} #{inspect(effort)}"
        refute get_in(FakeTransport.body(sent), ["thinking", "block_binding"])
      end
    end

    test "asked for, a request that hands thinking back carries the header and drop_block" do
      sent = sent_request(bound("claude-opus-5-5", nil, "drop_block"))
      body = FakeTransport.body(sent)

      assert Req.Request.get_header(sent, "anthropic-beta") == [
               "thinking-binding-controls-2026-08-01"
             ]

      # With no effort the model thinks as it would with no field; the field is there to
      # carry the binding, and asks for no summary and no effort.
      assert body["thinking"] == %{"type" => "adaptive", "block_binding" => @drop_block}
      refute Map.has_key?(body, "output_config")
      assert body["max_tokens"] == 8_192
      assert replayed(body) == ["thinking", "tool_use"]

      # Beside the thinking an effort asks for, in either form.
      body = FakeTransport.body(sent_request(bound("claude-opus-5-5", "high", "drop_block")))

      assert body["thinking"] == %{
               "type" => "adaptive",
               "display" => "summarized",
               "block_binding" => @drop_block
             }

      assert body["output_config"] == %{"effort" => "high"}

      body = FakeTransport.body(sent_request(bound("claude-haiku-4-5", "medium", "drop_block")))

      assert body["thinking"] == %{
               "type" => "enabled",
               "budget_tokens" => 8_192,
               "block_binding" => @drop_block
             }

      # A request that hands no thinking back has nothing to bind.
      sent = sent_request(bound("claude-opus-4-8", nil, "drop_block"))
      assert Req.Request.get_header(sent, "anthropic-beta") == []
      refute Map.has_key?(FakeTransport.body(sent), "thinking")
    end

    test "the blocks the API dropped are on the response, and so is a call sent again without them" do
      dropped = [
        ~s({"type":"thinking_dropped","path":"messages.1.content.0","reason":"prefix_binding_mismatch"}),
        ~s({"type":"thinking_dropped","path":"messages.3.content.0","reason":"prefix_binding_mismatch"}),
        ~s({"type":"thinking_mismatch_allowed","path":"messages.5.content.0","reason":"prefix_binding_mismatch"})
      ]

      start =
        ~s(event: message_start\ndata: {"type":"message_start","message":{"usage":{"input_tokens":5,"output_tokens":1},"input_transformations":[#{Enum.join(dropped, ",")}]}}\n\n)

      request = bound("claude-opus-5-5", nil, "drop_block", chunks: [start | tl(text_only())])
      assert {:ok, response} = run(request)
      assert Map.get(response, :thinking_dropped) == 2
      refute Map.get(response, :thinking_resent)

      # The no-beta way on (Decision 805): refused once, and sent again with no thinking.
      refused_once = request("claude-opus-5-5", nil, fail: @bound_elsewhere, fail_first: 1)
      assert {:ok, response} = run(%{refused_once | messages: tool_turn(thought())})
      assert Map.get(response, :thinking_resent) == true
      assert Map.get(response, :thinking_dropped) == 0

      assert {:ok, plain} = run(request("claude-opus-5-5", nil))
      assert Map.get(plain, :thinking_resent) == false
      assert Map.get(plain, :thinking_dropped) == 0
    end

    # Issue #591: `error` asks the API for the refusal an enforced account gets, so the live
    # bench can measure one without a patched build; the refusal is answered as one is.
    test "thinking_binding: error carries the header and asks for the refusal" do
      sent = sent_request(bound("claude-opus-5-5", nil, "error"))

      assert Req.Request.get_header(sent, "anthropic-beta") == [
               "thinking-binding-controls-2026-08-01"
             ]

      assert FakeTransport.body(sent)["thinking"] == %{
               "type" => "adaptive",
               "block_binding" => %{"prefix_mismatch_behavior" => "error"}
             }

      body = FakeTransport.body(sent_request(bound("claude-opus-5-5", "high", "error")))
      assert body["thinking"]["block_binding"] == %{"prefix_mismatch_behavior" => "error"}
      assert body["thinking"]["type"] == "adaptive"

      # Refused, the call goes once more with no thinking, so nothing to bind (Decision 805).
      refused_once = bound("claude-opus-5-5", nil, "error", fail: @bound_elsewhere, fail_first: 1)
      assert {:ok, response} = run(refused_once)
      assert Map.get(response, :thinking_resent) == true
      [refused, resent] = FakeTransport.drain_requests()
      assert FakeTransport.body(refused)["thinking"]["block_binding"]
      assert replayed(FakeTransport.body(resent)) == ["tool_use"]
      assert Req.Request.get_header(resent, "anthropic-beta") == []
      refute Map.has_key?(FakeTransport.body(resent), "thinking")

      # A request that hands no thinking back has nothing to bind.
      sent = sent_request(bound("claude-opus-4-8", nil, "error"))
      assert Req.Request.get_header(sent, "anthropic-beta") == []
    end

    # Issue #591: what the API says about a mismatch, in its response header, is kept on the
    # response: its own words for the kind of edit and where it is, and nothing else.
    test "the API's prefix-mismatch header is kept, cut to the words it diagnoses with" do
      header = "anthropic-thinking-prefix-mismatch"

      diagnosis =
        "kind=system_changed; pattern=system_rerendered; sections=system; " <>
          "changed_validated=system.0; item=Answer in one sentence.; note=\"the user's words\""

      kept =
        "kind=system_changed; pattern=system_rerendered; sections=system; changed_validated=system.0"

      # On the refusal, carried to the call sent again without the thinking.
      refused_once =
        bound("claude-opus-5-5", nil, "error",
          fail: @bound_elsewhere,
          fail_first: 1,
          fail_headers: %{header => [diagnosis]}
        )

      assert {:ok, response} = run(refused_once)
      assert Map.get(response, :prefix_mismatch) == kept

      # On a response whose blocks the beta dropped.
      dropped =
        ~s(event: message_start\ndata: {"type":"message_start","message":{"usage":{"input_tokens":5,"output_tokens":1},"input_transformations":[{"type":"thinking_dropped","path":"messages.1.content.0","reason":"prefix_binding_mismatch"}]}}\n\n)

      request =
        bound("claude-opus-5-5", nil, "drop_block",
          chunks: [dropped | tl(text_only())],
          headers: %{
            header => ["kind=tools_changed; pattern=tool_set_changed; changed_validated=tools"]
          }
        )

      assert {:ok, response} = run(request)

      assert Map.get(response, :prefix_mismatch) ==
               "kind=tools_changed; pattern=tool_set_changed; changed_validated=tools"

      # A header with nothing in its words is kept as having been there; none, as nothing.
      request =
        bound("claude-opus-5-5", nil, "drop_block", headers: %{header => ["the user's words"]})

      assert {:ok, response} = run(request)
      assert Map.get(response, :prefix_mismatch) == "unrecognised"

      assert {:ok, plain} = run(request("claude-opus-5-5", nil))
      assert Map.get(plain, :prefix_mismatch) == nil
    end
  end

  describe "Anthropic's newest models" do
    test "a reasoning effort sends adaptive thinking and the effort, not a budget" do
      assert sent("claude-opus-5-5", "high") == Jason.decode!(@opus_5_5_high)
    end

    test "every model that refuses a budget gets the newer form, a gateway's renaming too" do
      for model <- [
            "claude-opus-5-5",
            "claude-opus-5",
            "claude-opus-4-8",
            "claude-opus-4-7",
            "claude-sonnet-5-5",
            "claude-sonnet-5",
            "claude-fable-5-1",
            "claude-fable-5",
            "claude-mythos-5-1",
            "eu.anthropic.claude-opus-5",
            "anthropic/claude-sonnet-5-5"
          ] do
        body = sent(model, "medium")
        assert body["thinking"] == %{"type" => "adaptive", "display" => "summarized"}, model
        assert body["output_config"] == %{"effort" => "medium"}, model
        assert body["max_tokens"] == 8_192 + 4_096, "#{model}: the cap still holds the thinking"
      end
    end

    test "Troupe's levels and budgets map onto Anthropic's five levels" do
      for {effort, level} <- [
            {"minimal", "low"},
            {"low", "low"},
            {"medium", "medium"},
            {"high", "high"},
            {"xhigh", "xhigh"},
            {"max", "max"},
            {"1024", "low"},
            {"4096", "low"},
            {"8192", "medium"},
            {"12000", "high"},
            {"16384", "high"},
            {"32768", "xhigh"},
            {"64000", "max"}
          ] do
        assert sent("claude-sonnet-5-5", effort)["output_config"] == %{"effort" => level}, effort
      end
    end

    test "no effort, or none, sends no thinking at all" do
      for effort <- [nil, "none", "off", "500"] do
        body = sent("claude-opus-5-5", effort)
        refute Map.has_key?(body, "thinking"), inspect(effort)
        refute Map.has_key?(body, "output_config"), inspect(effort)
        assert body["max_tokens"] == 8_192
      end
    end
  end

  describe "models that still take a budget" do
    test "a reasoning effort sends budget_tokens, as it did before" do
      assert sent("claude-haiku-4-5", "medium") == Jason.decode!(@haiku_4_5_medium)
    end

    test "every model before Opus 4.7 keeps the budget, dated or renamed" do
      for model <- [
            "claude-haiku-4-5",
            "claude-haiku-4-5-20251001",
            "us.anthropic.claude-haiku-4-5-20251001-v1:0",
            "claude-sonnet-4-5@20250929",
            "claude-opus-4-6",
            "claude-sonnet-4-6",
            "claude-opus-4-5",
            "claude-opus-4-1",
            "claude-sonnet-4-20250514",
            "claude-3-7-sonnet-20250219"
          ] do
        body = sent(model, "high")
        assert body["thinking"] == %{"type" => "enabled", "budget_tokens" => 16_384}, model
        refute Map.has_key?(body, "output_config"), model
      end

      assert sent("claude-opus-4-6", "12000")["thinking"] == %{
               "type" => "enabled",
               "budget_tokens" => 12_000
             }

      assert sent("claude-opus-4-6", "max")["thinking"] == %{
               "type" => "enabled",
               "budget_tokens" => 32_768
             }
    end
  end

  describe "a model nothing describes" do
    test "a level sends the newer form, and a number of tokens a budget" do
      body = sent("house-model", "high")
      assert body["thinking"] == %{"type" => "adaptive", "display" => "summarized"}
      assert body["output_config"] == %{"effort" => "high"}

      body = sent("house-model", "12000")
      assert body["thinking"] == %{"type" => "enabled", "budget_tokens" => 12_000}
      refute Map.has_key?(body, "output_config")
    end

    test "a 400 that names thinking says which setting to change" do
      refusal =
        "thinking.type: Input tag 'adaptive' found using 'type' does not match any of the expected tags: 'disabled', 'enabled'"

      assert {:error, reason} = run(request("house-model", "high", fail: refusal))
      described = Provider.describe_error(reason)

      assert described =~ "refused adaptive thinking at effort high"
      assert described =~ "reasoning_effort"
      assert described =~ "a number of tokens"
      assert described =~ "or remove it"
      assert described =~ "does not match any of the expected tags"

      refusal =
        ~s("thinking.type.enabled" is not supported for this model. Use "thinking.type.adaptive")

      assert {:error, reason} = run(request("house-model", "12000", fail: refusal))
      described = Provider.describe_error(reason)

      assert described =~ "refused a thinking budget of 12000 tokens"
      assert described =~ "low, medium, high, xhigh or max"
    end

    test "a 400 about something else is not taken for a thinking refusal" do
      assert {:error, reason} = run(request("house-model", "high", fail: "tools.0: bad schema"))
      assert Provider.describe_error(reason) == "the provider answered 400 (tools.0: bad schema)"

      assert {:error, reason} =
               run(
                 request("house-model", nil, fail: ~s("thinking.type.enabled" is not supported))
               )

      refute Provider.describe_error(reason) =~ "reasoning_effort"
    end
  end

  describe "what the model list says" do
    test "Anthropic's listing says which form each model takes, and the cache keeps it" do
      # `GET /v1/models` as it lists a model of each kind, capabilities cut to thinking.
      listing = %{
        "data" => [
          model("claude-opus-5-5", enabled: false, adaptive: true),
          model("claude-opus-4-6", enabled: true, adaptive: true),
          model("claude-haiku-4-5-20251001", enabled: true, adaptive: false),
          %{"id" => "claude-older", "max_input_tokens" => 200_000, "max_tokens" => 8_192}
        ]
      }

      forms = :anthropic |> Catalog.parse(listing) |> Map.new(&{&1.id, &1.thinking})

      assert forms == %{
               "claude-opus-5-5" => :adaptive,
               "claude-opus-4-6" => :budget,
               "claude-haiku-4-5-20251001" => :budget,
               "claude-older" => nil
             }

      for entry <- Catalog.parse(:anthropic, listing) do
        assert Catalog.from_map(
                 entry.id,
                 entry |> Catalog.to_map() |> Jason.encode!() |> Jason.decode!()
               ) == entry
      end
    end

    test "what the list says wins over the name, and the name over the kind of value" do
      assert sent(%{request("claude-opus-5-5", "medium") | thinking: :budget})["thinking"] ==
               %{"type" => "enabled", "budget_tokens" => 8_192}

      assert sent(%{request("house-model", "12000") | thinking: :adaptive})["output_config"] ==
               %{"effort" => "high"}

      assert sent(%{request("claude-opus-5-5", "12000") | thinking: nil})["output_config"] ==
               %{"effort" => "high"}
    end

    test "a refusal of a form the list or the name chose names only the effort" do
      refusal = ~s("thinking.type.enabled" is not supported for this model.)
      assert {:error, reason} = run(request("claude-opus-4-6", "medium", fail: refusal))
      described = Provider.describe_error(reason)

      assert described =~
               "claude-opus-4-6 refused a thinking budget of 8192 tokens, which reasoning_effort medium asks for"

      assert described =~ "remove reasoning_effort from the model's models: entry"
      refute described =~ "a level sends"
    end
  end

  # Issue #644: an organisation's enforced `max_tokens` is the request's `ceiling`, and the
  # raise that holds the thinking stops at it.
  describe "under an organisation's ceiling" do
    test "no request asks for more than the ceiling, at any effort, in either form" do
      for model <- ["claude-opus-5-5", "claude-haiku-4-5", "house-model"],
          effort <- ["minimal", "low", "medium", "high", "xhigh", "max", "1024", "12000", "64000"],
          ceiling <- [1, 1000, 2046, 2048, 5000, 8192, 20_000, 40_000, 100_000] do
        body = sent(ceiled(model, effort, ceiling))
        said = "#{model} at #{effort} under #{ceiling}"

        assert body["max_tokens"] <= ceiling, said

        case body["thinking"] do
          nil ->
            refute Map.has_key?(body, "output_config"), said

          %{"type" => "enabled", "budget_tokens" => budget} ->
            assert budget >= 1_024 and budget < body["max_tokens"], said

          %{"type" => "adaptive"} ->
            assert body["output_config"]["effort"] in ~w(low medium high xhigh max), said
        end
      end
    end

    test "a budget shrinks so the answer keeps 4,096 tokens, or half a smaller ceiling" do
      for {ceiling, budget} <- [
            {100_000, 16_384},
            {20_480, 16_384},
            {20_000, 15_904},
            {8_192, 4_096},
            {6_000, 3_000},
            {2_048, 1_024},
            {2_047, 1_024}
          ] do
        body = sent(ceiled("claude-haiku-4-5", "high", ceiling))
        assert body["thinking"] == %{"type" => "enabled", "budget_tokens" => budget}, "#{ceiling}"
        assert body["max_tokens"] == min(ceiling, 16_384 + 4_096), "#{ceiling}"
      end
    end

    test "less than 1,024 tokens of thinking left is no thinking, the request as with no effort" do
      for {model, ceiling} <- [{"claude-haiku-4-5", 2_046}, {"claude-opus-5-5", 1_000}] do
        body = sent(ceiled(model, "high", ceiling))
        refute Map.has_key?(body, "thinking"), model
        refute Map.has_key?(body, "output_config"), model
        assert body["max_tokens"] == ceiling, model
      end

      # The newest model still has its thinking handed back: it thinks unasked, and no
      # request turns that off, so its blocks go back to it as they do with no effort.
      body = sent(%{ceiled("claude-opus-5-5", "high", 1_000) | messages: tool_turn(thought())})
      assert replayed(body) == ["thinking", "tool_use"]

      body = sent(%{ceiled("claude-haiku-4-5", "high", 1_000) | messages: tool_turn(thought())})
      assert replayed(body) == ["tool_use"]
    end

    test "adaptive thinking is sent the level the room that is left holds" do
      for {effort, ceiling, level} <- [
            {"high", 8_192, "low"},
            {"high", 12_288, "medium"},
            {"high", 16_384, "high"},
            {"max", 20_000, "high"},
            {"max", 36_000, "xhigh"},
            {"max", 40_000, "max"},
            {"minimal", 2_048, "low"}
          ] do
        body = sent(ceiled("claude-opus-5-5", effort, ceiling))
        assert body["output_config"] == %{"effort" => level}, "#{effort} under #{ceiling}"
      end
    end

    test "a ceiling the thinking fits under leaves the request as it was" do
      assert sent(ceiled("claude-opus-5-5", "high", 20_480)) == Jason.decode!(@opus_5_5_high)

      assert sent(ceiled("claude-haiku-4-5", "medium", 12_288)) ==
               Jason.decode!(@haiku_4_5_medium)
    end

    test "the output cap is held to the ceiling with no effort too" do
      body = sent(%{request("claude-opus-5-5", nil) | max_tokens: 8_192, ceiling: 1_000})
      assert body["max_tokens"] == 1_000
    end

    test "thinking_held says what the ceiling left of the thinking, and nothing when it fit" do
      assert Anthropic.thinking_held(ceiled("claude-opus-5-5", "high", 1_000)) ==
               %{asked: 16_384, given: 0}

      assert Anthropic.thinking_held(ceiled("claude-haiku-4-5", "high", 8_192)) ==
               %{asked: 16_384, given: 4_096}

      assert Anthropic.thinking_held(ceiled("claude-opus-5-5", "high", 20_480)) == nil
      assert Anthropic.thinking_held(ceiled("claude-opus-5-5", nil, 1_000)) == nil
      assert Anthropic.thinking_held(request("claude-opus-5-5", "high")) == nil

      # A cap the answer alone is held to is not the thinking's: it got all it asked for.
      assert Anthropic.thinking_held(ceiled("claude-opus-5-5", "minimal", 2_048)) == nil
    end

    test "a refusal names the thinking that was sent, not the thinking that was asked for" do
      refusal = ~s("thinking.type.enabled" is not supported for this model.)
      request = %{request("claude-opus-4-6", "high", fail: refusal) | ceiling: 8_192}
      assert {:error, reason} = run(request)

      assert Provider.describe_error(reason) =~
               "claude-opus-4-6 refused a thinking budget of 4096 tokens"
    end
  end

  # -- helpers ------------------------------------------------------------------

  # A request under an organisation's ceiling, its own cap held to it as the agent holds
  # the configured `max_tokens`.
  defp ceiled(model, effort, ceiling),
    do: %{request(model, effort) | max_tokens: min(8_192, ceiling), ceiling: ceiling}

  defp model(id, enabled: enabled, adaptive: adaptive) do
    %{
      "id" => id,
      "max_input_tokens" => 1_000_000,
      "max_tokens" => 128_000,
      "capabilities" => %{
        "thinking" => %{
          "supported" => true,
          "types" => %{
            "enabled" => %{"supported" => enabled},
            "adaptive" => %{"supported" => adaptive}
          }
        }
      }
    }
  end

  # A tool-use turn's second request with `thinking_binding` set, as the agent makes one
  # (`Map.put`, so a build without the field sends what it always did).
  defp bound(model, effort, binding, opts \\ []) do
    model
    |> request(effort, opts)
    |> Map.put(:thinking_binding, binding)
    |> Map.put(:messages, tool_turn(thought()))
  end

  defp sent_request(%Request{} = request) do
    assert {:ok, _response} = run(request)
    [sent] = FakeTransport.drain_requests()
    sent
  end

  defp sent(model, effort), do: sent(request(model, effort))

  defp sent(%Request{} = request) do
    assert {:ok, _response} = run(request)
    [sent] = FakeTransport.drain_requests()
    FakeTransport.body(sent)
  end

  defp run(request) do
    ref = make_ref()
    :ok = Anthropic.stream(request, self(), ref)

    receive do
      {:llm_done, ^ref, response} -> {:ok, response}
      {:llm_error, ^ref, reason} -> {:error, reason}
    after
      15_000 -> {:error, :timeout}
    end
  end

  defp request(model, effort, opts \\ []) do
    transport =
      case Keyword.get(opts, :fail) do
        nil ->
          FakeTransport.adapter(
            chunks: Keyword.get(opts, :chunks, text_only()),
            headers: Keyword.get(opts, :headers, %{}),
            record: self()
          )

        refusal ->
          FakeTransport.adapter(
            chunks: text_only(),
            fail_first: Keyword.get(opts, :fail_first, 99),
            fail_status: 400,
            fail_body: refusal,
            fail_headers: Keyword.get(opts, :fail_headers, %{}),
            record: self()
          )
      end

    %Request{
      model: model,
      messages: [Message.user("hello")],
      system: "You are a test.",
      api_key: "test-key",
      reasoning_effort: effort,
      max_retries: 0,
      timeout_ms: 10_000,
      extra: %{req_adapter: transport}
    }
  end

  # The call before the tool's result, and the result, as the agent sends them next.
  defp tool_turn(%Response{} = response), do: tool_turn(Response.to_message(response))

  defp tool_turn(%Message{} = assistant) do
    [
      Message.user("read notes.txt"),
      assistant,
      Message.tool_results([
        %ToolResult{tool_use_id: "toolu_1", content: "a tab is two spaces", error?: false}
      ])
    ]
  end

  defp thought do
    Message.assistant([
      %Reasoning{provider: :anthropic, text: "", signature: "sig-opus-1"},
      %ToolUse{id: "toolu_1", name: "read_file", input: %{"path" => "notes.txt"}}
    ])
  end

  # The kinds of block the assistant message went out with.
  defp replayed(body), do: Enum.map(Enum.at(body["messages"], 1)["content"], & &1["type"])

  # One of the newest models' answers with no thinking asked for: a thinking block with
  # nothing in it but its signature (no summary was asked for), then a tool call.
  defp thinking_then_tool(signature) do
    [
      ~s(event: message_start\ndata: {"type":"message_start","message":{"usage":{"input_tokens":5,"output_tokens":1}}}\n\n),
      ~s(event: content_block_start\ndata: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}\n\n),
      ~s(event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"#{signature}"}}\n\n),
      ~s(event: content_block_stop\ndata: {"type":"content_block_stop","index":0}\n\n),
      ~s(event: content_block_start\ndata: {"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"toolu_1","name":"read_file","input":{}}}\n\n),
      ~s(event: content_block_delta\ndata: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\\"path\\": \\"notes.txt\\"}"}}\n\n),
      ~s(event: message_delta\ndata: {"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":20}}\n\n)
    ]
  end

  defp text_only do
    [
      ~s(event: message_start\ndata: {"type":"message_start","message":{"usage":{"input_tokens":5,"output_tokens":1}}}\n\n),
      ~s(event: content_block_start\ndata: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}\n\n),
      ~s(event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hello."}}\n\n),
      ~s(event: message_delta\ndata: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":2}}\n\n)
    ]
  end
end
