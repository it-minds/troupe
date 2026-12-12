defmodule Troupe.Session.MCPCallsTest do
  @moduledoc """
  The gate's verdict on a session's MCP tool calls reaches the configured sink, once per
  call, as metadata: the server, the tool, the verdict and its answer, the agent and when.
  Never the arguments. A built-in tool's call reaches no sink, and with no sink the gate
  does what it did.

  Not async: the pod's discovered tools and the sink both live in the application
  environment, which every session in the VM reads.
  """

  use Troupe.SessionCase, async: false

  alias Troupe.Config.Permissions
  alias Troupe.Session.Approvals

  @secret "ARG-NOBODY-MAY-SEE"

  setup do
    test = self()

    Application.put_env(:troupe_core, :remote_tools, [
      fake_mcp_tool("jira", "create_issue"),
      fake_mcp_tool("jira", "comment"),
      fake_mcp_tool("jira", "delete_issue")
    ])

    Application.put_env(:troupe_core, :mcp_calls_sink, __MODULE__.Sink)
    Application.put_env(:troupe_core, :mcp_calls_sink_test, test)

    on_exit(fn ->
      Application.delete_env(:troupe_core, :remote_tools)
      Application.delete_env(:troupe_core, :mcp_calls_sink)
      Application.delete_env(:troupe_core, :mcp_calls_sink_test)
    end)

    :ok
  end

  test "an allowed, an asked and a refused call each reach the sink with their verdict, and no argument does",
       context do
    rules =
      Permissions.from(
        %{
          "allow" => ["mcp(jira.create_issue)"],
          "ask" => ["mcp(jira.comment)"],
          "deny" => ["mcp(jira.delete_issue)"]
        },
        :user,
        "/home/me/.config/troupe/config.yaml"
      )

    %{session: session} =
      start_session(context,
        config_overrides: [auto_approve: false, permissions: rules],
        steps: [
          {:tools, [{"mcp.jira.create_issue", %{"title" => @secret}}]},
          {:tools, [{"mcp.jira.comment", %{"body" => @secret}}]},
          {:tools, [{"mcp.jira.delete_issue", %{"key" => @secret}}]},
          {:text, "done"}
        ]
      )

    Troupe.subscribe(session.id)
    Troupe.send_input(session.id, "go")

    await_event(session.id, :approval_requested)
    [pending] = Approvals.pending(session.id)
    Approvals.decide(session.id, pending.call_id, :allow, nil)
    await_state(session.id, [:idle], 10_000)

    assert_received {:mcp_call, id, %{server: "jira", tool: "create_issue", verdict: "allowed"} = allowed}
    assert id == session.id
    assert allowed.answer == nil
    assert allowed.agent == "root"
    assert %DateTime{} = allowed.at

    assert_received {:mcp_call, _id, %{server: "jira", tool: "comment", verdict: "asked", answer: "allow"}}
    assert_received {:mcp_call, _id, %{server: "jira", tool: "delete_issue", verdict: "refused"} = refused}
    assert refused.answer == nil

    # Three calls, three records, and the arguments in none of them.
    refute_received {:mcp_call, _id, _call}
    refute inspect([allowed, refused]) =~ @secret
  end

  test "a no at the gate is recorded as asked and denied; a built-in tool's call reaches no sink",
       context do
    rules = Permissions.from(%{"ask" => ["mcp(jira.comment)"]}, :user, "/home/me/.config/troupe/config.yaml")

    %{session: session} =
      start_session(context,
        config_overrides: [auto_approve: false, permissions: rules],
        steps: [
          {:tools, [{"mcp.jira.comment", %{"body" => @secret}}]},
          {:tools, [{"todo_write", %{"items" => [%{"content" => "a"}]}}]},
          {:text, "done"}
        ]
      )

    Troupe.subscribe(session.id)
    Troupe.send_input(session.id, "go")

    await_event(session.id, :approval_requested)
    [pending] = Approvals.pending(session.id)
    Approvals.decide(session.id, pending.call_id, :deny, nil)
    await_state(session.id, [:idle], 10_000)

    assert_received {:mcp_call, _id, %{tool: "comment", verdict: "asked", answer: "deny"}}
    refute_received {:mcp_call, _id, _call}
  end

  test "with no sink configured the gate records nothing and the call runs as before", context do
    Application.delete_env(:troupe_core, :mcp_calls_sink)

    %{session: session} =
      start_session(context,
        steps: [{:tools, [{"mcp.jira.create_issue", %{"title" => "t"}}]}, {:text, "done"}]
      )

    Troupe.subscribe(session.id)
    Troupe.send_input(session.id, "go")
    await_state(session.id, [:idle], 10_000)

    [completed] = events_of_type(session.id, "tool_call_completed")
    assert completed.data["ok"]
    refute_received {:mcp_call, _id, _call}
  end

  defp fake_mcp_tool(server, tool) do
    %Troupe.MCP.Tool{
      name: Troupe.MCP.tool_name(server, tool),
      remote_name: tool,
      server: server,
      description: "a tool",
      schema: %{"type" => "object"},
      run: fn _arguments, _ctx -> {:ok, "done"} end
    }
  end

  defmodule Sink do
    @moduledoc false
    @behaviour Troupe.Session.MCPCalls.Sink

    @impl true
    def record(session_id, call) do
      send(Application.get_env(:troupe_core, :mcp_calls_sink_test), {:mcp_call, session_id, call})
      :ok
    end
  end
end
