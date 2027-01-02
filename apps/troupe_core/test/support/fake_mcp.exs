# A streamable-HTTP MCP server that keeps a session per client, on one loopback port, for
# the suites that test the MCP lifecycle (Decision 746). A script rather than a compiled
# support module, so the worker's suite can `Code.require_file` it too, as the gateway's
# requires `fake_oauth.exs`.
#
# Shaped like the servers that keep state: `initialize` answers with an `Mcp-Session-Id`,
# and every other request without one is refused with `400`, one with an id it never
# issued (or has forgotten) with `404`, and one whose credential is not the one the
# session was opened with with `403`. It answers `initialize` with an older protocol
# version than Troupe asks for, as a server that does not speak the newer one does, so a
# test can see the version it chose carried afterwards. `DELETE` ends a session, or is
# refused with `405` when told to. Started `stateful: false`, it issues no session and
# takes every request, which is what a stateless server does. Started `forgotten: 400`, it
# answers a session it does not hold with `400`, as the TypeScript SDK's example servers
# and older Python SDK releases do; started `bad_calls: true`, it refuses every `tools/call` with `400`, in a session it
# holds too, as a server that dislikes the request rather than the session.
# Every request is sent to the test process as `{:fake_mcp, request}`, with every header
# it carried, by lower-case name, under `headers`.
unless Code.ensure_loaded?(Troupe.Test.LoopbackHTTP),
  do: Code.require_file("loopback_http.ex", __DIR__)

unless Code.ensure_loaded?(Troupe.Test.FakeMCP) do
  defmodule Troupe.Test.FakeMCP do
    import Troupe.Test.LoopbackHTTP, only: [headers: 1, read_request: 1, respond: 4]

    @version "2025-03-26"
    # How long a `delete: :slow` server takes over a `DELETE`, and a `calls: :slow` one over a
    # `tools/call`: longer than anything waits.
    @slow_ms 8_000

    def version, do: @version

    @doc "Change how it answers from here on: `set(fake, :delete, :ok)`."
    def set(fake, option, value), do: Agent.update(fake.agent, &Map.put(&1, option, value))

    @doc """
    Start one. Options: `stateful` (true), `delete` (`:ok`, `:not_allowed` for `405`, or
    `:slow` to say `{:fake_mcp_slow_delete, id}` and answer nothing for #{@slow_ms} ms),
    `calls` (`:ok`, `:trickle` to answer a `tools/call` as a stream in pieces 300 ms apart, or
    `:slow` to say `{:fake_mcp_slow_call, id}` and answer no `tools/call`
    for the same time, `{:text, text}` to answer it with `text` as its one text block, or `{:result, map}` to
    answer it with `map` as the result),
    `forgotten` (`404`, or `400`), `bad_calls` (false) and `signed_in_lists` (false; `true`
    answers a `tools/list` that carries no credential with `401`).
    """
    def start(test, opts \\ []) do
      {:ok, listener} =
        :gen_tcp.listen(0, [:binary, active: false, packet: :raw, ip: {127, 0, 0, 1}])

      {:ok, port} = :inet.port(listener)

      {:ok, agent} =
        Agent.start(fn ->
          %{
            test: test,
            stateful: Keyword.get(opts, :stateful, true),
            delete: Keyword.get(opts, :delete, :ok),
            calls: Keyword.get(opts, :calls, :ok),
            forgotten: Keyword.get(opts, :forgotten, 404),
            bad_calls: Keyword.get(opts, :bad_calls, false),
            signed_in_lists: Keyword.get(opts, :signed_in_lists, false),
            sessions: %{},
            issued: 0
          }
        end)

      acceptor = spawn(fn -> serve(listener, agent) end)
      :ok = :gen_tcp.controlling_process(listener, acceptor)

      %{agent: agent, listener: listener, port: port, url: "http://127.0.0.1:#{port}/mcp"}
    end

    def stop(fake) do
      :gen_tcp.close(fake.listener)
      if Process.alive?(fake.agent), do: Agent.stop(fake.agent)
      :ok
    end

    @doc "Forget every session, as a server that restarted would."
    def forget(fake), do: Agent.update(fake.agent, &%{&1 | sessions: %{}})

    @doc "The sessions it holds, by id: the credential each was opened with."
    def sessions(fake), do: Agent.get(fake.agent, & &1.sessions)

    # -- the server -------------------------------------------------------------------

    defp serve(listener, agent) do
      case :gen_tcp.accept(listener) do
        {:ok, socket} ->
          spawn(fn -> handle(socket, agent) end)
          serve(listener, agent)

        {:error, _closed} ->
          :ok
      end
    end

    defp handle(socket, agent) do
      with {:ok, raw} <- read_request(socket),
           [head, body] <- String.split(raw, "\r\n\r\n", parts: 2),
           [request_line | _] <- String.split(head, "\r\n"),
           [method, _target, _version] <- String.split(request_line, " "),
           true <- Process.alive?(agent) do
        headers = headers(head)
        rpc = decode(body)
        {status, response} = route(method, rpc, headers, agent)

        send(
          Agent.get(agent, & &1.test),
          {:fake_mcp,
           %{
             method: method,
             rpc: rpc["method"],
             params: rpc["params"],
             session: headers["mcp-session-id"],
             version: headers["mcp-protocol-version"],
             authorization: headers["authorization"],
             headers: headers,
             status: status
           }}
        )

        if is_function(response), do: response.(socket), else: :gen_tcp.send(socket, response)
      end

      :gen_tcp.close(socket)
    end

    defp route("POST", %{"method" => "initialize", "id" => id}, headers, agent) do
      state = Agent.get(agent, & &1)

      session =
        if state.stateful do
          n = Agent.get_and_update(agent, &{&1.issued + 1, %{&1 | issued: &1.issued + 1}})
          id = "session-#{n}"
          Agent.update(agent, &put_in(&1, [:sessions, id], headers["authorization"]))
          [{"mcp-session-id", id}]
        else
          []
        end

      result = %{
        "protocolVersion" => @version,
        "capabilities" => %{"tools" => %{}},
        "serverInfo" => %{"name" => "fake", "version" => "1"}
      }

      {200, json(200, %{"jsonrpc" => "2.0", "id" => id, "result" => result}, session)}
    end

    defp route("DELETE", _rpc, headers, agent) do
      state = Agent.get(agent, & &1)
      id = headers["mcp-session-id"]

      # A server too slow to answer: it says it was asked, and the connection hangs until
      # it is dropped unanswered.
      if state.delete == :slow do
        send(state.test, {:fake_mcp_slow_delete, id})
        Process.sleep(@slow_ms)
        exit(:normal)
      end

      cond do
        state.delete == :not_allowed ->
          {405, respond(405, "text/plain", "", [])}

        Map.has_key?(state.sessions, id) ->
          Agent.update(agent, &%{&1 | sessions: Map.delete(&1.sessions, id)})
          {200, respond(200, "text/plain", "", [])}

        true ->
          {state.forgotten, respond(state.forgotten, "text/plain", "", [])}
      end
    end

    defp route("POST", rpc, headers, agent) do
      state = Agent.get(agent, & &1)
      id = headers["mcp-session-id"]

      if state.calls != :ok and rpc["method"] == "tools/call",
        do: scripted(state.calls, state, rpc, id),
        else: checked(state, rpc, headers)
    end

    defp route(_method, _rpc, _headers, _agent), do: {405, respond(405, "text/plain", "", [])}

    defp checked(state, rpc, headers) do
      id = headers["mcp-session-id"]

      cond do
        anonymous_list?(state, rpc, headers) ->
          refuse(401, "Unauthorized: a body nothing is to log")

        not state.stateful ->
          answer(rpc)

        id == nil ->
          refuse(400, "Bad Request: No valid session ID provided")

        not Map.has_key?(state.sessions, id) ->
          forgotten(state.forgotten)

        state.sessions[id] != headers["authorization"] ->
          refuse(403, "Not this session's")

        state.bad_calls and rpc["method"] == "tools/call" ->
          refuse(400, "Bad Request: no")

        true ->
          answer(rpc)
      end
    end

    defp anonymous_list?(state, rpc, headers),
      do:
        state.signed_in_lists and rpc["method"] == "tools/list" and
          headers["authorization"] == nil

    defp scripted(:trickle, _state, rpc, _id), do: trickle(rpc)

    defp scripted({:text, text}, _state, %{"id" => id}, _id) do
      result = %{"content" => [%{"type" => "text", "text" => text}]}
      {200, json(200, %{"jsonrpc" => "2.0", "id" => id, "result" => result}, [])}
    end

    defp scripted({:result, result}, _state, %{"id" => id}, _id),
      do: {200, json(200, %{"jsonrpc" => "2.0", "id" => id, "result" => result}, [])}

    # Says it was asked, and sits on the connection until it is dropped unanswered.
    defp scripted(:slow, state, _rpc, id) do
      send(state.test, {:fake_mcp_slow_call, id})
      Process.sleep(@slow_ms)
      exit(:normal)
    end

    # An answer as an event stream that arrives in four pieces, 300 ms apart: longer than a
    # short timeout in all, never silent for that long.
    defp trickle(%{"id" => id}) do
      payload =
        Jason.encode!(%{"jsonrpc" => "2.0", "id" => id, "result" => %{"content" => []}})

      pieces = [": a\n", ": b\n", ": c\n", "data: " <> payload <> "\n\n"]

      {200,
       fn socket ->
         :gen_tcp.send(
           socket,
           "HTTP/1.1 200 X\r\ncontent-type: text/event-stream\r\nconnection: close\r\n\r\n"
         )

         Enum.each(pieces, fn piece ->
           Process.sleep(300)
           :gen_tcp.send(socket, piece)
         end)
       end}
    end

    defp forgotten(404), do: refuse(404, "Session not found")
    defp forgotten(400), do: refuse(400, "Bad Request: No valid session ID provided")

    defp answer(%{"method" => "notifications/" <> _}),
      do: {202, respond(202, "text/plain", "", [])}

    defp answer(%{"id" => id, "method" => "tools/list"}) do
      tools = [
        %{
          "name" => "search",
          "description" => "Search the team's notes.",
          "inputSchema" => %{
            "type" => "object",
            "properties" => %{"topic" => %{"type" => "string"}}
          }
        }
      ]

      {200, json(200, %{"jsonrpc" => "2.0", "id" => id, "result" => %{"tools" => tools}}, [])}
    end

    defp answer(%{"id" => id, "method" => "tools/call", "params" => %{"arguments" => args}}) do
      result = %{"content" => [%{"type" => "text", "text" => "three notes on #{args["topic"]}"}]}
      {200, json(200, %{"jsonrpc" => "2.0", "id" => id, "result" => result}, [])}
    end

    defp answer(%{"id" => id}),
      do: {200, json(200, %{"jsonrpc" => "2.0", "id" => id, "result" => %{}}, [])}

    defp answer(_other), do: refuse(400, "not JSON-RPC")

    defp refuse(status, message) do
      error = %{
        "jsonrpc" => "2.0",
        "id" => nil,
        "error" => %{"code" => -32_000, "message" => message}
      }

      {status, json(status, error, [])}
    end

    defp decode(""), do: %{}

    defp decode(body) do
      case Jason.decode(body) do
        {:ok, %{} = decoded} -> decoded
        _other -> %{}
      end
    end

    defp json(status, payload, headers),
      do: respond(status, "application/json", Jason.encode!(payload), headers)
  end
end
