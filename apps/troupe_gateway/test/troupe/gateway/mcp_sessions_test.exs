Code.require_file("../../../../troupe_core/test/support/fake_mcp.exs", __DIR__)

defmodule Troupe.Gateway.MCPSessionsTest do
  @moduledoc """
  The MCP session a person's server issues to the daemon's `mcp.tools` and `mcp.call`
  (`Troupe.Gateway.MCPSessions`), against a fake server that keeps a session per client
  (`troupe_core/test/support/fake_mcp.exs`): one handshake for every call a connection
  makes, ended with a `DELETE` when that connection closes or the server's entry is taken
  out, another connection's its own, and a server that keeps none called without one, as
  before.
  """

  use Troupe.Gateway.HarnessCase, async: false

  alias Troupe.Test.FakeMCP

  @ada "ada@example.test"
  @vars ~w(TROUPE_CONFIG_HOME TROUPE_OPENCODE_CONFIG TROUPE_OPENCODE_AUTH)

  setup context do
    config = Path.join(context.base, "config")
    File.mkdir_p!(config)

    previous = Map.new(@vars, &{&1, System.get_env(&1)})
    System.put_env("TROUPE_CONFIG_HOME", config)
    System.put_env("TROUPE_OPENCODE_CONFIG", Path.join(context.base, "none.jsonc"))
    System.put_env("TROUPE_OPENCODE_AUTH", Path.join(context.base, "none.json"))

    File.write!(
      Path.join(config, "config.yaml"),
      "version: 1\nprovider: fake\nmodels:\n  default: fake-model\n"
    )

    fake = FakeMCP.start(self(), Map.get(context, :fake, []))

    File.write!(
      Path.join(config, "mcp.json"),
      Jason.encode!(%{"mcpServers" => %{"notes" => %{"url" => fake.url}}})
    )

    on_exit(fn ->
      FakeMCP.stop(fake)

      Enum.each(previous, fn {k, v} ->
        if v, do: System.put_env(k, v), else: System.delete_env(k)
      end)
    end)

    %{fake: fake, daemon: attach(context, @ada)}
  end

  test "a connection's calls are made in one MCP session, opened by its first", context do
    assert {:ok, %{"state" => "ready", "tools" => [%{"name" => "search"}]}} =
             Client.call(context.daemon, "mcp.tools", %{"name" => "notes"})

    assert {:ok, %{"content" => "three notes on trains"}} = search(context.daemon, "trains")
    assert {:ok, %{"content" => "three notes on boats"}} = search(context.daemon, "boats")

    # Each call was its own session before: a handshake, the request and a `DELETE`.
    assert [
             %{rpc: "initialize", session: nil, status: 200},
             %{rpc: "notifications/initialized", session: "session-1"},
             %{rpc: "tools/list", session: "session-1", status: 200},
             %{rpc: "tools/call", session: "session-1", status: 200},
             %{rpc: "tools/call", session: "session-1", status: 200}
           ] = requests()

    assert Map.keys(FakeMCP.sessions(context.fake)) == ["session-1"]

    # Another connection is a caller of its own.
    other = attach(context, @ada)
    assert {:ok, _} = search(other, "kites")

    assert [
             %{rpc: "initialize", status: 200},
             %{rpc: "notifications/initialized", session: "session-2"},
             %{rpc: "tools/call", session: "session-2", status: 200}
           ] = requests()
  end

  test "the session ends at the server when the connection that opened it closes", context do
    assert {:ok, _} = search(context.daemon, "trains")
    _so_far = requests()

    :ok = Client.close(context.daemon)

    assert_receive {:fake_mcp, %{method: "DELETE", session: "session-1", status: 200}}, 5_000
    assert FakeMCP.sessions(context.fake) == %{}
  end

  test "the session ends at the server when the server's entry is taken out", context do
    assert {:ok, _} = search(context.daemon, "trains")
    _so_far = requests()

    assert {:ok, %{"removed" => _}} =
             Client.call(context.daemon, "mcp.remove", %{
               "command_id" => Client.command_id(),
               "name" => "notes"
             })

    assert_receive {:fake_mcp, %{method: "DELETE", session: "session-1", status: 200}}, 5_000
    assert FakeMCP.sessions(context.fake) == %{}
  end

  @tag fake: [stateful: false]
  test "a server that keeps no session is called without one, and nothing is ended", context do
    assert {:ok, %{"content" => "three notes on trains"}} = search(context.daemon, "trains")
    assert {:ok, %{"content" => "three notes on boats"}} = search(context.daemon, "boats")

    requests = requests()
    assert Enum.all?(requests, &(&1.session == nil and &1.status in [200, 202]))
    assert Enum.count(requests, &(&1.rpc == "tools/call")) == 2

    :ok = Client.close(context.daemon)
    refute_receive {:fake_mcp, %{method: "DELETE"}}, 500
  end

  defp search(client, topic) do
    Client.call(client, "mcp.call", %{
      "command_id" => Client.command_id(),
      "name" => "notes",
      "tool" => "search",
      "arguments" => %{"topic" => topic}
    })
  end

  # What the server has seen since the last time this was asked, in order.
  defp requests do
    receive do
      {:fake_mcp, request} -> [request | requests()]
    after
      0 -> []
    end
  end
end
