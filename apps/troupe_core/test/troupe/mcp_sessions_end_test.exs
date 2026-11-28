Code.require_file("../support/fake_mcp.exs", __DIR__)

defmodule Troupe.MCPSessionsEndTest do
  @moduledoc """
  How long ending a caller's MCP sessions takes when a server is slow to answer the
  `DELETE` (`Troupe.MCP.Sessions`): every one is sent at once and waited on once, so a stop
  takes that one short wait however many sessions it ends, a server that answers in time
  has its session ended all the same, and a request let go on the way leaves nothing of the
  pool busy for the next one. Not async: it measures how long a stop takes.
  """

  use ExUnit.Case, async: false

  alias Troupe.MCP.{Client, Server, Sessions}
  alias Troupe.Test.FakeMCP

  @moduletag timeout: 60_000

  # The one wait, and room for a loaded machine. Before, each `DELETE` was waited on
  # three seconds, eight at a time, so nine sessions on a slow server took six.
  @bound 3_000

  setup do
    slow = FakeMCP.start(self())
    fast = FakeMCP.start(self())

    on_exit(fn ->
      FakeMCP.stop(slow)
      FakeMCP.stop(fast)
    end)

    %{slow: slow, fast: fast}
  end

  test "a stop ends every session in one bounded wait, and a server that answers is ended",
       context do
    {:ok, holder} = Sessions.start_link()
    table = Sessions.table(holder)

    for n <- 1..9, do: open(table, context.slow, "notes-#{n}")
    open(table, context.fast, "wiki")
    assert map_size(FakeMCP.sessions(context.slow)) == 9
    flush()

    FakeMCP.set(context.slow, :delete, :slow)

    {took, :ok} = :timer.tc(fn -> GenServer.stop(holder) end, :millisecond)
    assert took < @bound, "stopping took #{took} ms"

    # Every one was asked, the slow server's all at once, and the one that answers is ended.
    assert slow_deletes() |> Enum.sort() == Enum.map(1..9, &"session-#{&1}") |> Enum.sort()
    assert FakeMCP.sessions(context.fast) == %{}
  end

  test "a server a caller stops calling has its sessions ended in the same bounded wait",
       context do
    {:ok, holder} = Sessions.start_link()
    table = Sessions.table(holder)

    for n <- 1..9, do: open(table, context.slow, "notes-#{n}")
    flush()
    FakeMCP.set(context.slow, :delete, :slow)

    # From the caller's own process, which a request let go must not take down with it.
    {took, :ok} = :timer.tc(fn -> Sessions.retain(table, []) end, :millisecond)
    assert took < @bound, "retaining took #{took} ms"
    assert :ets.tab2list(table) == []
    assert Process.alive?(self())

    :ok = GenServer.stop(holder)
  end

  test "a request let go leaves its connection free, and the next session to the server is ended",
       context do
    {:ok, holder} = Sessions.start_link()
    for n <- 1..9, do: open(Sessions.table(holder), context.slow, "notes-#{n}")
    FakeMCP.set(context.slow, :delete, :slow)
    :ok = GenServer.stop(holder)
    flush()

    # The server answers again; the `DELETE`s it is still sitting on were let go.
    FakeMCP.set(context.slow, :delete, :ok)
    {:ok, holder} = Sessions.start_link()
    open(Sessions.table(holder), context.slow, "notes-1")
    [opened] = Map.keys(FakeMCP.sessions(context.slow)) -- Enum.map(1..9, &"session-#{&1}")

    {took, :ok} = :timer.tc(fn -> GenServer.stop(holder) end, :millisecond)
    assert took < @bound, "stopping took #{took} ms"
    assert_received {:fake_mcp, %{method: "DELETE", session: ^opened, status: 200}}
  end

  test "one session ended on its own, as a renewed token's is, leaves nothing busy when the server does not answer",
       context do
    {:ok, holder} = Sessions.start_link()
    table = Sessions.table(holder)
    open(table, context.slow, "notes")
    [{_key, session}] = :ets.tab2list(table)
    FakeMCP.set(context.slow, :delete, :slow)

    {took, :ok} = :timer.tc(fn -> Client.end_session(session) end, :millisecond)
    assert took < 4_000, "ending took #{took} ms"
    assert_received {:fake_mcp_slow_delete, "session-1"}

    # Before, the connection that request went out on went back to the pool still waiting
    # for that answer, and the next `DELETE` to the server waited behind it.
    FakeMCP.set(context.slow, :delete, :ok)
    open(table, context.slow, "wiki")
    flush()

    {took, :ok} = :timer.tc(fn -> GenServer.stop(holder) end, :millisecond)
    assert took < 1_000, "stopping took #{took} ms"
    assert_received {:fake_mcp, %{method: "DELETE", session: "session-2", status: 200}}
  end

  defp open(table, fake, name) do
    server = %Server{name: name, url: fake.url, credential: "token-#{name}", sessions: table}
    assert {:ok, _} = Client.list_tools(server)
  end

  defp slow_deletes do
    receive do
      {:fake_mcp_slow_delete, id} -> [id | slow_deletes()]
    after
      0 -> []
    end
  end

  defp flush do
    receive do
      {:fake_mcp, _request} -> flush()
    after
      0 -> :ok
    end
  end
end
