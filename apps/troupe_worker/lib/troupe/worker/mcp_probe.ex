defmodule Troupe.Worker.MCPProbe do
  @moduledoc """
  An administrator's test call of one of the profile's MCP tools, made from this pod, as
  the profile, step by step (`admin.mcp.call`, pushed as `mcp.probe`).

  It calls exactly what a session's tool call calls: the server as this pod loaded it from
  its bundle, its sessions table and all, `Troupe.MCP.authorized/2` for the profile's own
  identity, and `Troupe.MCP.Client` for the wire. Around each part it keeps the time and
  what crossed the wire, which the client tells it through the server's `trace`. A probe
  that took another path would show a call that works where a session's fails, or the
  other way round, and prove nothing.

  Four steps, each stopping the probe where it fails:

  1. **credential**: which mode the server is called with, and for the profile's own
     identity whether a token came, with its claims (subject, audience, scopes or roles,
     expiry), never the token;
  2. **connection**: the server's name resolved here, and its `initialize` answered;
  3. **discovery**: its `tools/list`, which of the tools the bundle lets through, and each
     tool's input schema, which the console builds the argument form from;
  4. **call**: its `tools/call`, the request, the answer and the error object.

  A tool the server does not mark read-only is called only when the plane says the
  administrator typed its name; otherwise the call step is skipped and the answer names
  what to type. Nothing here is kept: the answer goes back to the plane, which shows it to
  the administrator who asked and stores none of it.
  """

  alias Troupe.MCP
  alias Troupe.MCP.{Client, Server, Tool}
  alias Troupe.Protocol.{Error, Text}

  # The most of a tool's answer the probe sends back, as JSON text; past it, it is cut and
  # says so.
  @result_cap 65_536

  @doc """
  Run the probe pushed with `params` (`server`, `tool?`, `arguments?`, `write?`), against
  the servers this pod loaded, or `servers:` in a test.
  """
  @spec run(map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def run(params, opts \\ []) do
    servers =
      Keyword.get_lazy(opts, :servers, fn ->
        Application.get_env(:troupe_core, :mcp_servers, [])
      end)

    name = params["server"]

    case Enum.find(servers, &(&1.name == name)) do
      nil ->
        {:error,
         Error.new(:not_found, %{
           server: name,
           servers: Enum.map(servers, & &1.name),
           reason:
             "this pod loads no MCP server named #{name}: its bundle may not have reached it " <>
               "yet, or the server is not the profile's"
         })}

      %Server{} = server ->
        {:ok, probe(server, params)}
    end
  end

  defp probe(server, params) do
    mark = make_ref()
    probe = self()
    server = %{server | trace: &send(probe, {mark, &1})}
    tool = params["tool"]

    steps = [
      {"credential", fn _known -> credential(server) end},
      {"connection", fn _known -> connection(server) end},
      {"discovery", fn _known -> discovery(server, tool) end},
      {"call", fn known -> call(server, tool, params, known) end}
    ]

    {done, ending} = walk(steps, mark, [], %{})

    # Without a tool, discovery is where the probe was asked to end: the call it skips is
    # not a stop.
    ending =
      if tool == nil and ending["stopped_at"] == "call",
        do: %{ending | "stopped_at" => nil},
        else: ending

    %{
      "server" => server.name,
      "mode" => Atom.to_string(server.credential_mode),
      "tool" => tool,
      "steps" => Enum.reverse(done)
    }
    |> Map.merge(ending)
  end

  # Each step in turn, timed, with the requests it made; the first that does not end `ok`
  # ends the probe, and the answer says which. What a step learnt that a later one needs
  # (whether the chosen tool is read-only) is passed on in `known`.
  defp walk([], _mark, done, _known), do: {done, %{"stopped_at" => nil}}

  defp walk([{name, step} | rest], mark, done, known) do
    started_at = DateTime.utc_now()
    began = System.monotonic_time(:millisecond)
    {outcome, detail, extra, learnt} = four(step.(known))

    detail =
      case exchanges(mark) do
        [] -> detail
        requests -> Map.put(detail, "requests", requests)
      end

    entry = %{
      "name" => name,
      "started_at" => DateTime.to_iso8601(started_at),
      "duration_ms" => System.monotonic_time(:millisecond) - began,
      "outcome" => outcome,
      "detail" => detail
    }

    case outcome do
      "ok" -> walk(rest, mark, [entry | done], Map.merge(known, learnt)) |> with_extra(extra)
      _stopped -> {[entry | done], Map.merge(%{"stopped_at" => name}, extra)}
    end
  end

  defp with_extra({done, ending}, extra), do: {done, Map.merge(extra, ending)}

  defp four({outcome, detail, extra}), do: {outcome, detail, extra, %{}}
  defp four({_outcome, _detail, _extra, _learnt} = all), do: all

  defp exchanges(mark) do
    receive do
      {^mark, exchange} -> [wire(exchange) | exchanges(mark)]
    after
      0 -> []
    end
  end

  defp wire(exchange) do
    for {key, value} <- exchange, not is_nil(value), into: %{}, do: {Atom.to_string(key), value}
  end

  # -- 1. the credential -------------------------------------------------------

  defp credential(%Server{credential_mode: :person}) do
    {"skipped",
     %{
       "mode" => "person",
       "reason" =>
         "this server is called with the credential of the person who runs the session, " <>
           "and the plane holds nobody's: a session's owner calls it as themselves"
     }, %{}}
  end

  defp credential(%Server{credential_mode: :client_credentials} = server) do
    case MCP.profile_token(server, nil) do
      {:ok, token} ->
        detail = acting_for(%{"mode" => "client_credentials", "token" => claims(token)}, server)
        {"ok", detail, %{}}

      {:error, reason} ->
        {"failed", %{"mode" => "client_credentials", "error" => Tool.describe(reason)}, %{}}
    end
  end

  defp credential(%Server{credential_ref: ref, credential: nil} = server) when is_binary(ref) do
    {"failed",
     %{
       "mode" => "profile",
       "credential_ref" => ref,
       "error" =>
         "mcp server #{server.name}: its credential is read from #{ref}, which this pod was " <>
           "not given, so a session's calls go out with none"
     }, %{}}
  end

  defp credential(%Server{credential_ref: ref}) do
    {"ok", %{"mode" => "profile", "credential_ref" => ref, "set" => not is_nil(ref)}, %{}}
  end

  # A test call is in nobody's turn: the administrator who makes it is not a session's
  # person, so it goes without an assertion, as a repository trigger's call does, and says so.
  defp acting_for(detail, %Server{acting_for: true}) do
    Map.put(
      detail,
      "acting_for",
      "none sent: a test call has no person or team behind it, so the server answers it as " <>
        "the system alone; a session's call names the person whose input started its turn"
    )
  end

  defp acting_for(detail, _server), do: detail

  # What a token says of itself, for a JWT: who it is, for whom, what it may do and until
  # when. The token is never in the answer; an opaque one is said to be opaque.
  @claims ~w(iss sub aud azp appid client_id scope scp roles exp)

  defp claims(token) do
    with [_header, payload, _signature] <- String.split(token, "."),
         {:ok, json} <- Base.url_decode64(payload, padding: false),
         {:ok, %{} = claims} <- Jason.decode(json) do
      claims
      |> Map.take(@claims)
      |> Map.update("exp", nil, &expiry/1)
      |> Map.put("kind", "jwt")
    else
      _opaque -> %{"kind" => "opaque"}
    end
  end

  defp expiry(seconds) when is_integer(seconds) do
    case DateTime.from_unix(seconds) do
      {:ok, at} -> DateTime.to_iso8601(at)
      _invalid -> seconds
    end
  end

  defp expiry(other), do: other

  # -- 2. the connection -------------------------------------------------------

  defp connection(server) do
    uri = URI.parse(server.url)
    base = %{"url" => server.url, "host" => uri.host}

    with {:ok, addresses} <- resolve(uri.host),
         base = Map.put(base, "addresses", addresses),
         {:ok, result} <- MCP.authorized(server, &Client.initialize/1) do
      {"ok",
       Map.merge(base, %{
         "protocol_version" => result["protocolVersion"],
         "server_info" => result["serverInfo"]
       }), %{}}
    else
      {:unresolved, reason} ->
        {"failed",
         Map.put(
           base,
           "error",
           "the name #{uri.host} does not resolve from this pod (#{reason})"
         ), %{}}

      {:error, reason} ->
        {"failed", Map.put(base, "error", Tool.describe(reason)), %{}}
    end
  end

  defp resolve(host) when is_binary(host) and host != "" do
    case :inet.getaddrs(String.to_charlist(host), :inet) do
      {:ok, addresses} ->
        {:ok, Enum.map(addresses, &(&1 |> :inet.ntoa() |> to_string()))}

      {:error, _v4} ->
        case :inet.getaddrs(String.to_charlist(host), :inet6) do
          {:ok, addresses} -> {:ok, Enum.map(addresses, &(&1 |> :inet.ntoa() |> to_string()))}
          {:error, reason} -> {:unresolved, reason}
        end
    end
  end

  defp resolve(_host), do: {:unresolved, :no_host}

  # -- 3. discovery ------------------------------------------------------------

  defp discovery(server, tool) do
    case MCP.authorized(server, &Client.list_tools/1) do
      {:ok, listed} ->
        offered =
          Enum.map(listed, fn entry ->
            %{
              "name" => entry["name"],
              "allowed" => Server.offers?(server, entry["name"]),
              "input_schema" => schema(entry)
            }
            |> Map.merge(said(entry))
          end)

        chosen(server, tool, listed, %{"tools" => offered})

      {:error, reason} ->
        {"failed", %{"error" => Tool.describe(reason)}, %{}}
    end
  end

  # What the argument form is built from; a tool that gives none takes no arguments.
  defp schema(entry), do: entry["inputSchema"] || %{"type" => "object", "properties" => %{}}

  defp said(entry) do
    %{title: title, summary: summary, read_only: read_only} = Tool.said(entry)
    %{"title" => title, "summary" => summary, "read_only" => read_only}
  end

  defp chosen(_server, nil, _listed, detail), do: {"ok", detail, %{}}

  defp chosen(server, tool, listed, detail) do
    case Enum.find(listed, &(&1["name"] == tool)) do
      nil ->
        {"failed", Map.put(detail, "error", "#{server.name} offers no tool named #{tool}"), %{}}

      entry ->
        selected =
          entry
          |> said()
          |> Map.merge(%{
            "name" => tool,
            "input_schema" => schema(entry)
          })

        detail = Map.put(detail, "selected", selected)

        if Server.offers?(server, tool) do
          {"ok", detail, %{}, %{read_only: selected["read_only"]}}
        else
          {"failed",
           Map.put(
             detail,
             "error",
             "the bundle's tools list for #{server.name} leaves #{tool} out, so a session on " <>
               "this profile is never offered it"
           ), %{}}
        end
    end
  end

  # -- 4. the call -------------------------------------------------------------

  defp call(_server, nil, _params, _known) do
    {"skipped", %{"reason" => "no tool was named: discovery lists the ones there are"}, %{}}
  end

  defp call(server, tool, params, known) do
    arguments = if is_map(params["arguments"]), do: params["arguments"], else: %{}
    request = %{"method" => "tools/call", "params" => %{"name" => tool, "arguments" => arguments}}

    if params["write"] == true or known[:read_only] == true do
      called(server, tool, arguments, request)
    else
      {"skipped",
       %{
         "request" => request,
         "reason" =>
           "#{server.name} does not mark #{tool} read-only, so it may change something there: " <>
             "type its name to call it"
       }, %{"confirm" => tool}}
    end
  end

  defp called(server, tool, arguments, request) do
    case MCP.authorized(server, &Client.call_tool(&1, tool, arguments, meta())) do
      {:ok, %{"isError" => true} = result} ->
        {"failed",
         %{
           "request" => request,
           "error" => "#{tool} answered with an error: its result says why"
         }, %{"result" => capped(result)}}

      {:ok, result} ->
        {"ok", %{"request" => request}, %{"result" => capped(result)}}

      {:error, {:mcp_error, error}} ->
        {"failed",
         %{
           "request" => request,
           "error_object" => error,
           "error" => Tool.describe({:mcp_error, error})
         }, %{}}

      {:error, reason} ->
        {"failed", %{"request" => request, "error" => Tool.describe(reason)}, %{}}
    end
  end

  # For the server's logs: a test call, not a session's.
  defp meta, do: %{"troupe/test_call" => true}

  defp capped(result) do
    text = Jason.encode!(result)

    if byte_size(text) <= @result_cap,
      do: result,
      else: %{"cut" => true, "text" => Text.cut(text, @result_cap)}
  end
end
