Code.require_file("../../support/fake_mcp.exs", __DIR__)

defmodule Troupe.MCP.OutputLimitTest do
  @moduledoc """
  An MCP tool's result is cut at the session's `tool_output_limit` as every other tool's
  is (issue #1337): the model is given the head with the sentence saying part was left out,
  the whole is kept and `read_output` pages the rest, and the line a result marked as
  outside text goes behind (`Troupe.Tools.OutsideText`) is whole above the cut.
  """

  use ExUnit.Case, async: false

  alias Troupe.MCP.{Server, Tool}
  alias Troupe.Test.FakeMCP
  alias Troupe.Tool.Ctx
  alias Troupe.Tools
  alias Troupe.Tools.{OutsideText, ReadOutput}
  alias Troupe.Workspace

  @id ~r/read_output\(id: "(sha256:[0-9a-f]{64})", offset: (\d+), limit: 200\)/

  # 100,000 bytes in short lines, so the cut lands on a line and the rest is countable.
  @big Enum.map_join(1..11_112, "\n", &"line #{String.pad_leading(Integer.to_string(&1), 5, "0")}")

  setup do
    root = Path.join(System.tmp_dir!(), "troupe-mcp-out-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    on_exit(fn -> File.rm_rf!(root <> "-state") end)

    {:ok, workspace} = Workspace.new(root)

    ctx = %Ctx{
      session_id: "s-#{System.unique_integer([:positive])}",
      agent_path: ["root"],
      workspace: workspace,
      call_id: "call_1",
      agent_pid: self(),
      config: %Troupe.Config{state_dir: root <> "-state"}
    }

    fake = FakeMCP.start(self(), stateful: false)
    on_exit(fn -> FakeMCP.stop(fake) end)

    %{ctx: ctx, fake: fake}
  end

  defp tool(fake, extra \\ %{}) do
    config = Map.merge(%{"name" => "docs", "url" => fake.url}, extra)
    Tool.new(Server.from_config(config), %{"name" => "search", "description" => "Search."})
  end

  test "a result of 100,000 bytes is cut at the limit, and read_output returns the rest",
       %{ctx: ctx, fake: fake} do
    assert byte_size(@big) >= 100_000
    FakeMCP.set(fake, :calls, {:text, @big})
    limit = ctx.config.tool_output_limit

    assert %{ok?: true, content: content} = Tools.execute(tool(fake), %{"topic" => "x"}, ctx)

    [kept | _] = String.split(content, "\n\n[truncated:")
    assert byte_size(kept) <= limit
    assert content =~ ~r/\[truncated: \d+ more bytes\./
    assert byte_size(content) < limit + 400
    refute content =~ "line 11112"

    assert [_, id, offset] = Regex.run(@id, content)
    first = String.to_integer(offset)
    assert {:ok, page} = ReadOutput.run(%{"id" => id, "offset" => first}, ctx)
    assert page =~ "line #{String.pad_leading(Integer.to_string(first), 5, "0")}"

    assert {:ok, last} = ReadOutput.run(%{"id" => id, "offset" => 11_100}, ctx)
    assert last =~ "line 11112"
  end

  test "a result that fits is what the server returned", %{ctx: ctx, fake: fake} do
    FakeMCP.set(fake, :calls, {:text, "three notes"})

    assert %{ok?: true, content: "three notes"} = Tools.execute(tool(fake), %{}, ctx)
  end

  test "the line of an outside-text result stays whole above the cut", %{ctx: ctx, fake: fake} do
    FakeMCP.set(fake, :calls, {:text, @big})
    marked = tool(fake, %{"returns" => "outside_text"})
    line = OutsideText.line(marked)
    limit = ctx.config.tool_output_limit

    assert %{ok?: true, content: content} = Tools.execute(marked, %{}, ctx)
    assert String.starts_with?(content, line <> "\nline 00001")

    [kept | _] = String.split(String.replace_prefix(content, line <> "\n", ""), "\n\n[truncated:")
    assert byte_size(kept) <= limit
    assert content =~ ~r/\[truncated: \d+ more bytes\./
    assert byte_size(content) < byte_size(line) + limit + 400
  end
end
