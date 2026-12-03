unless Code.ensure_loaded?(Troupe.Test.LoopbackHTTP),
  do: Code.require_file("../../../../troupe_core/test/support/loopback_http.ex", __DIR__)

defmodule Troupe.Worker.MCPProbeTest do
  @moduledoc """
  An administrator's test call of a profile's MCP tool, as the plane pushes it to a pod
  (`mcp.probe`, #1378), against a stub server on loopback that fails at each step in turn:
  the credential, the connection, discovery and the call. Each failure stops the probe at
  its step and says why; a tool the server does not mark read-only is called only when the
  plane says its name was typed; the token's claims are shown and the token never is.
  """

  use ExUnit.Case, async: false

  import Troupe.Test.LoopbackHTTP, only: [headers: 1, read_request: 1, respond: 4]

  alias Troupe.MCP.Server
  alias Troupe.Worker.Plane.Commands

  @moduletag timeout: 60_000

  setup do
    stub = start_stub()
    on_exit(fn -> :gen_tcp.close(stub.listener) end)

    on_exit(fn ->
      Enum.each([:mcp_servers, :profile_tokens], &Application.delete_env(:troupe_core, &1))
    end)

    %{stub: stub}
  end

  defp serve(servers), do: Application.put_env(:troupe_core, :mcp_servers, servers)

  defp server(stub, extra \\ %{}) do
    %{
      "name" => "crm",
      "url" => stub.url,
      "credential" => "svc-token",
      "tools" => ["whoami", "wipe"]
    }
    |> Map.merge(extra)
    |> Server.from_config()
  end

  defp probe(params), do: Commands.handle("mcp.probe", Map.merge(%{"server" => "crm"}, params))

  defp step(answer, name), do: Enum.find(answer["steps"], &(&1["name"] == name))

  test "a read-only tool is called, and each of the four steps says how it went", %{stub: stub} do
    serve([server(stub)])

    assert {:ok, answer} = probe(%{"tool" => "whoami", "arguments" => %{"who" => "me"}})

    assert Enum.map(answer["steps"], &{&1["name"], &1["outcome"]}) == [
             {"credential", "ok"},
             {"connection", "ok"},
             {"discovery", "ok"},
             {"call", "ok"}
           ]

    assert answer["stopped_at"] == nil
    assert answer["result"]["content"] == [%{"type" => "text", "text" => "you are svc"}]
    assert Enum.all?(answer["steps"], &(is_integer(&1["duration_ms"]) and &1["started_at"]))

    assert step(answer, "connection")["detail"]["server_info"]["name"] == "stub"
    assert step(answer, "connection")["detail"]["addresses"] == ["127.0.0.1"]

    discovery = step(answer, "discovery")["detail"]

    assert Enum.map(discovery["tools"], &{&1["name"], &1["allowed"], &1["read_only"]}) == [
             {"whoami", true, true},
             {"wipe", true, false},
             {"hidden", false, true}
           ]

    assert discovery["selected"]["input_schema"]["properties"]["who"] == %{"type" => "string"}

    call = step(answer, "call")["detail"]
    assert call["request"]["params"] == %{"name" => "whoami", "arguments" => %{"who" => "me"}}
    # A server held in no sessions table is shaken hands with for each request, as a
    # session's call to it would be.
    assert Enum.map(call["requests"], & &1["method"]) ==
             ["initialize", "notifications/initialized", "tools/call"]

    assert %{"status" => 200} = exchange = List.last(call["requests"])

    # What went out, without the credential: the stub saw it, the answer does not carry it.
    refute Map.has_key?(exchange["headers"], "authorization")
    refute inspect(answer) =~ "svc-token"
    assert_received {:stub, "tools/call", "Bearer svc-token"}
  end

  test "a tool the server does not mark read-only waits for its name to be typed", %{stub: stub} do
    serve([server(stub)])

    assert {:ok, answer} = probe(%{"tool" => "wipe"})
    assert answer["confirm"] == "wipe"
    assert answer["stopped_at"] == "call"
    assert step(answer, "call")["outcome"] == "skipped"
    refute_received {:stub, "tools/call", _bearer}

    assert {:ok, confirmed} = probe(%{"tool" => "wipe", "write" => true})
    assert step(confirmed, "call")["outcome"] == "ok"
    assert confirmed["confirm"] == nil
    assert_received {:stub, "tools/call", _bearer}
  end

  test "without a tool, discovery is the last step", %{stub: stub} do
    serve([server(stub)])

    assert {:ok, answer} = probe(%{})
    assert step(answer, "discovery")["outcome"] == "ok"
    assert step(answer, "call")["outcome"] == "skipped"
    assert answer["stopped_at"] == nil
  end

  test "a credential the pod was not given stops at the credential", %{stub: stub} do
    serve([server(stub, %{"credential" => nil, "credential_ref" => "TROUPE_PROBE_TEST_UNSET"})])

    assert {:ok, answer} = probe(%{"tool" => "whoami"})
    assert answer["stopped_at"] == "credential"

    assert [%{"name" => "credential", "outcome" => "failed", "detail" => detail}] =
             answer["steps"]

    assert detail["error"] =~ "TROUPE_PROBE_TEST_UNSET"
  end

  test "the profile's identity: the token's claims are shown, never the token", %{stub: stub} do
    claims = %{"sub" => "sys-dev", "aud" => "crm", "roles" => ["reader"], "exp" => 1_900_000_000}
    token = "e30." <> Base.url_encode64(Jason.encode!(claims), padding: false) <> ".sig"
    Application.put_env(:troupe_core, :profile_tokens, fn _server, _rejected -> {:ok, token} end)
    serve([server(stub, %{"credential" => nil, "credential_mode" => "client_credentials"})])

    assert {:ok, answer} = probe(%{"tool" => "whoami"})
    assert answer["stopped_at"] == nil
    credential = step(answer, "credential")["detail"]
    assert credential["mode"] == "client_credentials"

    assert credential["token"] == %{
             "kind" => "jwt",
             "sub" => "sys-dev",
             "aud" => "crm",
             "roles" => ["reader"],
             "exp" => "2030-03-17T17:46:40Z"
           }

    refute inspect(answer) =~ token
  end

  test "a server told who a turn is for is called without an assertion, and says so",
       %{stub: stub} do
    token = "e30." <> Base.url_encode64(~s({"sub":"sys-dev"}), padding: false) <> ".sig"
    Application.put_env(:troupe_core, :profile_tokens, fn _server, _rejected -> {:ok, token} end)

    serve([
      server(stub, %{
        "credential" => nil,
        "credential_mode" => "client_credentials",
        "acting_for" => true
      })
    ])

    assert {:ok, answer} = probe(%{"tool" => "whoami"})
    assert answer["stopped_at"] == nil
    assert step(answer, "credential")["detail"]["acting_for"] =~ "none sent"
  end

  test "an identity provider's refusal stops at the credential, in its words", %{stub: stub} do
    Application.put_env(:troupe_core, :profile_tokens, fn _server, _rejected ->
      {:error,
       "mcp server crm: the token endpoint login.example.test refused client c (401: invalid_client)"}
    end)

    serve([server(stub, %{"credential" => nil, "credential_mode" => "client_credentials"})])

    assert {:ok, answer} = probe(%{"tool" => "whoami"})
    assert answer["stopped_at"] == "credential"
    assert step(answer, "credential")["detail"]["error"] =~ "401: invalid_client"
  end

  test "a name that does not resolve stops at the connection" do
    serve([
      Server.from_config(%{
        "name" => "crm",
        "url" => "http://no-such-host.invalid/mcp",
        "credential" => "t"
      })
    ])

    assert {:ok, answer} = probe(%{"tool" => "whoami"})
    assert answer["stopped_at"] == "connection"
    assert step(answer, "connection")["detail"]["error"] =~ "does not resolve from this pod"
  end

  test "a server that refuses initialize stops at the connection, with its status", %{stub: stub} do
    serve([server(stub)])
    fail(stub, "initialize")

    assert {:ok, answer} = probe(%{"tool" => "whoami"})
    assert answer["stopped_at"] == "connection"
    detail = step(answer, "connection")["detail"]
    assert detail["error"] == "the MCP server answered 500"
    assert [%{"method" => "initialize", "status" => 500}] = detail["requests"]
  end

  test "a server that refuses tools/list stops at discovery", %{stub: stub} do
    serve([server(stub)])
    fail(stub, "tools/list")

    assert {:ok, answer} = probe(%{"tool" => "whoami"})
    assert answer["stopped_at"] == "discovery"
    assert step(answer, "discovery")["detail"]["error"] =~ "403"
  end

  test "a tool the bundle leaves out, or the server lacks, stops at discovery", %{stub: stub} do
    serve([server(stub)])

    assert {:ok, hidden} = probe(%{"tool" => "hidden"})
    assert hidden["stopped_at"] == "discovery"
    assert step(hidden, "discovery")["detail"]["error"] =~ "leaves hidden out"

    assert {:ok, missing} = probe(%{"tool" => "nothing"})
    assert step(missing, "discovery")["detail"]["error"] == "crm offers no tool named nothing"
  end

  test "a JSON-RPC error from tools/call stops at the call, with its error object", %{stub: stub} do
    serve([server(stub)])
    fail(stub, "tools/call")

    assert {:ok, answer} = probe(%{"tool" => "whoami"})
    assert answer["stopped_at"] == "call"
    detail = step(answer, "call")["detail"]
    assert detail["error_object"] == %{"code" => -32_602, "message" => "who is missing"}
    assert detail["error"] == "the MCP server refused: who is missing"
  end

  test "a server the pod does not load is not found, with the ones it does", %{stub: stub} do
    serve([server(stub)])

    assert {:error, error} = probe(%{"server" => "wiki"})
    assert error.data.servers == ["crm"]
  end

  test "a person-mode server is explained, not called", %{stub: stub} do
    serve([server(stub, %{"credential" => nil, "credential_mode" => "person"})])

    assert {:ok, answer} = probe(%{"tool" => "whoami"})

    assert [%{"name" => "credential", "outcome" => "skipped", "detail" => detail}] =
             answer["steps"]

    assert detail["reason"] =~ "the plane holds nobody's"
    refute_received {:stub, _rpc, _bearer}
  end

  # -- the stub ----------------------------------------------------------------

  defp fail(stub, rpc), do: Agent.update(stub.agent, &Map.put(&1, :fail, rpc))

  defp start_stub do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, packet: :raw, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    {:ok, agent} = Agent.start_link(fn -> %{fail: nil} end)
    test = self()
    acceptor = spawn(fn -> accept(listener, agent, test) end)
    :ok = :gen_tcp.controlling_process(listener, acceptor)
    %{listener: listener, agent: agent, url: "http://127.0.0.1:#{port}/mcp"}
  end

  defp accept(listener, agent, test) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        spawn(fn -> answer(socket, agent, test) end)
        accept(listener, agent, test)

      {:error, _closed} ->
        :ok
    end
  end

  defp answer(socket, agent, test) do
    with {:ok, raw} <- read_request(socket),
         [head, body] <- String.split(raw, "\r\n\r\n", parts: 2) do
      rpc = Jason.decode!(body)
      send(test, {:stub, rpc["method"], headers(head)["authorization"]})
      fail = Agent.get(agent, & &1.fail)
      :gen_tcp.send(socket, reply(rpc, fail))
    end

    :gen_tcp.close(socket)
  end

  defp reply(%{"method" => "initialize"}, "initialize"),
    do: respond(500, "text/plain", "down", [])

  defp reply(%{"method" => "tools/list"}, "tools/list"), do: respond(403, "text/plain", "no", [])

  defp reply(%{"method" => "tools/call", "id" => id}, "tools/call"),
    do: json(%{"id" => id, "error" => %{"code" => -32_602, "message" => "who is missing"}})

  defp reply(%{"method" => "initialize", "id" => id}, _fail) do
    json(%{
      "id" => id,
      "result" => %{
        "protocolVersion" => "2025-06-18",
        "capabilities" => %{"tools" => %{}},
        "serverInfo" => %{"name" => "stub", "version" => "1"}
      }
    })
  end

  defp reply(%{"method" => "tools/list", "id" => id}, _fail) do
    schema = %{"type" => "object", "properties" => %{"who" => %{"type" => "string"}}}

    json(%{
      "id" => id,
      "result" => %{
        "tools" => [
          %{
            "name" => "whoami",
            "inputSchema" => schema,
            "annotations" => %{"readOnlyHint" => true}
          },
          %{"name" => "wipe", "description" => "Deletes every record"},
          %{"name" => "hidden", "annotations" => %{"readOnlyHint" => true}}
        ]
      }
    })
  end

  defp reply(%{"method" => "tools/call", "id" => id}, _fail),
    do:
      json(%{
        "id" => id,
        "result" => %{"content" => [%{"type" => "text", "text" => "you are svc"}]}
      })

  # A notification is accepted and answers nothing.
  defp reply(_notification, _fail), do: respond(202, "text/plain", "", [])

  defp json(message),
    do: respond(200, "application/json", Jason.encode!(Map.put(message, "jsonrpc", "2.0")), [])
end
