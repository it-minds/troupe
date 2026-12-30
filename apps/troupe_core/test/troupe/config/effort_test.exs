defmodule Troupe.Config.EffortTest do
  @moduledoc """
  What one model call asks for by way of effort and temperature, from the model entry, the
  session's choice and the ceiling: the one place those rules live.
  """

  use ExUnit.Case, async: true

  alias Troupe.Config
  alias Troupe.LLM.Catalog

  # `entry` is the model's own effort, `max` the ceiling, `choice` the session's.
  defp config(model, entry, max) do
    provider = %{
      type: :openai,
      base_url: "http://gateway.test/v1",
      api_key: "k",
      auth: :bearer,
      source: :yaml,
      models: %{model => %{id: model, context: nil, max_output: nil, reasoning_effort: entry}}
    }

    %Config{
      providers: %{"gw" => provider},
      model: "gw/" <> model,
      max_effort: max,
      catalog: %{"gw/llama" => %Catalog{id: "gw/llama", reasoning: false}}
    }
  end

  @rows [
    # model, entry, ceiling, choice, value, source
    {"claude-opus-5-6", nil, "max", nil, nil, nil},
    {"claude-opus-5-6", "high", "max", nil, "high", :model},
    {"claude-opus-5-6", "high", "max", "low", "low", :session},
    {"claude-opus-5-6", "none", "max", nil, "none", :model},
    {"claude-opus-5-6", "minimal", "max", nil, "minimal", :model},
    {"claude-opus-5-6", "high", "medium", nil, "medium", :model},
    {"claude-opus-5-6", "max", "xhigh", "max", "xhigh", :session},
    {"claude-opus-5-6", nil, "low", nil, "low", nil},
    {"claude-opus-5-6", nil, "medium", nil, "medium", nil},
    {"claude-opus-5-6", nil, "high", nil, nil, nil},
    {"claude-opus-5-6", nil, "none", nil, "low", nil},
    {"claude-opus-5-6", nil, "minimal", nil, "low", nil},
    {"claude-opus-5-6", "none", "high", nil, "low", :model},
    {"claude-opus-5-6", nil, "max", "none", "low", :session},
    {"claude-opus-4-6", nil, "low", nil, nil, nil},
    {"claude-opus-4-6", "high", "low", nil, "low", :model},
    {"claude-opus-4-6", "40000", "medium", nil, "8192", :model},
    {"claude-opus-4-6", nil, "max", "none", "none", :session},
    {"mystery", nil, "low", nil, nil, nil},
    {"mystery", "turbo", "max", nil, "turbo", :model},
    {"mystery", "turbo", "medium", nil, "medium", :model},
    {"llama", nil, "max", "high", nil, nil},
    {"llama", "low", "max", "high", "low", :model}
  ]

  test "what a call asks for, row by row" do
    for {model, entry, ceiling, choice, value, source} <- @rows do
      got = Config.effort_in_force(config(model, entry, ceiling), "gw/" <> model, choice)

      assert {got.value, got.source} == {value, source},
             "#{model} entry #{inspect(entry)} max #{ceiling} choice #{inspect(choice)}: #{inspect(got)}"
    end
  end

  test "asked is the choice, else the entry's, and the limit is nil under max" do
    assert %{asked: "low", limit: nil} =
             Config.effort_in_force(
               config("claude-opus-4-6", "high", "max"),
               "gw/claude-opus-4-6",
               "low"
             )

    assert %{asked: "high", limit: "medium"} =
             Config.effort_in_force(
               config("claude-opus-4-6", "high", "medium"),
               "gw/claude-opus-4-6",
               nil
             )
  end

  test "whether a model reasons is the listing's word, then its name's" do
    assert Config.reasons?(config("llama", nil, "max"), "gw/llama") == false
    assert Config.reasons?(config("claude-opus-4-6", nil, "max"), "gw/claude-opus-4-6") == true
    assert Config.reasons?(config("mystery", nil, "max"), "gw/mystery") == nil
  end

  test "which models take a temperature" do
    takes = fn model, effort ->
      Config.takes_temperature?(config(model, nil, "max"), "gw/" <> model, effort)
    end

    assert takes.("claude-opus-5-6", nil) == false
    assert takes.("claude-opus-4-6", nil) == true
    assert takes.("claude-opus-4-6", "none") == true
    assert takes.("claude-opus-4-6", "low") == false
    assert takes.("llama", nil) == true
    assert takes.("mystery", nil) == nil
    assert takes.("mystery", "high") == false
  end
end
