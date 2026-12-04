defmodule Troupe.MCP.Client do
  @moduledoc """
  The wire half of MCP: JSON-RPC over streamable HTTP.

  One POST per request, with `Accept: application/json, text/event-stream` — a server
  may answer either way and the specification allows both, so both are handled rather
  than one being assumed. A single request/response is all Troupe needs: tool discovery
  and tool calls are both one round trip, and the parts of MCP that stream are the parts
  Troupe does not use.

  **Before the first request to a server, the handshake** (Decision 746). The MCP
  lifecycle opens with `initialize` and `notifications/initialized`, and a server that
  keeps state per client answers the first with an `Mcp-Session-Id` it then wants on every
  request, refusing one without it. So the first call to a server sends both, and what the
  server answered — its session id, if it gave one, and the protocol version it chose,
  which every request after carries — is kept in the caller's `Troupe.MCP.Sessions`, under
  the server and the credential that went out. A server that gives no session id keeps
  none, and is called as before once the handshake is done. A `404` to a request that
  carried a session id is the server having forgotten it, and so is a `400`, which some
  servers built on the SDKs answer instead (Decision 757): one new handshake, and the
  request once more. A session kept for a credential that replaced another, a token
  renewed, ends the one the other opened. A call with nowhere to keep a session (a server
  tried before it is kept) opens one for that request and ends it after.

  Every request carries the server's service credential, and the headers a person's own
  server's entry names (Decision 820) — the handshake's and the `DELETE` that ends a
  session too, since a server that wants a key wants it from the first request — and
  nothing about the session except metadata for the server's own logs. That separation
  is the whole point of this module being the only place that talks to an MCP server. A
  server the profile calls as itself may be told who a turn is for, in an assertion the
  plane signed (`Server.assertion`): a hint that narrows what the system is shown, never a
  credential, and not part of what the MCP session is kept under.

  A *personal* connector — one a harness offers, running on somebody's own machine —
  goes through exactly this code with exactly these rules. The difference is whose
  credential it is and where the process runs, not what is sent.

  **Where a person's own server is called from their machine** (`pinned`, Decision 875),
  every request goes through `Troupe.MCP.Address`: to an address the server's name
  resolved to and passed at, never a link-local, cloud metadata or unspecified one, and a
  redirect is checked the same way before it is followed. A refusal comes back as its
  sentence.
  """

  alias Troupe.MCP.{Address, Server, Sessions}

  @protocol_version "2025-06-18"
  # How long the `DELETE` that ends a session is waited on.
  @ends_within 3_000

  @doc "Ask a server what it can do."
  @spec list_tools(Server.t()) :: {:ok, [map()]} | {:error, term()}
  def list_tools(%Server{} = server) do
    with {:ok, result} <- request(server, "tools/list", %{}) do
      {:ok, Map.get(result, "tools", [])}
    end
  end

  @doc """
  Call one of a server's tools.

  `meta` is where the session's identity goes — as `_meta`, which MCP reserves for
  exactly this — so a server can log which session called it without ever being handed
  something it could present as that user.
  """
  @spec call_tool(Server.t(), String.t(), map(), map()) :: {:ok, map()} | {:error, term()}
  def call_tool(%Server{} = server, tool, args, meta \\ %{}) do
    params =
      %{"name" => tool, "arguments" => args}
      |> then(fn params -> if meta == %{}, do: params, else: Map.put(params, "_meta", meta) end)

    request(server, "tools/call", params)
  end

  @doc """
  Read one of a server's resources (`resources/read`): its `contents`, each with `uri`,
  `mimeType`, `text` or `blob`, and `_meta`. What a tool's `ui://` view is read with.
  """
  @spec read_resource(Server.t(), String.t()) :: {:ok, [map()]} | {:error, term()}
  def read_resource(%Server{} = server, uri) do
    with {:ok, result} <- request(server, "resources/read", %{"uri" => uri}) do
      {:ok, List.wrap(result["contents"])}
    end
  end

  @doc """
  `initialize` alone, keeping nothing: what a server answers before any session, which
  is where a sign-in's discovery starts (Decision 741). A session it issues anyway is
  ended at once.
  """
  @spec initialize(Server.t()) :: {:ok, map()} | {:error, term()}
  def initialize(%Server{} = server) do
    headers = Server.headers(server)
    response = post(server, headers, nil, message("initialize", hello()))

    with {:ok, result} <- answer(response) do
      end_session(%{
        opened(server, headers, response, result)
        | ends_with: Server.lasting(headers)
      })

      {:ok, result}
    end
  end

  @doc """
  End a session at its server, with a `DELETE`. Best-effort: a server may refuse it
  (`405`), and whatever it answers, the session is not used again. Waited on
  #{@ends_within} ms at most.

  The request runs in a process of its own that is ended when the wait is up, never cut
  off by a receive timeout: a connection whose request timed out goes back to the pool
  still waiting on the server's answer, and the next request lent it waits behind that
  answer, while one whose process ended is closed and dropped from the pool.
  """
  @spec end_session(Sessions.session()) :: :ok
  def end_session(%{id: id, url: url, version: version, ends_with: headers} = session)
      when is_binary(id) and is_list(headers) do
    request =
      [
        method: :delete,
        url: url,
        headers: [{"mcp-session-id", id}, {"mcp-protocol-version", version}] ++ headers,
        # Past the wait, so the wait is what ends it.
        receive_timeout: @ends_within * 2,
        connect_options: [timeout: @ends_within],
        retry: false
      ] ++ reach(session)

    task = Task.async(Req, :request, [request])
    _ = Task.yield(task, @ends_within) || Task.shutdown(task, :brutal_kill)
    :ok
  end

  def end_session(_session), do: :ok

  # -- the session ------------------------------------------------------------

  # The headers are read once per request, so the session it goes in and the request
  # itself carry the same credential. The session is kept under them without the acting-for
  # assertion: it is the system's, and every person a call names shares it.
  defp request(server, method, params) do
    headers = Server.headers(server)
    message = message(method, params)
    key = Sessions.key(server.url, Server.lasting(headers))

    with {:ok, session, held} <- session(server, headers, key) do
      case answer(post(server, headers, session, message)) do
        {:error, {:unexpected_status, 404, _body}} when is_binary(session.id) ->
          Sessions.forget(server.sessions, key, session)
          again(server, headers, key, message)

        # What the TypeScript SDK's example servers, and the Python SDK's before it changed
        # to `404`, answer for a session they have forgotten. A server may mean something
        # else by it and still hold the session, so it is ended rather than left there.
        {:error, {:unexpected_status, 400, _body}} when is_binary(session.id) ->
          Sessions.forget(server.sessions, key, session)
          end_session(session)
          again(server, headers, key, message)

        answer ->
          done(answer, session, held)
      end
    end
  end

  # Once, not in a loop: a server that forgets the session it has just issued will not
  # keep the next one either, and a `400` a new session does not cure is the request's.
  defp again(server, headers, key, message) do
    with {:ok, session, held} <- session(server, headers, key) do
      server |> post(headers, session, message) |> answer() |> done(session, held)
    end
  end

  # The session kept for this server and credential, or a new one: kept, or used for this
  # one request when there is nowhere to keep it. Two calls that open one at once both
  # finish the handshake; the one whose session was not kept ends it. One kept for a
  # credential that replaced another ends the other's.
  defp session(server, headers, key) do
    case Sessions.lookup(server.sessions, key) do
      %{} = session -> {:ok, session, :kept}
      nil -> open(server, headers, key)
    end
  end

  defp open(server, headers, key) do
    with {:ok, session} <- handshake(server, headers) do
      case Sessions.keep(server.sessions, key, session) do
        :kept ->
          server.sessions |> Sessions.superseded(key, session) |> Enum.each(&end_session/1)
          {:ok, session, :kept}

        {:taken, theirs} ->
          end_session(%{session | ends_with: Server.lasting(headers)})
          {:ok, theirs, :kept}

        :not_kept ->
          {:ok, %{session | ends_with: Server.lasting(headers)}, :once}
      end
    end
  end

  defp done(answer, session, :once) do
    end_session(session)
    answer
  end

  defp done(answer, _session, :kept), do: answer

  defp handshake(server, headers) do
    response = post(server, headers, nil, message("initialize", hello()))

    with {:ok, result} <- answer(response) do
      session = opened(server, headers, response, result)
      # What it answers is not waited on for anything: a server that wants the session
      # it issued refuses the next request if this did not count, and says so there.
      initialized = %{"jsonrpc" => "2.0", "method" => "notifications/initialized"}
      _ = post(server, headers, session, initialized)
      {:ok, session}
    end
  end

  defp opened(server, headers, {:ok, response}, result) do
    %{
      id: session_id(response),
      version: negotiated(result),
      url: server.url,
      # A person's credential on a pod is held for as long as a call takes, and not kept
      # here for a `DELETE` later (`Troupe.MCP.Sessions`).
      ends_with:
        if(server.credential_mode == :person and headers != [],
          do: nil,
          else: Server.lasting(headers)
        ),
      kept_for: Sessions.kept_for(server),
      owner: server.owner,
      # The `DELETE` that ends it goes where the server's requests may (Decision 875).
      pinned: server.pinned
    }
  end

  defp session_id(response) do
    case Req.Response.get_header(response, "mcp-session-id") do
      [id | _] when id != "" -> id
      _none -> nil
    end
  end

  # The version the server chose is the one every request after carries; a server that
  # names none is taken to speak the one asked for.
  defp negotiated(%{"protocolVersion" => version}) when is_binary(version) and version != "",
    do: version

  defp negotiated(_result), do: @protocol_version

  defp hello do
    %{
      "protocolVersion" => @protocol_version,
      "capabilities" => %{},
      "clientInfo" => %{"name" => "troupe", "version" => version()}
    }
  end

  # -- transport --------------------------------------------------------------

  defp message(method, params) do
    %{
      "jsonrpc" => "2.0",
      "id" => System.unique_integer([:positive, :monotonic]),
      "method" => method,
      "params" => params
    }
  end

  defp post(server, headers, session, body) do
    sent =
      [
        {"accept", "application/json, text/event-stream"},
        {"mcp-protocol-version", if(session, do: session.version, else: @protocol_version)}
      ] ++ session_header(session)

    started = System.monotonic_time(:millisecond)

    result =
      watched(server.timeout_ms, fn into ->
        [
          method: :post,
          url: server.url,
          json: body,
          headers: sent ++ headers,
          # Past the wait, so the wait is what ends it. The body is read by `into`, which
          # does not decompress, so none is asked for.
          receive_timeout: server.timeout_ms * 2,
          compressed: false,
          into: into,
          retry: false
        ] ++ reach(server)
      end)

    traced(server, body, sent, result, started)
    result
  end

  # What went out and what came back, for whoever asked to be told (`Server.trace`): the
  # headers this module sets and never the ones that carry a credential, which are the
  # server's credential header and the entry's own.
  defp traced(%{trace: trace}, body, sent, result, started) when is_function(trace, 1) do
    exchange = %{
      method: body["method"],
      headers: Map.new(sent),
      duration_ms: System.monotonic_time(:millisecond) - started
    }

    case result do
      {:ok, %Req.Response{status: status, headers: headers}} ->
        trace.(Map.merge(exchange, %{status: status, response_headers: shown(headers)}))

      {:error, reason} ->
        trace.(Map.put(exchange, :error, failure(reason)))
    end

    :ok
  end

  defp traced(_server, _body, _sent, _result, _started), do: :ok

  # A cookie the server sets is a credential of its own.
  defp shown(headers) do
    for {name, values} <- headers, name != "set-cookie", into: %{} do
      {name, values |> List.wrap() |> Enum.join(", ")}
    end
  end

  defp failure(%{__exception__: true} = exception), do: Exception.message(exception)
  defp failure(reason), do: inspect(reason)

  # A request that gets no answer within `idle` ms (a chunk of the answer arriving starts
  # the count again, as a receive timeout does) runs in a process that is ended when the
  # wait is up. A connection whose request timed out goes back to the pool still waiting
  # on the server's answer, and the next request lent it waits behind that answer; one
  # whose process ended is closed and dropped from the pool.
  defp watched(idle, options) do
    watcher = self()
    mark = make_ref()

    into = fn {:data, data}, {request, response} ->
      send(watcher, {mark, :chunk})
      {:cont, {request, %{response | body: response.body <> data}}}
    end

    task = Task.async(Req, :request, [options.(into)])
    result = await(task, mark, idle)
    drain(mark)
    result
  end

  defp await(%Task{ref: ref} = task, mark, idle) do
    receive do
      {^mark, :chunk} ->
        await(task, mark, idle)

      {^ref, result} ->
        Process.demonitor(ref, [:flush])
        result

      {:DOWN, ^ref, _, _, reason} ->
        {:error, reason}
    after
      idle ->
        case Task.shutdown(task, :brutal_kill) do
          {:ok, result} -> result
          _ended -> {:error, %Req.TransportError{reason: :timeout}}
        end
    end
  end

  defp drain(mark) do
    receive do
      {^mark, :chunk} -> drain(mark)
    after
      0 -> :ok
    end
  end

  # A person's own server, called from their machine, is reached only where Decision 875
  # lets it be; a pod's egress is its network policy's.
  defp reach(%{pinned: true}), do: Address.options()
  defp reach(_server_or_session), do: []

  defp session_header(%{id: id}) when is_binary(id), do: [{"mcp-session-id", id}]
  defp session_header(_none), do: []

  # A `401` comes back with what the server wants instead, its `WWW-Authenticate`,
  # which is where a person's sign-in starts (Decision 741), and a `403` for a scope the
  # token lacks with the scope it wants (Decision 872).
  defp answer({:ok, %{status: status} = response}) when status in 200..299, do: decode(response)

  defp answer({:ok, %{status: 401} = response}),
    do: {:error, {:unauthorized, challenge(response)}}

  # A `403` whose challenge says `insufficient_scope` is the specification's step-up: the
  # token is good, and the call wants a scope it was not granted, which the challenge
  # names. Any other `403` is a refusal like any other status.
  #
  # A `403` that says the acting-for assertion was refused is about the assertion, not the
  # token: `{:acting_for_refused, reason}`, the server's reason, so the caller may sign a
  # new one for an assertion that has expired, and say the reason for any other.
  defp answer({:ok, %{status: 403, body: body} = response}) do
    header = challenge(response)

    cond do
      is_binary(header) and Regex.match?(~r/\berror\s*=\s*"?insufficient_scope\b/i, header) ->
        {:error, {:insufficient_scope, header}}

      reason = refused_assertion(body) ->
        {:error, {:acting_for_refused, reason}}

      true ->
        {:error, {:unexpected_status, 403, body}}
    end
  end

  defp answer({:ok, %{status: status, body: body}}),
    do: {:error, {:unexpected_status, status, body}}

  defp answer({:error, %Address.Refused{} = refused}), do: {:error, Exception.message(refused)}
  defp answer({:error, reason}), do: {:error, reason}

  # The server's sentence, in a plain or a JSON body: `The X-Acting-For-Assertion header was
  # refused: <reason>`. The reason alone, bounded, since a body can be a page.
  @refused ~r/X-Acting-For-Assertion header was refused:\s*([^"\r\n]+)/i

  defp refused_assertion(body) do
    text = if is_binary(body), do: body, else: Jason.encode!(body)

    case Regex.run(@refused, text) do
      [_whole, reason] -> reason |> String.trim() |> String.slice(0, 240)
      nil -> nil
    end
  rescue
    _unencodable -> nil
  end

  defp challenge(response) do
    case Req.Response.get_header(response, "www-authenticate") do
      [] -> nil
      values -> Enum.join(values, ", ")
    end
  end

  # A server may answer with a JSON object or with an SSE stream carrying one. Both are
  # allowed, so both are read rather than one being assumed.
  defp decode(%{body: body} = response) do
    case content_type(response) do
      "text/event-stream" <> _rest -> body |> to_string() |> from_sse() |> unwrap()
      _other -> body |> as_map() |> unwrap()
    end
  end

  defp content_type(response) do
    case Req.Response.get_header(response, "content-type") do
      [value | _] -> value
      _ -> ""
    end
  end

  defp as_map(body) when is_map(body), do: body

  defp as_map(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> decoded
      {:error, _reason} -> %{}
    end
  end

  defp as_map(_body), do: %{}

  defp from_sse(body) do
    body
    |> String.split("\n", trim: true)
    |> Enum.filter(&String.starts_with?(&1, "data:"))
    |> Enum.map(&(&1 |> String.replace_prefix("data:", "") |> String.trim()))
    |> Enum.find_value(%{}, fn line ->
      case Jason.decode(line) do
        {:ok, %{"jsonrpc" => _} = decoded} -> decoded
        _ -> nil
      end
    end)
  end

  defp unwrap(%{"result" => result}), do: {:ok, result}
  defp unwrap(%{"error" => error}), do: {:error, {:mcp_error, error}}
  defp unwrap(other), do: {:error, {:unexpected_response, other}}

  defp version do
    case :application.get_key(:troupe_protocol, :vsn) do
      {:ok, vsn} -> List.to_string(vsn)
      _ -> "0.0.0"
    end
  end
end
