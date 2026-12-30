defmodule Troupe.Agent.Effort do
  @moduledoc """
  A session's reasoning effort and temperature as a client is told them, and the sentences
  they are refused with.

  What a call actually sends is `Troupe.Config.effort_in_force/3` and
  `Troupe.Config.takes_temperature?/3`, which the request is built with too: this reads the
  same two, so a client is never told one thing while the next call does another.
  """

  alias Troupe.Config
  alias Troupe.LLM.Catalog
  alias Troupe.Protocol.Effort

  @type choice :: %{effort: String.t() | nil, temperature: number() | nil}

  @doc "What `session.effort.get` answers for the root's model and the session's `choice`."
  @spec view(Config.t(), String.t() | nil, choice()) :: map()
  def view(%Config{} = config, model, %{effort: effort, temperature: temperature}) do
    in_force = Config.effort_in_force(config, model, effort)
    takes = Config.reasons?(config, model)
    warm = Config.takes_temperature?(config, model, in_force.value)

    %{
      "model" => wire(config, model),
      "effort" => %{
        "chosen" => effort,
        "value" => in_force.value,
        "source" => in_force.source && Atom.to_string(in_force.source),
        "takes" => takes,
        "limit" => in_force.limit,
        "limit_source" => limit_source(config, in_force.limit),
        "choices" => choices(config, model, takes, in_force.limit)
      },
      "temperature" =>
        put_why(
          %{
            "chosen" => temperature,
            "value" => if(warm != false, do: temperature),
            "takes" => warm
          },
          warm,
          no_temperature(config, model, in_force.value)
        )
    }
  end

  @doc "The answer for a session nothing runs: the choice the log holds, and nothing more is known."
  @spec dormant(choice()) :: map()
  def dormant(%{effort: effort, temperature: temperature}) do
    %{
      "model" => nil,
      "effort" => %{
        "chosen" => effort,
        "value" => effort,
        "source" => effort && "session",
        "takes" => nil,
        "limit" => nil,
        "limit_source" => nil,
        "choices" => Effort.words()
      },
      "temperature" => %{"chosen" => temperature, "value" => temperature, "takes" => nil}
    }
  end

  defp put_why(map, false, why), do: Map.put(map, "why", why)
  defp put_why(map, _takes, _why), do: map

  @doc """
  Why `change` (`:effort` and `:temperature`, either or both, `nil` to drop) is refused for
  `model`, or `:ok`. Dropping a choice is never refused.
  """
  @spec check(Config.t(), String.t() | nil, choice(), map()) ::
          :ok | {:error, {:refused, String.t()}}
  def check(%Config{} = config, model, current, change) do
    asked = Map.get(change, :effort)
    temperature = Map.get(change, :temperature)
    chosen = Map.merge(current, change)

    case refused_effort(config, model, asked) ||
           refused_temperature(config, model, chosen, temperature) do
      nil -> :ok
      sentence -> {:error, {:refused, sentence}}
    end
  end

  defp refused_effort(_config, _model, nil), do: nil

  defp refused_effort(config, model, effort) do
    wire = wire(config, model)
    unasked? = Catalog.thinks_unasked?(wire)
    limit = if config.max_effort != "max", do: config.max_effort
    most = most(limit, unasked?)

    cond do
      effort != "none" and Config.reasons?(config, model) == false ->
        no_reasoning(wire)

      effort == "none" and unasked? ->
        "#{wire} always reasons; low is the least it takes."

      most && Effort.higher?(effort, most) ->
        "#{allows(config)} reasoning effort up to #{limit}."

      true ->
        nil
    end
  end

  defp no_reasoning(wire), do: "#{wire} does not reason, so it takes no reasoning effort."

  # A model that always reasons takes `low` even under a lower ceiling.
  defp most(nil, _unasked?), do: nil
  defp most(limit, false), do: limit
  defp most(limit, true), do: if(Effort.higher?("low", limit), do: "low", else: limit)

  defp refused_temperature(_config, _model, _chosen, nil), do: nil

  defp refused_temperature(config, model, chosen, _temperature) do
    in_force = Config.effort_in_force(config, model, chosen.effort)

    if Config.takes_temperature?(config, model, in_force.value) == false,
      do: no_temperature(config, model, in_force.value)
  end

  defp no_temperature(config, model, effort) do
    wire = wire(config, model)

    if Config.takes_temperature?(config, model, nil) == false or effort in [nil, "none", "off"],
      do: "#{wire} takes no temperature.",
      else: "#{wire} takes no temperature beside a reasoning effort, which is #{effort} here."
  end

  @doc "The note a session is told once, when the ceiling lowers the effort a call asks for."
  @spec held_note(Config.t(), String.t(), String.t(), String.t()) :: map()
  def held_note(%Config{max_effort: limit} = config, model, asked, sent) do
    note = %{
      "key" => "max_effort",
      "max_effort" => limit,
      "model" => model,
      "effort" => asked
    }

    case config.ceilings do
      %{max_effort: %{source: source}} ->
        Map.merge(note, %{
          "source" => source,
          "message" =>
            "Your organisation allows reasoning effort up to #{limit} " <>
              "(#{Troupe.Paths.display(source)}), so #{asked} is sent as #{sent} in this session."
        })

      _own ->
        Map.put(
          note,
          "message",
          "This session allows reasoning effort up to #{limit}, so #{asked} is sent as #{sent}."
        )
    end
  end

  defp allows(%Config{ceilings: %{max_effort: _}}), do: "Your organisation allows"
  defp allows(_config), do: "This session allows"

  defp limit_source(_config, nil), do: nil
  defp limit_source(%Config{ceilings: %{max_effort: _}}, _limit), do: "organisation"
  defp limit_source(_config, _limit), do: "session"

  defp choices(_config, _model, false, _limit), do: []

  defp choices(config, model, _takes, limit) do
    words = Enum.reject(Effort.words(), &(limit && Effort.higher?(&1, limit)))

    if Catalog.thinks_unasked?(wire(config, model)) do
      case Enum.reject(words, &(&1 in ["none", "minimal"])) do
        [] -> ["low"]
        least -> least
      end
    else
      words
    end
  end

  defp wire(config, model), do: Config.target(config, model).model
end
