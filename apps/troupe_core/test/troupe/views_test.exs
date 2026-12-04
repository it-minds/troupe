defmodule Troupe.ViewsTest do
  @moduledoc """
  A tool's view (#1350): the test server's `greet` names a `ui://` page, so a call of it, on a
  host that keeps views, reads the page from the server and keeps it, its event carrying the
  view; on a host that keeps none it is the text alone. A view's own tool call, which the
  person approved where the view is shown, runs through the session's gate and is written as
  `view_tool_called`, never into what the model reads; one the session's rules deny is refused.
  """

  use Troupe.SessionCase, async: false

  alias Troupe.Protocol.Event
  alias Troupe.Protocol.Event.Actor
  alias Troupe.Tool
  alias Troupe.Views

  @stub Path.expand("../support/mcp_stub.exs", __DIR__)
  @elixir System.find_executable("elixir") || "elixir"

  setup do
    on_exit(&Views.uninstall/0)
  end

  defp with_stub(context, extra \\ [], config \\ "") do
    File.mkdir_p!(Path.join(context.workspace, ".troupe"))

    File.write!(Path.join(context.workspace, ".troupe/config.yaml"), """
    mcp:
      stub:
        command: #{@elixir}
        args: ["#{@stub}"]
    #{config}
    """)

    %{session: session} = start_session(context, extra)

    greet =
      Troupe.Eventually.eventually(
        fn -> Enum.find(Troupe.Tools.all(session.id), &(Tool.name(&1) == "mcp.stub.greet")) end,
        20_000
      )

    {session, greet}
  end

  defp ctx(session, context) do
    %Troupe.Tool.Ctx{
      session_id: session.id,
      agent_path: ["root"],
      workspace: Troupe.Workspace.new!(context.workspace),
      call_id: "call-1",
      agent_pid: self(),
      config: Troupe.Config.load(context.workspace, state_dir: context.state_dir)
    }
  end

  test "names the view a tools/list entry gives, by the MCP Apps key or the older flat one" do
    assert Views.uri_of(%{"_meta" => %{"ui" => %{"resourceUri" => "ui://a/b"}}}) == "ui://a/b"
    assert Views.uri_of(%{"_meta" => %{"ui/resourceUri" => "ui://a/c"}}) == "ui://a/c"
    assert Views.uri_of(%{"_meta" => %{"ui" => %{"resourceUri" => "https://a/b"}}}) == nil
    assert Views.uri_of(%{"name" => "plain"}) == nil
  end

  test "reads a view's page from what resources/read answered, and refuses what is not a page" do
    contents = [%{"uri" => "ui://a", "mimeType" => "text/html", "blob" => Base.encode64("<p>x</p>")}]
    assert {:ok, %{"html" => "<p>x</p>", "connect_domains" => []}} = Views.document(contents, "ui://a")

    assert {:error, sentence} = Views.document([%{"uri" => "ui://a", "mimeType" => "image/png", "blob" => ""}], "ui://a")
    assert sentence =~ "a view is an HTML page"
    assert {:error, _nothing} = Views.document([], "ui://a")
  end

  test "a call of a tool with a view keeps the view where the host keeps views", context do
    {session, greet} = with_stub(context)
    test = self()

    # A host that keeps none: the text alone, as before.
    assert {:ok, "Hello, Ada!"} = Tool.invoke(greet, %{"name" => "Ada"}, ctx(session, context))

    Views.install(fn params, _ctx ->
      send(test, {:kept, params})
      {:ok, %{"id" => "vw_1", "server" => "stub", "link" => "https://plane.example.test/console#/views/vw_1", "blocked" => []}}
    end)

    assert {:ok, "Hello, Ada!", %{fields: %{"view" => view}}} =
             Tool.invoke(greet, %{"name" => "Ada"}, ctx(session, context))

    assert view == %{"id" => "vw_1", "server" => "stub", "link" => "https://plane.example.test/console#/views/vw_1", "blocked" => []}
    assert_received {:kept, kept}
    assert %{"server" => "stub", "tool" => "greet", "call_id" => "call-1", "uri" => "ui://stub/greeting"} = kept
    assert kept["connect_domains"] == ["https://api.example.test"]
    assert kept["html"] =~ "ui/initialize"
    refute Map.has_key?(kept, "arguments")

    # A refusal is said on the event, and the call's text stands.
    Views.install(fn _params, _ctx -> {:error, "an administrator has switched artifacts off on this plane"} end)

    assert {:ok, "Hello, Ada!", %{fields: %{"view_error" => sentence}}} =
             Tool.invoke(greet, %{"name" => "Ada"}, ctx(session, context))

    assert sentence == "the view was not kept: an administrator has switched artifacts off on this plane"

    # A failed call has no view.
    assert {:error, "nobody to greet"} = Tool.invoke(greet, %{"name" => "nobody"}, ctx(session, context))
  end

  test "a view's tool call runs through the session's gate and is written as view_tool_called", context do
    {session, _greet} = with_stub(context)
    sid = session.id
    :ok = Troupe.subscribe(sid)
    ada = Actor.user("ada")

    call = %{view: "vw_1", server: "stub", tool: "greet", arguments: %{"name" => "Bo"}, command_id: "c-9"}
    assert {:ok, %{ok?: true, content: "Hello, Bo!"}} = Troupe.view_call(sid, call, ada)

    assert_receive {:troupe_event, ^sid, %Event{type: "view_tool_called", data: data, actor: actor}}, 5_000
    assert data == %{"view" => "vw_1", "server" => "stub", "tool" => "greet", "ok" => true, "command_id" => "c-9"}
    assert actor.subject == "ada"
    refute_received {:troupe_event, ^sid, %Event{type: "tool_call_started"}}

    # A tool the server does not offer here, and a session that is not running.
    assert {:error, {:refused, "There is no tool named mcp.stub.wave."}} =
             Troupe.view_call(sid, %{call | tool: "wave"}, ada)
    assert {:error, :no_session} = Troupe.view_call("s-nowhere", call, ada)
  end

  test "a view's tool call the session's rules deny is refused", context do
    {session, _greet} = with_stub(context, [], "permissions:\n  deny: [\"mcp(stub.greet)\"]")
    call = %{view: "vw_1", server: "stub", tool: "greet", arguments: %{"name" => "Bo"}, command_id: nil}
    assert {:error, {:refused, _sentence}} = Troupe.view_call(session.id, call, nil)
  end
end
