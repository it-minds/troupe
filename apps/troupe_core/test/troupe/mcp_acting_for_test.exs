defmodule Troupe.MCPActingForTest do
  @moduledoc """
  A server the profile calls as itself and tells who a turn is for: what crosses the wire,
  read off a real HTTP server that records every header, as `Troupe.MCPTest` does.

  The assertion comes from the function the host installs (the pod's half, which asks the
  plane, is the worker's `ActingForTest`; the plane's, which signs, `Troupe.Plane.ActingForTest`).
  """

  use ExUnit.Case, async: false

  import Troupe.Test.LoopbackHTTP, only: [headers: 1, read_request: 1, respond: 4]

  alias Troupe.MCP
  alias Troupe.MCP.{Server, Sessions, Tool}
  alias Troupe.Tool.Ctx
  alias Troupe.Workspace

  @moduletag timeout: 60_000

  setup do
    test = self()

    {:ok, listener} =
      :gen_tcp.listen(0, [
        :binary,
        active: false,
        packet: :raw,
        reuseaddr: true,
        ip: {127, 0, 0, 1}
      ])

    {:ok, port} = :inet.port(listener)
    spawn_link(fn -> serve(listener, test) end)
    on_exit(fn -> :gen_tcp.close(listener) end)

    {:ok, holder} = Sessions.start_link()

    Application.put_env(:troupe_core, :profile_tokens, fn _server, _rejected ->
      {:ok, "profile-token"}
    end)

    on_exit(fn ->
      Application.delete_env(:troupe_core, :profile_tokens)
      Application.delete_env(:troupe_core, :acting_for)
    end)

    server =
      Server.from_config(%{
        "name" => "chat",
        "url" => "http://127.0.0.1:#{port}/mcp",
        "credential_mode" => "client_credentials",
        "acting_for" => true
      })

    tool = Tool.new(%{server | sessions: Sessions.table(holder)}, %{"name" => "search"})
    %{server: server, tool: tool, holder: holder}
  end

  describe "the flag" do
    test "is read from the server's entry, and only where the profile calls it as itself" do
      on = %{"name" => "a", "url" => "https://a.example.net/mcp", "acting_for" => true}

      assert Server.from_config(Map.put(on, "credential_mode", "client_credentials")).acting_for
      refute Server.from_config(on).acting_for
      refute Server.from_config(Map.put(on, "credential_mode", "person")).acting_for

      refute Server.from_config(%{
               "name" => "a",
               "url" => "https://a.example.net/mcp",
               "credential_mode" => "client_credentials"
             }).acting_for
    end

    test "an entry's own headers cannot set the assertion's" do
      assert Server.header_problem(%{"X-Acting-For-Assertion" => "x"}) =~ "sent by Troupe itself"
    end
  end

  describe "a call in a turn" do
    test "carries the assertion beside the profile's token, asked for the turn's person",
         context do
      test = self()

      install(fn server, turn, refused ->
        send(test, {:asked, server.name, turn, refused})
        {:ok, "assertion-for-ada"}
      end)

      assert {:ok, "three notes matched"} = Troupe.Tool.invoke(context.tool, %{}, ctx("idp|ada"))

      assert_received {:asked, "chat", %{session_id: "s-1", actor: "idp|ada"}, nil}
      call = request("tools/call")
      assert call.headers["authorization"] == "Bearer profile-token"
      assert call.headers["x-acting-for-assertion"] == "assertion-for-ada"
    end

    test "a subagent's call asks for its turn's person, as the ctx it runs with carries it",
         context do
      test = self()

      install(fn _server, turn, _refused ->
        send(test, {:asked, turn})
        {:ok, "a"}
      end)

      ctx = %{ctx("idp|ada") | agent_path: ["root", "helper#1"]}
      assert {:ok, _text} = Troupe.Tool.invoke(context.tool, %{}, ctx)
      assert_received {:asked, %{actor: "idp|ada"}}
    end

    test "carries none where the plane names nobody", context do
      install(fn _server, _turn, _refused -> :none end)

      assert {:ok, _text} = Troupe.Tool.invoke(context.tool, %{}, ctx(nil))
      call = request("tools/call")
      assert call.headers["authorization"] == "Bearer profile-token"
      refute Map.has_key?(call.headers, "x-acting-for-assertion")
    end

    test "is not made without it when it cannot be had", context do
      install(fn _server, _turn, _refused -> {:error, "mcp server chat: the plane is away"} end)

      assert {:error, "mcp server chat: the plane is away"} =
               Troupe.Tool.invoke(context.tool, %{}, ctx("idp|ada"))

      refute_receive {:mcp_request, %{body: %{"method" => "tools/call"}}}, 200
    end

    test "with nothing installed to ask, says so rather than calling without it", context do
      assert {:error, sentence} = Troupe.Tool.invoke(context.tool, %{}, ctx("idp|ada"))
      assert sentence =~ "who a turn is for"
      refute_receive {:mcp_request, %{body: %{"method" => "tools/call"}}}, 200
    end

    test "a server not told who a turn is for is never asked about it", context do
      install(fn _server, _turn, _refused -> flunk("asked") end)
      tool = Tool.new(%{context.server | acting_for: false}, %{"name" => "search"})

      assert {:ok, _text} = Troupe.Tool.invoke(tool, %{}, ctx("idp|ada"))
      refute Map.has_key?(request("tools/call").headers, "x-acting-for-assertion")
    end
  end

  describe "a refusal" do
    test "as expired gets one assertion signed anew, other than the one refused", context do
      test = self()

      install(fn _server, _turn, refused ->
        send(test, {:asked, refused})
        {:ok, if(refused, do: "fresh", else: "expired")}
      end)

      assert {:ok, "three notes matched"} = Troupe.Tool.invoke(context.tool, %{}, ctx("idp|ada"))

      assert_received {:asked, nil}
      assert_received {:asked, "expired"}
      assert request("tools/call").headers["x-acting-for-assertion"] == "expired"
      assert request("tools/call").headers["x-acting-for-assertion"] == "fresh"
    end

    test "as expired twice is not tried a third time", context do
      install(fn _server, _turn, _refused -> {:ok, "expired"} end)

      assert {:error, sentence} = Troupe.Tool.invoke(context.tool, %{}, ctx("idp|ada"))
      assert sentence =~ "has expired"
      _first = request("tools/call")
      _second = request("tools/call")
      refute_receive {:mcp_request, %{body: %{"method" => "tools/call"}}}, 200
    end

    test "for any other reason is the call's error, and nothing is signed again", context do
      test = self()

      install(fn _server, _turn, refused ->
        send(test, {:asked, refused})
        {:ok, "wrong-aud"}
      end)

      assert {:error, sentence} = Troupe.Tool.invoke(context.tool, %{}, ctx("idp|ada"))
      assert sentence =~ "aud does not contain this server"
      assert sentence =~ "refused the assertion of who this turn is for"
      assert_received {:asked, nil}
      refute_received {:asked, _again}
    end
  end

  describe "the MCP session" do
    test "is the system's: two people's calls share it, and neither assertion ends it",
         context do
      install(fn _server, turn, _refused -> {:ok, "for-" <> turn.actor} end)

      assert {:ok, _text} = Troupe.Tool.invoke(context.tool, %{}, ctx("ada"))
      assert {:ok, _text} = Troupe.Tool.invoke(context.tool, %{}, ctx("grace"))

      first = request("tools/call")
      second = request("tools/call")
      assert first.headers["x-acting-for-assertion"] == "for-ada"
      assert second.headers["x-acting-for-assertion"] == "for-grace"
      assert first.headers["mcp-session-id"] == "kept-1"
      assert second.headers["mcp-session-id"] == "kept-1"

      # One handshake for both, and it carried the first call's assertion like any request.
      assert_received {:mcp_request, %{body: %{"method" => "initialize"}, headers: hello}}
      assert hello["x-acting-for-assertion"] == "for-ada"
      refute_received {:mcp_request, %{body: %{"method" => "initialize"}}}

      # The session is kept, and ended, with the token alone.
      [{_key, kept}] = :ets.tab2list(Sessions.table(context.holder))
      assert kept.ends_with == [{"authorization", "Bearer profile-token"}]
    end
  end

  defp install(fun), do: Application.put_env(:troupe_core, :acting_for, fun)

  defp ctx(actor) do
    %Ctx{
      session_id: "s-1",
      agent_path: ["root"],
      workspace: %Workspace{root: "/tmp", root_real: "/tmp", root_key: "/tmp"},
      call_id: "call-1",
      agent_pid: self(),
      turn_actor: actor
    }
  end

  defp request(method, timeout \\ 5_000) do
    receive do
      {:mcp_request, %{body: %{"method" => ^method}} = request} -> request
    after
      timeout -> flunk("the MCP server saw no #{method} within #{timeout}ms")
    end
  end

  defp serve(listener, test) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        spawn(fn -> handle(socket, test) end)
        serve(listener, test)

      {:error, _reason} ->
        :ok
    end
  end

  defp handle(socket, test) do
    with {:ok, raw} <- read_request(socket),
         [head, body] <- String.split(raw, "\r\n\r\n", parts: 2),
         {:ok, decoded} <- Jason.decode(body) do
      headers = headers(head)
      send(test, {:mcp_request, %{headers: headers, body: decoded}})
      :gen_tcp.send(socket, response(decoded, headers["x-acting-for-assertion"]))
    end

    :gen_tcp.close(socket)
  end

  defp response(%{"method" => "notifications/" <> _}, _assertion),
    do: ["HTTP/1.1 202 Accepted\r\n", "content-length: 0\r\n", "connection: close\r\n\r\n"]

  defp response(%{"id" => id, "method" => "initialize"}, _assertion),
    do: json(%{"jsonrpc" => "2.0", "id" => id, "result" => %{}}, [{"mcp-session-id", "kept-1"}])

  # The server's sentence, as a server built to the issue answers it.
  defp response(%{"method" => "tools/call"}, "expired"),
    do: refused("has expired")

  defp response(%{"method" => "tools/call"}, "wrong-aud"),
    do: refused("aud does not contain this server")

  defp response(%{"id" => id}, _assertion) do
    json(%{
      "jsonrpc" => "2.0",
      "id" => id,
      "result" => %{"content" => [%{"type" => "text", "text" => "three notes matched"}]}
    })
  end

  defp refused(reason) do
    respond(
      403,
      "application/json",
      Jason.encode!(%{"error" => "The X-Acting-For-Assertion header was refused: #{reason}"}),
      []
    )
  end

  defp json(payload, headers \\ []),
    do: respond(200, "application/json", Jason.encode!(payload), headers)
end
