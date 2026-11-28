Code.require_file("../support/fake_mcp.exs", __DIR__)

defmodule Troupe.MCPClientTimeoutTest do
  @moduledoc """
  What a server's `timeout_ms` does to a request (`Troupe.MCP.Client`): an answer that
  does not come in time is an error, and leaves no connection waiting on it, so the next
  request to the server is answered at once; an answer that keeps arriving, each piece
  within the timeout, is not cut. Not async: it measures how long a request takes.
  """

  use ExUnit.Case, async: false

  alias Troupe.MCP.{Client, Server}
  alias Troupe.Test.FakeMCP

  @moduletag timeout: 60_000

  @timeout_ms 700

  setup do
    fake = FakeMCP.start(self(), stateful: false)
    on_exit(fn -> FakeMCP.stop(fake) end)

    %{server: %Server{name: "notes", url: fake.url, timeout_ms: @timeout_ms}, fake: fake}
  end

  test "a call that times out leaves the next request to the server answered at once",
       %{server: server, fake: fake} do
    FakeMCP.set(fake, :calls, :slow)

    {took, result} = :timer.tc(fn -> Client.call_tool(server, "search", %{}) end, :millisecond)
    assert {:error, %Req.TransportError{reason: :timeout}} = result
    assert took < @timeout_ms * 3, "the call took #{took} ms"
    assert_received {:fake_mcp_slow_call, nil}

    # Before, the connection the call went out on went back to the pool still waiting for
    # its answer, and this waited behind it for a whole timeout.
    {took, result} = :timer.tc(fn -> Client.list_tools(server) end, :millisecond)
    assert {:ok, [%{"name" => "search"}]} = result
    assert took < @timeout_ms / 2, "the next request took #{took} ms"
  end

  test "an answer that keeps arriving is not cut, however long it takes in all",
       %{server: server, fake: fake} do
    FakeMCP.set(fake, :calls, :trickle)

    {took, result} = :timer.tc(fn -> Client.call_tool(server, "search", %{}) end, :millisecond)
    assert {:ok, %{"content" => []}} = result
    assert took > @timeout_ms, "the answer took only #{took} ms"
  end
end
