defmodule Troupe.Plane.TestDatabaseTest do
  @moduledoc """
  The check that decides whether the plane's suite runs or skips.

  The case it exists for is a machine without a database, which CI does not have, so the
  answer is shown here with sockets of this test's own rather than with the real server.
  """

  use ExUnit.Case, async: true

  alias Troupe.Plane.TestDatabase

  test "a port something is listening on is reachable" do
    {:ok, listen} = :gen_tcp.listen(0, [])
    on_exit(fn -> :gen_tcp.close(listen) end)
    {:ok, port} = :inet.port(listen)

    assert :ok = TestDatabase.reachable(hostname: "localhost", port: port)
  end

  test "a port with nothing on it is not, and the reason names the address" do
    {:ok, listen} = :gen_tcp.listen(0, [])
    {:ok, port} = :inet.port(listen)
    :ok = :gen_tcp.close(listen)

    assert {:error, reason} = TestDatabase.reachable(hostname: "localhost", port: port)
    assert reason =~ "tcp connect (localhost:#{port})"
  end
end
