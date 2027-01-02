defmodule Troupe.MCPTest do
  @moduledoc """
  Tools that live on somebody else's server.

  The done item is a negative one — the mock MCP server only ever receives the service
  credential — so the test runs a real HTTP server in the shape of an MCP server and
  reads every header of every request that arrives. Asserting on what this code believes
  it sends would prove nothing, because the question is precisely whether that belief is
  right.
  """

  use ExUnit.Case, async: false

  import Troupe.Test.LoopbackHTTP, only: [headers: 1, read_request: 1, respond: 3]

  alias Troupe.MCP
  alias Troupe.MCP.{Client, Server, Sessions}
  alias Troupe.Protocol.Principal
  alias Troupe.{Tool, Tools, Workspace}
  alias Troupe.Tool.Ctx
  alias Troupe.Tools.OutsideText

  @moduletag timeout: 60_000

  setup do
    test = self()

    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, packet: :raw, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    spawn_link(fn -> serve(listener, test) end)
    on_exit(fn -> :gen_tcp.close(listener) end)

    System.put_env("MOCK_MCP_SERVICE_CREDENTIAL", "svc-secret-9931")
    on_exit(fn -> System.delete_env("MOCK_MCP_SERVICE_CREDENTIAL") end)

    server =
      Server.from_config(%{
        name: "notes",
        url: "http://127.0.0.1:#{port}/mcp",
        credential_ref: "MOCK_MCP_SERVICE_CREDENTIAL"
      })

    %{server: server, port: port}
  end

  describe "the credential" do
    test "is the only thing the server ever receives", context do
      assert {:ok, _tools} = Client.list_tools(context.server)
      listing = assert_request()

      assert listing.headers["authorization"] == "Bearer svc-secret-9931"

      tools = MCP.tools(context.server)
      assert [tool] = tools

      assert {:ok, _output} = Tool.invoke(tool, %{"topic" => "a thing"}, ctx())
      call = assert_request()

      assert call.headers["authorization"] == "Bearer svc-secret-9931"

      # Everything that crossed, across both requests, and no user token anywhere in it.
      both = listing.raw <> call.raw

      refute both =~ "user-token"
      refute both =~ "eyJ"
      refute both =~ "refresh"
      refute both =~ "ada@example.test"

      # There is exactly one credential-bearing header, and it is the service one.
      assert Map.keys(call.headers) |> Enum.filter(&(&1 in ~w(authorization x-api-key cookie))) ==
               ["authorization"]
    end

    test "the session travels as metadata, which is not a credential", context do
      [tool] = MCP.tools(context.server)
      _listing = assert_request()

      assert {:ok, _output} = Tool.invoke(tool, %{"topic" => "a thing"}, ctx())
      call = assert_request()

      # Named, so the server can log which session called it — and useless anywhere
      # else, because it is an identifier rather than a bearer of anything.
      assert call.body["params"]["_meta"]["troupe/session"] == "s-1"
      assert call.body["params"]["_meta"]["troupe/agent"] == "root"
      refute call.body["params"]["_meta"]["troupe/token"]
    end

    test "a reference with no value behind it sends no credential at all", context do
      bare = Server.from_config(%{name: "notes", url: context.server.url, credential_ref: "NOT_SET_ANYWHERE"})

      assert {:ok, _} = Client.list_tools(bare)
      listing = assert_request()

      refute Map.has_key?(listing.headers, "authorization")
    end

    test "inspecting a server shows the reference, never the value", context do
      rendered = inspect(context.server)

      assert rendered =~ "notes"
      assert rendered =~ "MOCK_MCP_SERVICE_CREDENTIAL"
      refute rendered =~ "svc-secret-9931"
    end
  end

  describe "a server that says the call failed" do
    test "is a failed call, with the server's words", context do
      [tool] = MCP.tools(context.server)

      assert {:error, "the notes are locked"} = Tool.invoke(tool, %{"topic" => "broken"}, ctx())
      assert %{ok?: false, content: "the notes are locked"} = Tools.execute(tool, %{"topic" => "broken"}, ctx())
    end

    test "with no text says so", context do
      [tool] = MCP.tools(context.server)

      assert {:error, "the server said the call failed, and gave no reason"} =
               Tool.invoke(tool, %{"topic" => "mute"}, ctx())
    end

    test "is behind the outside-text line where the server is marked", context do
      marked = %{context.server | returns: :outside_text, outside_text: :all}
      [tool] = MCP.tools(marked)

      assert %{ok?: false, content: content} = Tools.execute(tool, %{"topic" => "broken"}, ctx())
      assert content == OutsideText.line(tool) <> "\nthe notes are locked"
    end
  end

  describe "as tools" do
    test "appear as mcp.<server>.<tool> and ask by default", context do
      [tool] = MCP.tools(context.server)
      _listing = assert_request()

      assert tool.name == "mcp.notes.search"
      assert Tool.name(tool) == "mcp.notes.search"
      assert Tool.default_permission(tool) == :ask
      assert Tool.mode(tool) == :task
      assert Tool.schema(tool)["properties"]["topic"]
      assert Tool.describe(tool, ctx()) =~ "notes MCP server"
    end

    test "go through the same allowlist and permission map as a built-in", context do
      tools = MCP.tools(context.server)
      _listing = assert_request()

      Application.put_env(:troupe_core, :remote_tools, tools)
      on_exit(fn -> Application.delete_env(:troupe_core, :remote_tools) end)

      assert {:ok, found} = Tools.fetch("mcp.notes.search")
      assert found.name == "mcp.notes.search"

      # A profile that does not list it cannot call it, exactly as for `shell`.
      narrow = definition(tools: ["read_file"])
      assert {:reject, rejected} = Tools.authorize("mcp.notes.search", narrow, ctx())
      assert rejected.content == "The agent test has no tool mcp.notes.search."

      # A profile that denies it cannot either.
      denied = definition(permissions: %{"mcp.notes.search" => :deny})

      assert {:reject, _} = Tools.authorize("mcp.notes.search", denied, ctx())

      # And one that allows it gets a runnable tool with its mode.
      open = definition([])
      assert {:run, runnable, :task} = Tools.authorize("mcp.notes.search", open, ctx())
      assert Tool.name(runnable) == "mcp.notes.search"
    end

    test "a server that is down costs its tools and nothing else", _context do
      down = Server.from_config(%{name: "gone", url: "http://127.0.0.1:1/mcp"})
      assert MCP.tools(down) == []
    end

    test "an error from the server is a readable tool result, not a crash", context do
      [tool] = MCP.tools(context.server)
      _listing = assert_request()

      assert {:error, message} = Tool.invoke(tool, %{"topic" => "explode"}, ctx())
      _call = assert_request()

      assert message =~ "the MCP server refused"
      assert message =~ "no such topic"
    end
  end

  # -- a mock MCP server ------------------------------------------------------

  defp definition(overrides) do
    %Troupe.Agent.Definition{
      name: "test",
      mode: :primary,
      prompt: "",
      tools: Keyword.get(overrides, :tools, :all),
      permissions: Keyword.get(overrides, :permissions, %{})
    }
  end

  describe "a server that acts as the session's owner" do
    setup context do
      person =
        Server.from_config(%{
          name: "notes",
          url: "http://127.0.0.1:#{context.port}/mcp",
          credential_mode: "person"
        })

      # Nothing resolved: there is no environment variable for a person-mode server and
      # the value is not the pod's to hold.
      assert person.credential == nil
      assert person.credential_mode == :person
      assert Server.slot(person) == "notes"

      on_exit(fn -> Application.delete_env(:troupe_core, :person_credentials) end)
      %{person: person}
    end

    test "answers not_connected, readably, when nobody has connected it", context do
      assert [tool] = MCP.tools(context.person)
      # Discovery is the profile's and happens without anybody's credential.
      _listing = assert_request()

      # No lookup installed at all, which is what a laptop and a local session both mean.
      assert {:ok, output} = Tool.invoke(tool, %{"topic" => "a thing"}, owned_ctx("idp|ada"))

      assert %{"error" => "not_connected", "server" => "notes", "hint" => hint} =
               Jason.decode!(output)

      assert hint =~ "Connections"

      # And the session carries on: nothing was sent, and this is a result the model can
      # read rather than a transport error it would retry four times.
      refute_received {:mcp_request, _}
    end

    test "sends the owner's credential, and only for the call", context do
      Application.put_env(:troupe_core, :person_credentials, fn _server, ctx ->
        case MCP.owner_of(ctx) do
          "idp|ada" -> {:ok, "ada-personal-4417"}
          _other -> {:error, :not_connected}
        end
      end)

      assert [tool] = MCP.tools(context.person)
      _listing = assert_request()

      assert {:ok, _output} = Tool.invoke(tool, %{"topic" => "a thing"}, owned_ctx("idp|ada"))
      call = assert_request()

      assert call.headers["authorization"] == "Bearer ada-personal-4417"

      # A session whose owner has not connected gets the refusal, on the same server, at
      # the same moment — the credential is the session's, not the pod's.
      assert {:ok, output} = Tool.invoke(tool, %{"topic" => "a thing"}, owned_ctx("idp|bo"))
      assert %{"error" => "not_connected"} = Jason.decode!(output)
    end

    test "a call carries whose credential it is, so a renewed token's session replaces only its owner's",
         context do
      {:ok, issued} = Agent.start_link(fn -> 0 end)

      # Each call gets a fresh token, as a key manager renewing it would hand out.
      Application.put_env(:troupe_core, :person_credentials, fn _server, ctx ->
        n = Agent.get_and_update(issued, &{&1 + 1, &1 + 1})
        {:ok, "#{MCP.owner_of(ctx)}-token-#{n}"}
      end)

      {:ok, holder} = Sessions.start_link()
      [tool] = MCP.tools(%{context.person | sessions: Sessions.table(holder)})
      _listing = assert_request()

      for owner <- ["idp|ada", "idp|bo", "idp|ada"] do
        assert {:ok, _} = Tool.invoke(tool, %{"topic" => "a thing"}, owned_ctx(owner))
        _call = assert_request()
      end

      owners =
        holder
        |> Sessions.table()
        |> :ets.tab2list()
        |> Enum.map(fn {_key, session} -> session.owner end)
        |> Enum.sort()

      # Discovery's, with nobody's credential, and one each for Ada's latest and Bo's.
      assert owners == [nil, "idp|ada", "idp|bo"]
      :ok = GenServer.stop(holder)
    end

    test "says which identity a call would go out as", context do
      Application.put_env(:troupe_core, :mcp_servers, [context.person])
      on_exit(fn -> Application.delete_env(:troupe_core, :mcp_servers) end)

      tools = MCP.tools(context.person)
      _listing = assert_request()
      Application.put_env(:troupe_core, :remote_tools, tools)
      on_exit(fn -> Application.delete_env(:troupe_core, :remote_tools) end)

      assert [%{name: name}] = tools

      # Both halves. Ada is running her own session, so they are equal — and are written
      # anyway, because a field omitted when it matches cannot be read afterwards: absent
      # because they were the same, or absent because nothing wrote it, look identical.
      assert %Principal{subject: "idp|ada", actor: "idp|ada"} =
               Tools.identity_of(name, owned_ctx("idp|ada"))

      refute Principal.delegated?(Tools.identity_of(name, owned_ctx("idp|ada")))

      # A built-in is not a credential anybody chose, so there is no question to answer.
      assert Tools.identity_of("write_file", owned_ctx("idp|ada")) == nil
    end

    test "names the credential's owner and the session's owner separately", context do
      Application.put_env(:troupe_core, :mcp_servers, [context.person])
      on_exit(fn -> Application.delete_env(:troupe_core, :mcp_servers) end)

      tools = MCP.tools(context.person)
      _listing = assert_request()
      Application.put_env(:troupe_core, :remote_tools, tools)
      on_exit(fn -> Application.delete_env(:troupe_core, :remote_tools) end)

      [%{name: name}] = tools

      # A profile-mode server's credential belongs to nobody in particular: it is the
      # service account the operator injected, the same for every session. Naming a person
      # there would be a lie about whose credential went out.
      Application.put_env(:troupe_core, :mcp_servers, [%{context.person | credential_mode: :profile}])

      assert %Principal{subject: "profile", actor: "idp|ada"} =
               Tools.identity_of(name, owned_ctx("idp|ada"))
    end
  end

  # The pod's half, with a real token endpoint and transit, is the worker's
  # `ClientCredentialsTest`; this is the contract `troupe_core` holds the host to.
  describe "a server called as the profile's own identity (Decision 747)" do
    setup context do
      server = %{context.server | credential_mode: :client_credentials, credential: nil}
      on_exit(fn -> Application.delete_env(:troupe_core, :profile_tokens) end)
      %{identity: server}
    end

    test "is called with the token the host gives, and a 401 gets one other token, once",
         context do
      test = self()

      Application.put_env(:troupe_core, :profile_tokens, fn _server, rejected ->
        send(test, {:asked, rejected})
        {:ok, if(rejected, do: "second", else: "first")}
      end)

      call = fn server ->
        send(test, {:called, server.credential})
        if server.credential == "first", do: {:error, {:unauthorized, nil}}, else: {:ok, :listed}
      end

      assert {:ok, :listed} = MCP.authorized(context.identity, call)
      assert_received {:asked, nil}
      assert_received {:called, "first"}
      assert_received {:asked, "first"}
      assert_received {:called, "second"}

      # A server that refuses the new one too is not asked a third time.
      refusing = fn server ->
        send(test, {:called, server.credential})
        {:error, {:unauthorized, nil}}
      end

      assert {:error, {:unauthorized, nil}} = MCP.authorized(context.identity, refusing)
      assert_received {:called, "first"}
      assert_received {:called, "second"}
      refute_received {:called, _third}
    end

    test "with no host to ask, says so instead of calling without a credential", context do
      assert {:error, sentence} =
               MCP.authorized(context.identity, fn _server -> flunk("called") end)

      assert sentence =~ "mcp server notes"
      assert sentence =~ "client credentials"
      assert MCP.tools(context.identity) == []
      refute_received {:mcp_request, _}
    end
  end

  defp ctx do
    %Ctx{
      session_id: "s-1",
      agent_path: ["root"],
      workspace: %Workspace{root: "/tmp", root_real: "/tmp", root_key: "/tmp"},
      call_id: "call-1",
      agent_pid: self()
    }
  end

  # The handshake every request to a server now opens with, when nothing keeps its session
  # (Decision 746), is passed over: these tests read the request it was for. It carries
  # the same credential, and `Troupe.MCPHandshakeTest` reads it.
  defp assert_request(timeout \\ 5_000) do
    receive do
      {:mcp_request, %{body: %{"method" => method}}}
      when method in ["initialize", "notifications/initialized"] ->
        assert_request(timeout)

      {:mcp_request, request} ->
        request
    after
      timeout -> flunk("the MCP server saw no request within #{timeout}ms")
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
      send(test, {:mcp_request, %{raw: raw, headers: headers(head), body: decoded}})
      :gen_tcp.send(socket, response(decoded))
    end

    :gen_tcp.close(socket)
  end

  # A notification is accepted with no body, as the specification has a server do: the
  # handshake sends one (Decision 746).
  defp response(%{"method" => "notifications/" <> _}),
    do: ["HTTP/1.1 202 Accepted\r\n", "content-length: 0\r\n", "connection: close\r\n\r\n"]

  defp response(%{"id" => id, "method" => "tools/list"}) do
    reply(id, %{
      "tools" => [
        %{
          "name" => "search",
          "description" => "Search the team's notes.",
          "inputSchema" => %{
            "type" => "object",
            "properties" => %{"topic" => %{"type" => "string"}},
            "required" => ["topic"]
          }
        }
      ]
    })
  end

  defp response(%{"id" => id, "method" => "tools/call", "params" => %{"arguments" => %{"topic" => "explode"}}}) do
    error(id, "no such topic")
  end

  defp response(%{"id" => id, "method" => "tools/call", "params" => %{"arguments" => %{"topic" => "broken"}}}) do
    reply(id, %{"isError" => true, "content" => [%{"type" => "text", "text" => "the notes are locked"}]})
  end

  defp response(%{"id" => id, "method" => "tools/call", "params" => %{"arguments" => %{"topic" => "mute"}}}) do
    reply(id, %{"isError" => true, "content" => []})
  end

  defp response(%{"id" => id, "method" => "tools/call"}) do
    reply(id, %{"content" => [%{"type" => "text", "text" => "three notes matched"}]})
  end

  defp response(%{"id" => id}), do: reply(id, %{})

  defp reply(id, result), do: json(%{"jsonrpc" => "2.0", "id" => id, "result" => result})
  defp error(id, message), do: json(%{"jsonrpc" => "2.0", "id" => id, "error" => %{"code" => -32_000, "message" => message}})

  defp json(payload), do: respond(200, "application/json", Jason.encode!(payload))

  # A session has one identity: the owner, fixed at activation, which is what a pod is
  # told in its attribution and what a person-mode call goes out as however many people
  # are attached.
  defp owned_ctx(owner) do
    %{ctx() | config: %Troupe.Config{attribution: %{owner: owner, team: "engineering"}}}
  end
end
