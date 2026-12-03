defmodule Troupe.Protocol.AgentCheckTest do
  @moduledoc """
  The tools a bundle's agent may name. The check has no harness behind it, so the tools a
  host installs only where it can (artifacts reachable, a proposal made) are on its list
  of scoped tools: a right bundle is not flagged for naming one.
  """

  use ExUnit.Case, async: true

  alias Troupe.Protocol.AgentCheck

  defp agent(tools),
    do: "---\ndescription: Reports\nmode: primary\ntools: [#{tools}]\n---\nYou report.\n"

  test "an agent naming publish_artifact and propose_rerun passes" do
    result = AgentCheck.check(agent("read_file, publish_artifact, propose_rerun"))

    assert result.ok
    assert result.errors == []
    assert result.warnings == []
  end

  test "a permission for either needs it listed, and one that lists it is fine" do
    source =
      "---\ndescription: Reports\nmode: primary\ntools: [read_file, publish_artifact, propose_rerun]\n" <>
        "permissions:\n  publish_artifact: ask\n  propose_rerun: auto\n---\nYou report.\n"

    assert %{ok: true, errors: [], warnings: []} = AgentCheck.check(source)
  end

  test "a tool the harness does not offer under any condition is still not a tool" do
    assert %{ok: false, errors: [%{field: "tools", message: message}]} =
             AgentCheck.check(agent("publish_artefact"))

    assert message =~ "publish_artefact is not a tool"
    assert message =~ "publish_artifact"
  end

  test "the conditional tools are listed as scoped, not as the harness's own" do
    assert ~w(publish_artifact propose_rerun) -- AgentCheck.scoped_tools() == []
    assert AgentCheck.harness_tools() -- AgentCheck.scoped_tools() == AgentCheck.harness_tools()
  end
end
