defmodule Troupe.Agent.BuiltinSkillToolTest do
  @moduledoc """
  The skills an agent is shown are skills it can load (#1541). Every agent Troupe ships is
  read from `priv/agents/`: one shown any skill has the `skill` tool and its call runs, and
  one without the tool is shown none, in its prompt or its tools. A call to a tool the
  agent's own list leaves out is refused in words that name the agent; the profile's
  sentence stays for a tool no list named.
  """

  use ExUnit.Case, async: true

  alias Troupe.Agent.Definition
  alias Troupe.{Skills, Tool, Tools}
  alias Troupe.Tool.Ctx

  # A bundle's skill open to every agent, and one Troupe ships, which every agent of the
  # session is offered: between them, every agent that can be shown a skill is.
  @found %{
    bundle: [
      %{
        name: "house-style",
        description: "How we write",
        layer: :bundle,
        dir: "/nowhere",
        agents: :all
      }
    ],
    local: [
      %{
        name: "release-notes",
        description: "How we note a release",
        layer: :builtin,
        dir: "/nowhere"
      }
    ]
  }

  defp builtins do
    for path <- Path.wildcard(Path.join(:code.priv_dir(:troupe_core), "agents/*.md")) do
      {:ok, definition} = Definition.parse(Path.basename(path, ".md"), File.read!(path), :builtin)
      definition
    end
  end

  defp ctx,
    do: %Ctx{
      session_id: nil,
      agent_path: ["root"],
      workspace: nil,
      call_id: "call-1",
      agent_pid: self(),
      turn_skills: @found
    }

  defp offered_tools(definition),
    do: definition |> Tools.available(ctx()) |> Enum.map(&Tool.name/1)

  test "every built-in agent that is shown skills can call skill, and one that cannot is shown none" do
    definitions = builtins()
    assert "plan" in Enum.map(definitions, & &1.name)

    for definition <- definitions do
      shown = Skills.offered(@found, definition)

      if shown == [] do
        refute "skill" in offered_tools(definition), "#{definition.name} is offered skill"
      else
        assert {:run, tool, :task} = Tools.authorize("skill", definition, ctx()),
               "#{definition.name} is shown skills it cannot load"

        assert Tool.name(tool) == "skill"
        assert "skill" in offered_tools(definition)
      end
    end
  end

  test "the plan agent is shown the skills and loads them, and still runs no command" do
    plan = Enum.find(builtins(), &(&1.name == "plan"))

    assert ["house-style", "release-notes"] =
             @found |> Skills.offered(plan) |> Enum.map(& &1.name)

    assert {:run, _tool, :task} = Tools.authorize("skill", plan, ctx())
    assert Definition.permission(plan, "shell", :ask) == :deny
  end

  test "a tool the agent's list leaves out is refused naming the agent; one no list named, naming the profile" do
    plan = Enum.find(builtins(), &(&1.name == "plan"))
    assert {:reject, %{content: refusal}} = Tools.authorize("write_file", plan, ctx())
    assert refusal == "The agent plan has no tool write_file."

    every = %Definition{name: "every", mode: :primary, prompt: ""}
    assert {:reject, %{content: refusal}} = Tools.authorize("onboard_write", every, ctx())
    assert refusal == "The tool onboard_write is not available in the current profile."
  end

  test "an agent whose list leaves skill out is shown no skills, in its prompt or its tools" do
    reader = %Definition{name: "reader", mode: :subagent, prompt: "", tools: ["read_file"]}

    assert Skills.offered(@found, reader) == []
    assert @found |> Skills.offered(reader) |> Skills.prompt_section_for() == ""
    refute "skill" in offered_tools(reader)
  end
end
