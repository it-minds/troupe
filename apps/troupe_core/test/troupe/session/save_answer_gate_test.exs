Code.require_file("../../support/fake_mcp.exs", __DIR__)

defmodule Troupe.Session.SaveAnswerGateTest do
  @moduledoc """
  A call that saves an MCP tool's answer passes the tool's rules and `write_file`'s for the
  path (#1626): one question for both, a deny that refuses it, a session's yes that covers
  this tool's saves and no other write, and an unattended refusal that names both.

  `async: false`: the pod's MCP tools and the audit sink are in the application environment.
  """

  use Troupe.SessionCase, async: false

  alias Troupe.Config.Permissions
  alias Troupe.MCP.{Server, Tool}
  alias Troupe.Protocol.Schema
  alias Troupe.Session.Approvals
  alias Troupe.Test.FakeMCP

  @tool "mcp.sales.orders"

  setup do
    fake = FakeMCP.start(self(), stateful: false)
    FakeMCP.set(fake, :calls, {:text, "a,b\n1,2\n"})
    server = Server.from_config(%{"name" => "sales", "url" => fake.url})
    tool = Tool.new(server, %{"name" => "orders", "description" => "Orders."})

    Application.put_env(:troupe_core, :remote_tools, [tool])
    Application.put_env(:troupe_core, :mcp_calls_sink, __MODULE__.Sink)
    Application.put_env(:troupe_core, :mcp_calls_sink_test, self())

    on_exit(fn ->
      FakeMCP.stop(fake)
      Application.delete_env(:troupe_core, :remote_tools)
      Application.delete_env(:troupe_core, :mcp_calls_sink)
      Application.delete_env(:troupe_core, :mcp_calls_sink_test)
    end)

    %{fake: fake}
  end

  defmodule Sink do
    @behaviour Troupe.Session.MCPCalls.Sink

    @impl true
    def record(session_id, call) do
      send(Application.get_env(:troupe_core, :mcp_calls_sink_test), {:mcp_call, session_id, call})
      :ok
    end
  end

  defp save(path \\ "data/orders.csv"), do: {@tool, %{"save_answer_to" => path}}

  defp rules(set), do: Permissions.from(set, :user, "/home/me/.config/troupe/config.yaml")

  defp run(context, steps, overrides \\ []) do
    %{session: session} =
      start_session(context,
        config_overrides: [auto_approve: false] ++ overrides,
        steps: Enum.map(steps, &{:tools, [&1]}) ++ [{:text, "done"}]
      )

    Troupe.subscribe(session.id)
    Troupe.send_input(session.id, "go")
    session
  end

  defp answer(session, decision) do
    event = await_event(session.id, :approval_requested, 10_000)
    :ok = Approvals.decide(session.id, event.data["call_id"], decision, nil)
    event
  end

  defp results(session), do: events_of_type(session.id, "tool_call_completed")

  defp file(context, path \\ "data/orders.csv"), do: Path.join(context.workspace, path)

  defp calls, do: drain([])

  defp drain(seen) do
    receive do
      {:fake_mcp, %{rpc: "tools/call"} = request} -> drain([request | seen])
      {:fake_mcp, _other} -> drain(seen)
    after
      0 -> Enum.reverse(seen)
    end
  end

  test "one question for both, naming the file", context do
    session = run(context, [save()])
    requested = answer(session, :allow)

    assert requested.data["tool"] == @tool
    assert requested.data["args"] == %{"save_answer_to" => "data/orders.csv"}

    assert requested.data["save"] == %{
             "path" => "data/orders.csv",
             "asks" => [@tool, "write_file"]
           }

    await_state(session.id, [:idle], 10_000)
    assert [_one] = events_of_type(session.id, "approval_requested")
    assert [decided] = events_of_type(session.id, "approval_decided")
    assert decided.data["save"] == requested.data["save"]

    assert File.read!(file(context)) == "a,b\n1,2\n"
    [completed] = results(session)
    assert completed.data["ok"]
    assert completed.data["saved"]["path"] == "data/orders.csv"
    assert completed.data["saved"]["lines"] == 2
    assert [%{params: %{"arguments" => args}}] = calls()
    assert args == %{}

    assert :ok = Schema.validate_event(completed.type, completed.data)
    assert :ok = Schema.validate_event(requested.type, requested.data)
    assert :ok = Schema.validate_event(decided.type, decided.data)
  end

  test "a deny on the path refuses the call by write_file's rule", context do
    session =
      run(context, [save("secret/out.csv")],
        permissions:
          rules(%{"allow" => ["mcp(sales.orders)"], "deny" => ["write_file(secret/**)"]})
      )

    await_state(session.id, [:idle], 10_000)

    [completed] = results(session)
    refute completed.data["ok"]

    assert completed.data["content"] =~
             "This call to write_file was refused by the rule deny write_file(secret/**)"

    assert events_of_type(session.id, "approval_requested") == []
    assert calls() == []

    assert_received {:mcp_call, _id,
                     %{server: "sales", tool: "orders", verdict: "refused"} = record}

    refute inspect(record) =~ "secret"
    refute_received {:mcp_call, _id, _call}
  end

  test "both allowed by rules runs unasked in an unattended session", context do
    session =
      run(context, [save()],
        approvals: :deny,
        permissions: rules(%{"allow" => ["mcp(sales.orders)", "write_file(data/**)"]})
      )

    await_state(session.id, [:idle], 10_000)

    assert events_of_type(session.id, "approval_requested") == []
    assert File.exists?(file(context))
  end

  test "unattended, the refusal names both", context do
    session = run(context, [save()], approvals: :deny)
    await_state(session.id, [:idle], 10_000)

    [completed] = results(session)

    assert completed.data["content"] =~
             "nobody is here to approve mcp.sales.orders and write_file"

    refute File.exists?(file(context))
    assert calls() == []
  end

  test "allow for the session covers the tool's later saves and not write_file, and after a restart",
       context do
    session =
      run(context, [
        save(),
        save("data/two.csv"),
        {"write_file", %{"path" => "data/x", "content" => "x"}},
        save("data/three.csv")
      ])

    answer(session, :allow_session)
    write = answer(session, :deny)
    assert write.data["tool"] == "write_file"
    await_state(session.id, [:idle], 10_000)

    assert length(events_of_type(session.id, "approval_requested")) == 2
    assert File.exists?(file(context, "data/two.csv"))
    assert File.exists?(file(context, "data/three.csv"))

    # The gate restarted from the log hands the same standing answer back.
    pid = Troupe.Registry.whereis({:approvals, session.id})
    GenServer.stop(pid)

    eventually(fn ->
      match?(p when is_pid(p) and p != pid, Troupe.Registry.whereis({:approvals, session.id}))
    end)

    request = %{
      call_id: "after-restart",
      tool: @tool,
      args: %{},
      agent_path: ["root"],
      always: false,
      save: %{"path" => "data/four.csv", "asks" => [@tool, "write_file"]}
    }

    assert Approvals.request(session.id, request) == :allow

    plain = %{
      call_id: "after-restart-2",
      tool: "write_file",
      args: %{},
      agent_path: ["root"],
      always: false
    }

    task = Task.async(fn -> Approvals.request(session.id, plain) end)

    eventually(fn ->
      Enum.any?(Approvals.pending(session.id), &(&1.call_id == "after-restart-2"))
    end)

    :ok = Approvals.decide(session.id, "after-restart-2", :deny, nil)
    assert Task.await(task) == :deny
  end

  test "an earlier session allow of the tool does not let it write", context do
    session = run(context, [{@tool, %{}}, save()])

    answer(session, :allow_session)
    second = answer(session, :deny)
    assert second.data["save"]["asks"] == [@tool, "write_file"]
    await_state(session.id, [:idle], 10_000)
    refute File.exists?(file(context))
  end

  test "a save marks the session by the path it writes", context do
    sensitive = %{
      marked_by: Permissions.from(%{"deny" => ["write_file(secret/**)"]}, :sensitive, "records"),
      deny: [],
      profile: "records"
    }

    session =
      run(context, [save("open/a.csv"), save("secret/a.csv")],
        auto_approve: true,
        sensitive: sensitive
      )

    await_state(session.id, [:idle], 10_000)

    [marked] = events_of_type(session.id, "session_marked_sensitive")
    assert marked.data["by"] == "write_file"
    [first, second] = events_of_type(session.id, "tool_call_completed")
    assert first.seq < marked.seq and marked.seq < second.seq
  end

  test "allow always is refused where the call writes a file", context do
    session = run(context, [save()])
    event = await_event(session.id, :approval_requested, 10_000)

    assert {:error, sentence} = Approvals.lasting(session.id, event.data["call_id"])

    assert sentence ==
             "this call also writes a file, which a rule for mcp.sales.orders does not allow; " <>
               "allow it once or for this session"

    assert [_waiting] = Approvals.pending(session.id)
  end
end
