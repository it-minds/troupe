defmodule Troupe.Gateway.DaemonTest do
  @moduledoc """
  The daemon end to end, driven through the protocol client.

  Everything here goes over a real socket with real JSON-RPC framing. That is the
  point: these exercise exactly the surface a third-party client sees, so a change
  that would break a Python client breaks these first.
  """

  use ExUnit.Case, async: false

  import Troupe.Eventually

  alias Troupe.Gateway.{Daemon, Session}
  alias Troupe.Protocol.{Client, Endpoint, Error, Event}
  alias Troupe.Session.Log

  # A session id of the right shape that no session has. Any other shape is refused as
  # malformed before the daemon looks for it (`session_ids_test.exs`).
  @unknown "20000101T000000-nobody"

  setup do
    base = Path.join(System.tmp_dir!(), "troupe-daemon-#{System.unique_integer([:positive])}")
    workspace = Path.join(base, "workspace")
    state_dir = Path.join(base, "state")
    File.mkdir_p!(workspace)
    File.mkdir_p!(state_dir)

    # The daemon is one per user and its index scans the whole state directory, so a
    # test gets a state directory of its own rather than the developer's real one.
    previous = System.get_env("TROUPE_STATE_HOME")
    System.put_env("TROUPE_STATE_HOME", state_dir)

    endpoint = %Endpoint{kind: :unix, path: Path.join(base, "daemon.sock")}
    start_supervised!({Daemon, endpoint: endpoint, idle_shutdown_ms: :timer.hours(1)})

    on_exit(fn ->
      if previous, do: System.put_env("TROUPE_STATE_HOME", previous), else: System.delete_env("TROUPE_STATE_HOME")

      File.rm_rf!(base)
    end)

    %{base: base, workspace: workspace, state_dir: state_dir, endpoint: endpoint}
  end

  defp connect(context, opts \\ []) do
    {address, port} = Endpoint.connect_args(context.endpoint)

    {:ok, client} =
      Client.connect(
        [address: address, port: port, client_info: %{"name" => "test", "version" => "1"}] ++ opts
      )

    client
  end

  defp start_session(context, steps, opts \\ []) do
    fake =
      start_supervised!(
        {Troupe.LLM.Fake, [steps: steps] ++ opts},
        id: {Troupe.LLM.Fake, System.unique_integer([:positive])}
      )

    {:ok, session} =
      Troupe.start_session(
        workspace: context.workspace,
        fake: fake,
        config_overrides: [
          provider: "fake",
          auto_approve: true,
          model: "fake",
          state_dir: context.state_dir
        ]
      )

    on_exit(fn -> Troupe.stop_session(session.id) end)
    %{session: session, fake: fake}
  end

  describe "handshake" do
    test "initialize negotiates a version and reports the principal and scopes", context do
      client = connect(context)
      info = Client.info(client)

      assert info.protocol_version == "1"
      assert info.server_info["name"] == "troupe-daemon"
      assert is_binary(info.server_info["instance_id"])
      assert info.principal["kind"] == "user"
      assert Enum.sort(info.scopes) == [:admin, :control, :observe]
    end

    test "private_sessions is false until the daemon can name a person", context do
      # Unlinked. The daemon knows an operating-system user and calls them
      # `local:<username>`, which means nothing to a plane or to another device — so a
      # client that offered the checkbox here would be offering a session that silently
      # stayed local.
      client = connect(context)
      assert Client.info(client).capabilities["private_sessions"] == false
      Client.close(client)

      {:ok, _identity} =
        Troupe.Identity.link(
          %{subject: "idp|ada", display_name: "Ada", plane_url: "https://plane.example"},
          context.state_dir
        )

      linked = connect(context)
      info = Client.info(linked)

      assert info.principal["subject"] == "idp|ada"
      assert info.capabilities["private_sessions"] == true
      Client.close(linked)
    end

    # Issue #365. A daemon seals a private session through its plane — the plane signs
    # every object's URL — and holds no object-store configuration of its own, as an
    # installed one does not. Somewhere to seal to is the plane the link names.
    test "private_sessions is true for a daemon linked at a plane, with no object store of its own",
         context do
      store = Application.get_env(:troupe_protocol, :object_store)
      Application.delete_env(:troupe_protocol, :object_store)
      on_exit(fn -> Application.put_env(:troupe_protocol, :object_store, store) end)

      {:ok, _identity} =
        Troupe.Identity.link(%{subject: "idp|ada", display_name: "Ada"}, context.state_dir)

      nowhere = connect(context)
      assert Client.info(nowhere).capabilities["private_sessions"] == false
      Client.close(nowhere)

      {:ok, _identity} =
        Troupe.Identity.link(
          %{subject: "idp|ada", display_name: "Ada", plane_url: "https://plane.example"},
          context.state_dir
        )

      linked = connect(context)
      assert Client.info(linked).capabilities["private_sessions"] == true
      Client.close(linked)
    end

    test "a version the server cannot speak is refused, with what it can", context do
      {address, port} = Endpoint.connect_args(context.endpoint)

      assert {:error, %Error{message: "unsupported_version", data: data}} =
               raw_initialize(address, port, %{"protocol_version" => "99"})

      assert data["supported"] == ["1"]
    end

    test "a command before initialize is refused", context do
      assert %{"error" => %{"message" => "not_initialized"}} =
               raw_line(context, %{
                 "jsonrpc" => "2.0",
                 "id" => 1,
                 "method" => "session.list",
                 "params" => %{}
               })
    end

    test "malformed JSON gets a parse error rather than a dropped connection", context do
      {address, port} = Endpoint.connect_args(context.endpoint)
      {:ok, socket} = :gen_tcp.connect(address, port, [:binary, active: false, packet: :raw])

      :ok = :gen_tcp.send(socket, "{not json\n")
      assert {:ok, line} = :gen_tcp.recv(socket, 0, 5_000)
      assert %{"error" => %{"message" => "parse_error"}} = Jason.decode!(String.trim(line))
      :gen_tcp.close(socket)
    end
  end

  describe "agents.list" do
    test "offers the primaries a session in the workspace could run, with their source", context do
      client = connect(context)

      File.mkdir_p!(Path.join(context.workspace, ".troupe/agents"))

      File.write!(Path.join(context.workspace, ".troupe/agents/reviewer.md"), """
      ---
      description: Reads a change and says what is wrong with it.
      mode: primary
      ---
      You review code.
      """)

      {:ok, %{"agents" => agents}} = Client.call(client, "agents.list", %{"workspace" => context.workspace})
      by_name = Map.new(agents, &{&1["name"], &1})

      assert by_name["build"]["source"] == "builtin"
      assert by_name["reviewer"]["source"] == "project"
      assert by_name["reviewer"]["description"] =~ "Reads a change"
      # Subagents are not offered: `explore` is a built-in nobody creates a session on.
      refute Map.has_key?(by_name, "explore")

      assert {:error, %Error{}} = Client.call(client, "agents.list", %{})
    end
  end

  describe "commands" do
    test "an unknown method is reported, not fatal", context do
      client = connect(context)

      assert {:error, %Error{message: "method_not_found"}} = Client.call(client, "nope.nope")
      # The connection survives: a client probing for a capability must not lose it.
      assert {:ok, _} = Client.call(client, "session.list")
    end

    # The daemon's index is the VM's, and remembers the state directory of every session it
    # saw: a session an earlier test left dormant is listed beside this test's own, in no
    # particular order. So these find their own session by its id.
    test "session.list lists a session once it runs", context do
      leave_a_session(context)
      client = connect(context)
      %{session: session} = start_session(context, [{:text, "hi"}])

      assert {:ok, %{"sessions" => sessions}} = Client.call(client, "session.list")
      assert [listed] = Enum.filter(sessions, &(&1["id"] == session.id))
      assert listed["state"] == "active"
    end

    @tag :capture_log
    test "session.list says how a root that kept crashing failed its last turn", context do
      leave_a_session(context)
      %{session: session} = start_session(context, [{:text, "hi"}])
      sid = session.id
      Troupe.subscribe(sid)
      Troupe.send_input(sid, "hi")
      assert_receive {:troupe_event, ^sid, %Event{type: "turn_ended"}}, 5_000

      # Every start from here replays tool results that are not a list, and raises, until
      # the root's Node gives up and the session stops on it (Decision 727).
      down = Process.monitor(Troupe.Registry.whereis({:session, sid}))
      Log.append(sid, ["root"], :tool_results, %{"results" => "not a list"})
      Process.exit(Troupe.Registry.agent_pid(sid, ["root"]), :kill)
      assert_receive {:DOWN, ^down, :process, _pid, _reason}, 5_000

      client = connect(context)

      listed =
        eventually(fn ->
          {:ok, %{"sessions" => sessions}} = Client.call(client, "session.list")
          listed = Enum.find(sessions, &(&1["id"] == sid))
          listed && listed["state"] == "dormant" && listed
        end)

      assert %{"reason" => "agent_failed", "detail" => detail} = listed["failed"]
      assert detail =~ "Protocol.UndefinedError"
    end

    # Woken by input, the root fails its very first start, inside the session's own
    # start. Its Node never gets to start it again, so that start is its last. Its log said
    # why when the session went down, and is not made to say it again; the answer offers
    # the wake past what the root cannot read, and `session.repair` is that wake.
    @tag :capture_log
    test "input.send to a session whose root cannot start again answers why, as its log does",
         context do
      %{session: session} = start_session(context, [{:text, "hi"}])
      sid = session.id
      Troupe.subscribe(sid)
      Troupe.send_input(sid, "hi")
      assert_receive {:troupe_event, ^sid, %Event{type: "turn_ended"}}, 5_000

      down = Process.monitor(Troupe.Registry.whereis({:session, sid}))
      {:ok, poison} = Log.append(sid, ["root"], :tool_results, %{"results" => "not a list"})
      Process.exit(Troupe.Registry.agent_pid(sid, ["root"]), :kill)
      assert_receive {:DOWN, ^down, :process, _pid, _reason}, 5_000

      client = connect(context)

      eventually(fn ->
        {:ok, %{"sessions" => listed}} = Client.call(client, "session.list")
        Enum.any?(listed, &(&1["id"] == sid and &1["state"] == "dormant"))
      end)

      # What the session is woken with, read from the files as a client's wake reads them.
      File.mkdir_p!(Path.join(context.workspace, ".troupe"))

      File.write!(
        Path.join(context.workspace, ".troupe/config.yaml"),
        "version: 1\nprovider: fake\nmodel: fake\nauto_approve: true\n"
      )

      failed = fn ->
        sid
        |> Troupe.replay_from(0)
        |> Enum.filter(&(&1.type == "turn_ended" and &1.data["reason"] == "agent_failed"))
      end

      before = length(failed.())

      assert {:error,
              %Error{message: "unavailable", data: %{"reason" => reason, "repairable" => true}}} =
               Client.call(client, "input.send", %{"session_id" => sid, "text" => "again"})

      refute reason =~ "failed_to_start_child"
      assert reason =~ "Protocol.UndefinedError"

      # Its log already said it, in the answer's words, and says it once.
      assert [_ | _] = ended = failed.()
      assert length(ended) == before
      assert List.last(ended).data["detail"] == reason

      assert {:ok, %{"woken" => true, "skipped" => [^poison]}} =
               Client.call(client, "session.repair", %{"session_id" => sid, "command_id" => "c-1"})

      on_exit(fn -> Troupe.stop_session(sid) end)

      assert {:ok, %{"sessions" => listed}} = Client.call(client, "session.list")
      assert %{"state" => "active"} = Enum.find(listed, &(&1["id"] == sid))
    end

    test "session.get reports the head sequence", context do
      %{session: session} = start_session(context, [{:text, "hi"}])
      client = connect(context)

      assert {:ok, result} = Client.call(client, "session.get", %{"session_id" => session.id})
      assert result["id"] == session.id
      assert is_integer(result["head_seq"])
    end

    test "a missing session is not_found, with the id echoed back", context do
      client = connect(context)

      assert {:error, %Error{message: "not_found", data: data}} =
               Client.call(client, "session.get", %{"session_id" => @unknown})

      assert data["kind"] == "session"
      assert data["id"] == @unknown
    end

    test "a missing parameter names the field", context do
      client = connect(context)

      assert {:error, %Error{message: "invalid_params", data: %{"missing" => "session_id"}}} =
               Client.call(client, "session.get", %{})
    end
  end

  describe "subscriptions" do
    test "replays from seq 0 then follows live, with no gap and no duplicate", context do
      %{session: session} = start_session(context, [{:text, "the answer"}, {:text, "again"}])

      Troupe.send_input(session.id, "first")
      await_idle(session.id)

      client = connect(context)

      assert {:ok, %{"head_seq" => head, "subscription_id" => sub}} =
               Client.subscribe(client, "session:#{session.id}", from_seq: 0)

      assert is_binary(sub)
      assert head > 0

      replayed = collect_events(head)
      assert Enum.map(replayed, & &1.seq) == Enum.to_list(1..head)

      Troupe.send_input(session.id, "second")

      live =
        collect_until(fn event ->
          event.type == "agent_state" and event.data["state"] == "idle"
        end)

      seqs = live |> Enum.reject(&(&1.seq == nil)) |> Enum.map(& &1.seq)

      assert seqs == Enum.sort(seqs), "durable events arrived out of order"
      assert seqs == Enum.uniq(seqs), "a durable event was delivered twice"
      assert List.first(seqs) == head + 1, "the live stream did not continue from the head"
    end

    test "from_seq skips what the client already has", context do
      %{session: session} = start_session(context, [{:text, "hi"}])
      Troupe.send_input(session.id, "hello")
      await_idle(session.id)

      client = connect(context)
      {:ok, %{"head_seq" => head}} = Client.subscribe(client, "session:#{session.id}", from_seq: 2)

      replayed = collect_events(head - 2)
      assert Enum.map(replayed, & &1.seq) == Enum.to_list(3..head)
    end

    test "the durable log and the replay agree exactly, and the chain verifies", context do
      %{session: session} = start_session(context, [{:text, "hi"}])
      Troupe.send_input(session.id, "hello")
      await_idle(session.id)

      client = connect(context)
      {:ok, %{"head_seq" => head}} = Client.subscribe(client, "session:#{session.id}", from_seq: 0)
      replayed = collect_events(head)

      log = Troupe.events(session.id)
      assert Enum.map(replayed, & &1.seq) == Enum.map(log, & &1.seq)
      assert Enum.map(replayed, & &1.type) == Enum.map(log, & &1.type)
      assert Event.verify(replayed) == :ok
    end

    test "summary carries lifecycle but never the model's words", context do
      %{session: session} = start_session(context, [{:text, "a secret answer"}])
      client = connect(context)

      {:ok, _} = Client.subscribe(client, "session:#{session.id}", level: :summary)
      Troupe.send_input(session.id, "go")

      events = collect_for(700)
      types = events |> Enum.map(& &1.type) |> Enum.uniq()

      refute "llm_response" in types
      refute "llm_delta" in types

      assert Enum.all?(events, fn event ->
               event.type in Session.lifecycle_types() or event.type == "summary_diff" or
                 event.type == "agent_state"
             end)
    end

    test "unsubscribe stops delivery", context do
      %{session: session} = start_session(context, [{:text, "hi"}, {:text, "hi"}])
      client = connect(context)

      {:ok, %{"subscription_id" => sub}} = Client.subscribe(client, "session:#{session.id}")
      Troupe.send_input(session.id, "one")
      assert collect_for(500) != []

      {:ok, _} = Client.unsubscribe(client, sub)
      flush()

      Troupe.send_input(session.id, "two")
      assert collect_for(500) == []
    end

    test "subscribing to an unknown session is not_found", context do
      client = connect(context)
      assert {:error, %Error{message: "not_found"}} = Client.subscribe(client, "session:" <> @unknown)
    end

    test "a malformed topic names the field", context do
      client = connect(context)

      assert {:error, %Error{message: "invalid_params", data: %{"field" => "topic"}}} =
               Client.subscribe(client, "nonsense")
    end
  end

  describe "idempotency" do
    test "the same command_id twice produces exactly one effect", context do
      %{session: session} = start_session(context, [{:text, "one"}, {:text, "two"}])
      client = connect(context)

      command_id = Client.command_id()
      params = %{"command_id" => command_id, "session_id" => session.id, "text" => "do it"}

      assert {:ok, first} = Client.call(client, "input.send", params)
      assert {:ok, second} = Client.call(client, "input.send", params)
      assert first["accepted"] == true
      assert second["accepted"] == true

      await_idle(session.id)

      inputs = Enum.filter(Troupe.events(session.id), &(&1.type == "user_input"))
      assert length(inputs) == 1
    end

    test "a replayed command is honoured across connections", context do
      %{session: session} = start_session(context, [{:text, "one"}, {:text, "two"}])

      command_id = Client.command_id()
      params = %{"command_id" => command_id, "session_id" => session.id, "text" => "do it"}

      client = connect(context)
      assert {:ok, _} = Client.call(client, "input.send", params)
      Client.close(client)

      # A client that reconnects and retries what it was unsure about must not send
      # the input a second time.
      other = connect(context)
      assert {:ok, _} = Client.call(other, "input.send", params)

      await_idle(session.id)
      assert length(Enum.filter(Troupe.events(session.id), &(&1.type == "user_input"))) == 1
    end
  end

  describe "input and steering" do
    test "input.send acknowledges, and the effect arrives as events", context do
      %{session: session} = start_session(context, [{:text, "the answer is 42"}])
      client = connect(context)

      {:ok, _} = Client.subscribe(client, "session:#{session.id}")

      assert {:ok, %{"accepted" => true}} =
               Client.call(client, "input.send", %{
                 "command_id" => Client.command_id(),
                 "session_id" => session.id,
                 "text" => "what is the answer?"
               })

      events = collect_until(fn e -> e.type == "llm_response" end)
      input = Enum.find(events, &(&1.type == "user_input"))

      assert input.data["text"] == "what is the answer?"
      # Who sent it is recorded, which is what makes a shared session legible.
      assert input.actor.kind == :user
      assert input.actor.subject =~ "local:"
    end

    test "turn.cancel and profile.switch are accepted", context do
      %{session: session} = start_session(context, [{:text, "hi"}])
      client = connect(context)

      assert {:ok, %{"accepted" => true}} =
               Client.call(client, "turn.cancel", %{
                 "command_id" => Client.command_id(),
                 "session_id" => session.id
               })

      assert {:ok, %{"accepted" => true}} =
               Client.call(client, "profile.switch", %{
                 "command_id" => Client.command_id(),
                 "session_id" => session.id,
                 "profile" => "plan"
               })
    end

    # Decision 850: a delegation's answer carries the edited brief, another agent, or a word
    # back, and one the gate cannot take is refused with why while the request waits.
    test "a delegation's answer carries the brief as edited, and a wrong one says why", context do
      fake =
        start_supervised!(
          {Troupe.LLM.Fake,
           routes: %{
             "root" => [
               {:tools,
                [
                  {"delegate",
                   %{
                     "agent" => "general",
                     "goal" => "Write notes.md",
                     "context" => "none",
                     "constraints" => "none",
                     "deliverable" => "a summary",
                     "do_not" => "none"
                   }}
                ]},
               {:text, "root done"}
             ],
             "general" => [
               {:tools,
                [
                  {"finish",
                   %{
                     "summary" => "wrote it",
                     "ran" => "none",
                     "passed" => "none",
                     "unverified" => "none",
                     "needs" => "none"
                   }}
                ]}
             ]
           }},
          id: {Troupe.LLM.Fake, System.unique_integer([:positive])}
        )

      {:ok, session} =
        Troupe.start_session(
          workspace: context.workspace,
          fake: fake,
          config_overrides: [
            provider: "fake",
            auto_approve: true,
            model: "fake",
            state_dir: context.state_dir,
            delegation_ask: ["general"]
          ]
        )

      on_exit(fn -> Troupe.stop_session(session.id) end)
      client = connect(context)
      {:ok, _} = Client.subscribe(client, "session:#{session.id}")

      {:ok, _} =
        Client.call(client, "input.send", %{
          "command_id" => Client.command_id(),
          "session_id" => session.id,
          "text" => "delegate it"
        })

      [asked | _] =
        fn e -> e.type == "approval_requested" end
        |> collect_until()
        |> Enum.filter(&(&1.type == "approval_requested"))

      assert asked.data["delegation"]["agent"] == "general"

      respond =
        &Map.merge(
          %{
            "command_id" => Client.command_id(),
            "session_id" => session.id,
            "call_id" => asked.data["call_id"]
          },
          &1
        )

      assert {:error, %Error{message: "invalid_params", data: %{"reason" => reason}}} =
               Client.call(
                 client,
                 "approval.respond",
                 respond.(%{"decision" => "allow", "brief" => %{"goal" => ""}})
               )

      assert reason =~ "the brief has no goal"

      assert {:ok, %{"accepted" => true}} =
               Client.call(
                 client,
                 "approval.respond",
                 respond.(%{
                   "decision" => "allow",
                   "brief" => %{"constraints" => "notes.md only"},
                   "reason" => nil
                 })
               )

      started =
        fn e -> e.type == "delegation_started" end
        |> collect_until()
        |> Enum.find(&(&1.type == "delegation_started"))

      assert started.data["brief"]["constraints"] == "notes.md only"
    end

    test "an unknown approval decision names the field", context do
      %{session: session} = start_session(context, [{:text, "hi"}])
      client = connect(context)

      assert {:error, %Error{message: "invalid_params", data: %{"field" => "decision"}}} =
               Client.call(client, "approval.respond", %{
                 "command_id" => Client.command_id(),
                 "session_id" => session.id,
                 "call_id" => "call_1",
                 "decision" => "maybe"
               })
    end
  end

  describe "session.compact" do
    test "is acknowledged, and its effect is a manual compacted carrying the command id",
         context do
      steps = Enum.map(1..4, &{:text, "answer #{&1}"}) ++ [{:text, "what happened so far"}]
      %{session: session} = start_session(context, steps)
      client = connect(context)
      {:ok, _} = Client.subscribe(client, "session:#{session.id}")

      for n <- 1..4 do
        {:ok, _} =
          Client.call(client, "input.send", %{"session_id" => session.id, "text" => "turn #{n}"})

        collect_until(&(&1.type == "turn_ended"))
      end

      command_id = Client.command_id()

      assert {:ok, %{"accepted" => true}} =
               Client.call(client, "session.compact", %{
                 "command_id" => command_id,
                 "session_id" => session.id
               })

      compacted = collect_until(&(&1.type == "compacted")) |> List.last()
      assert compacted.type == "compacted"
      assert compacted.data["reason"] == "manual"
      assert compacted.data["command_id"] == command_id
      assert compacted.data["summary"] == "what happened so far"
      assert compacted.actor.subject =~ "local:"
    end

    test "is refused while there is too little to compact, and while a turn runs", context do
      %{session: session} =
        start_session(context, [{:text, "hi"}, {:delay, 1_000, {:text, "slow"}}])

      client = connect(context)
      {:ok, _} = Client.subscribe(client, "session:#{session.id}")
      params = fn -> %{"command_id" => Client.command_id(), "session_id" => session.id} end

      {:ok, _} = Client.call(client, "input.send", %{"session_id" => session.id, "text" => "hi"})
      collect_until(&(&1.type == "turn_ended"))

      assert {:error, %Error{message: "conflict", data: %{"reason" => too_little}}} =
               Client.call(client, "session.compact", params.())

      assert too_little =~ "there is too little to compact yet"

      {:ok, _} =
        Client.call(client, "input.send", %{"session_id" => session.id, "text" => "slowly"})

      collect_until(&(&1.type == "agent_state" and &1.data["state"] == "thinking"))

      assert {:error, %Error{message: "conflict", data: %{"reason" => busy}}} =
               Client.call(client, "session.compact", params.())

      assert busy =~ "the agent is in the middle of a turn"
      await_idle(session.id)
      refute Enum.any?(Troupe.events(session.id), &(&1.type == "compacted"))
    end
  end

  describe "the session's goal" do
    test "set is acknowledged, its effect is a goal_set carrying the command id, and get and clear follow",
         context do
      %{session: session} = start_session(context, [{:text, "hi"}])
      client = connect(context)
      {:ok, _} = Client.subscribe(client, "session:#{session.id}")

      assert {:ok, %{"goal" => nil}} = goal(client, session.id)

      command_id = Client.command_id()

      assert {:ok, %{"accepted" => true}} =
               Client.call(client, "session.goal.set", %{
                 "command_id" => command_id,
                 "session_id" => session.id,
                 "text" => "  the release notes build on Windows \n"
               })

      # Trimmed, and written by the root agent under whoever set it.
      set = collect_until(&(&1.type == "goal_set")) |> List.last()
      assert set.type == "goal_set"
      assert set.data == %{"text" => "the release notes build on Windows", "command_id" => command_id}
      assert set.agent == ["root"]
      assert set.actor.subject =~ "local:"

      assert {:ok, %{"goal" => "the release notes build on Windows"} = answer} = goal(client, session.id)
      assert answer["set_by"] =~ "local:"
      assert is_binary(answer["set_at"])

      assert {:ok, %{"accepted" => true}} =
               Client.call(client, "session.goal.clear", %{
                 "command_id" => Client.command_id(),
                 "session_id" => session.id
               })

      assert collect_until(&(&1.type == "goal_cleared")) |> List.last() |> Map.get(:type) ==
               "goal_cleared"

      assert {:ok, %{"goal" => nil}} = goal(client, session.id)
    end

    test "a blank goal names the field, and an unknown session is not_found", context do
      %{session: session} = start_session(context, [{:text, "hi"}])
      client = connect(context)

      assert {:error, %Error{message: "invalid_params", data: %{"field" => "text"}}} =
               Client.call(client, "session.goal.set", %{
                 "command_id" => Client.command_id(),
                 "session_id" => session.id,
                 "text" => "   "
               })

      assert {:error, %Error{message: "not_found"}} = goal(client, @unknown)
    end

    test "a dormant session's goal is read from its log without waking it", context do
      %{session: session} = start_session(context, [{:text, "hi"}])
      client = connect(context)
      {:ok, _} = Client.subscribe(client, "session:#{session.id}")

      {:ok, _} =
        Client.call(client, "session.goal.set", %{
          "command_id" => Client.command_id(),
          "session_id" => session.id,
          "text" => "keep going"
        })

      collect_until(&(&1.type == "goal_set"))
      :ok = Troupe.stop_session(session.id)

      assert {:ok, %{"goal" => "keep going"}} = goal(client, session.id)
      assert Troupe.snapshot(session.id) == {:error, :no_agent}
    end
  end

  describe "the session's effort" do
    test "set, its event and get round trip, and a dormant session is read without waking", context do
      %{session: session} = start_session(context, [{:text, "hi"}])
      client = connect(context)
      {:ok, _} = Client.subscribe(client, "session:#{session.id}")

      assert {:ok, %{"model" => "fake", "effort" => %{"chosen" => nil}}} = effort(client, session.id)

      command_id = Client.command_id()

      assert {:ok, %{"accepted" => true}} =
               Client.call(client, "session.effort.set", %{
                 "command_id" => command_id,
                 "session_id" => session.id,
                 "effort" => "high"
               })

      changed = collect_until(&(&1.type == "session_effort_changed")) |> List.last()
      assert changed.data == %{"effort" => "high", "command_id" => command_id}
      assert changed.agent == ["root"]

      assert {:ok, %{"effort" => %{"chosen" => "high", "value" => "high", "source" => "session"}}} =
               effort(client, session.id)

      :ok = Troupe.stop_session(session.id)
      assert {:ok, %{"model" => nil, "effort" => %{"chosen" => "high"}}} = effort(client, session.id)
      assert Troupe.snapshot(session.id) == {:error, :no_agent}
    end

    test "neither key is invalid_params, and above the ceiling is a conflict with the sentence", context do
      %{session: session} = start_session(context, [{:text, "hi"}])
      client = connect(context)

      set = fn extra ->
        Client.call(
          client,
          "session.effort.set",
          Map.merge(%{"command_id" => Client.command_id(), "session_id" => session.id}, extra)
        )
      end

      assert {:error, %Error{message: "invalid_params"}} = set.(%{})
      assert {:error, %Error{message: "invalid_params", data: %{"field" => "temperature"}}} =
               set.(%{"temperature" => "warm"})

      assert {:error, %Error{message: "conflict", data: %{"reason" => "The reasoning effort is one of " <> _}}} =
               set.(%{"effort" => "turbo"})

      assert {:error, %Error{message: "not_found"}} = effort(client, @unknown)
    end

    test "observe may read it and may not set it", context do
      %{session: session} = start_session(context, [{:text, "hi"}])
      observe = %Troupe.Gateway.Dispatch.Context{principal: %{}, scopes: [:observe], connection: self()}

      assert {:ok, %{"effort" => _}} =
               Troupe.Gateway.Dispatch.call("session.effort.get", %{"session_id" => session.id}, observe)

      assert {:error, %Error{message: "forbidden", data: %{required_scope: "control"}}} =
               Troupe.Gateway.Dispatch.call(
                 "session.effort.set",
                 %{"command_id" => Client.command_id(), "session_id" => session.id, "effort" => "low"},
                 observe
               )
    end
  end

  describe "a loop towards the goal" do
    test "without a goal it is refused with where to go instead, and nothing runs", context do
      %{session: session} = start_session(context, [{:text, "hi"}])
      client = connect(context)

      assert {:error, %Error{message: "conflict", data: %{"needs" => "goal"} = data}} =
               start_loop(client, session.id)

      assert data["reason"] =~ "session.goal.set"
      assert {:ok, %{"loop" => nil}} = loop(client, session.id)

      assert {:error, %Error{message: "invalid_params", data: %{"field" => "max_iterations"}}} =
               start_loop(client, session.id, %{"max_iterations" => 0})
    end

    test "start is acknowledged with the loop and its cap, and its effects are loop events carrying the command id",
         context do
      %{session: session} = start_session(context, [{:text, "one"}, {:text, "two"}])
      client = connect(context)
      {:ok, _} = Client.subscribe(client, "session:#{session.id}")
      set_goal(client, session.id, "the notes build")
      collect_until(&(&1.type == "goal_set"))

      command_id = Client.command_id()

      assert {:ok, %{"accepted" => true, "loop_id" => "loop-1", "max_iterations" => 2}} =
               Client.call(client, "session.loop.start", %{
                 "command_id" => command_id,
                 "session_id" => session.id,
                 "max_iterations" => 2
               })

      events = collect_until(&(&1.type == "loop_stopped"))
      loop_events = Enum.filter(events, &String.starts_with?(&1.type, "loop_"))

      assert [%{type: "loop_started", data: started} | _] = loop_events
      assert started["command_id"] == command_id
      assert started["goal"] == "the notes build"
      assert List.last(loop_events).data["reason"] == "max_iterations"
      assert Enum.count(loop_events, &(&1.type == "loop_iteration_started")) == 2

      assert {:ok, %{"loop" => %{"loop_id" => "loop-1", "state" => "stopped", "iteration" => 2} = answer}} =
               loop(client, session.id)

      assert answer["reason"] == "max_iterations"
      assert answer["started_by"] =~ "local:"
    end

    test "any client can stop it mid-iteration", context do
      %{session: session} = start_session(context, [{:tools, [{"todo_read", %{}}]}], delay_ms: 300)
      starter = connect(context)
      stopper = connect(context)
      {:ok, _} = Client.subscribe(starter, "session:#{session.id}")
      set_goal(starter, session.id, "keep going")
      collect_until(&(&1.type == "goal_set"))

      {:ok, %{"accepted" => true}} = start_loop(starter, session.id)
      collect_until(&(&1.type == "llm_request"))

      command_id = Client.command_id()

      assert {:ok, %{"accepted" => true}} =
               Client.call(stopper, "session.loop.stop", %{"command_id" => command_id, "session_id" => session.id})

      events = collect_until(&(&1.type == "cancelled"))
      stopped = Enum.find(events, &(&1.type == "loop_stopped"))
      assert stopped.data["reason"] == "requested"
      assert stopped.data["command_id"] == command_id
      assert {:ok, %{"loop" => %{"state" => "stopped", "reason" => "requested"}}} = loop(starter, session.id)
    end

    test "a dormant session's loop reads as interrupted without waking it, and activating it records that",
         context do
      %{session: session} = start_session(context, [{:text, "slow"}], delay_ms: 300)
      client = connect(context)
      {:ok, _} = Client.subscribe(client, "session:#{session.id}")
      set_goal(client, session.id, "keep going")
      collect_until(&(&1.type == "goal_set"))
      {:ok, _} = start_loop(client, session.id)
      collect_until(&(&1.type == "llm_request"))

      :ok = Troupe.stop_session(session.id)

      assert {:ok, %{"loop" => %{"state" => "stopped", "reason" => "interrupted"}}} = loop(client, session.id)
      assert Troupe.snapshot(session.id) == {:error, :no_agent}

      # Nothing is running to stop, and asking wakes nothing.
      assert {:ok, %{"accepted" => true}} =
               Client.call(client, "session.loop.stop", %{
                 "command_id" => Client.command_id(),
                 "session_id" => session.id
               })

      assert Troupe.snapshot(session.id) == {:error, :no_agent}
      refute Enum.any?(Troupe.events(session.id), &(&1.type == "loop_stopped"))

      # Starting a new loop activates the session, which first records how the old one ended.
      assert {:ok, %{"loop_id" => "loop-2"}} = start_loop(client, session.id, %{"max_iterations" => 1})

      assert [%{data: %{"loop_id" => "loop-1", "reason" => "interrupted"}} | _] =
               session.id |> Troupe.events() |> Enum.filter(&(&1.type == "loop_stopped"))
    end
  end

  # -- helpers ----------------------------------------------------------------

  defp goal(client, session_id), do: Client.call(client, "session.goal.get", %{"session_id" => session_id})
  defp effort(client, session_id), do: Client.call(client, "session.effort.get", %{"session_id" => session_id})
  defp loop(client, session_id), do: Client.call(client, "session.loop.get", %{"session_id" => session_id})

  defp set_goal(client, session_id, text) do
    {:ok, _} =
      Client.call(client, "session.goal.set", %{
        "command_id" => Client.command_id(),
        "session_id" => session_id,
        "text" => text
      })
  end

  defp start_loop(client, session_id, params \\ %{}) do
    Client.call(
      client,
      "session.loop.start",
      Map.merge(%{"command_id" => Client.command_id(), "session_id" => session_id}, params)
    )
  end

  defp raw_initialize(address, port, params) do
    {:ok, socket} = :gen_tcp.connect(address, port, [:binary, active: false, packet: :raw])

    request =
      Jason.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "initialize",
        "params" => Map.merge(%{"client_info" => %{}, "capabilities" => %{}}, params)
      })

    :ok = :gen_tcp.send(socket, [request, "\n"])
    {:ok, line} = :gen_tcp.recv(socket, 0, 5_000)
    :gen_tcp.close(socket)

    case Jason.decode!(String.trim(line)) do
      %{"error" => error} -> {:error, Error.from_json(error)}
      %{"result" => result} -> {:ok, result}
    end
  end

  defp raw_line(context, message) do
    {address, port} = Endpoint.connect_args(context.endpoint)
    {:ok, socket} = :gen_tcp.connect(address, port, [:binary, active: false, packet: :raw])
    :ok = :gen_tcp.send(socket, [Jason.encode!(message), "\n"])
    {:ok, line} = :gen_tcp.recv(socket, 0, 5_000)
    :gen_tcp.close(socket)
    Jason.decode!(String.trim(line))
  end

  defp collect_events(count, acc \\ [])
  defp collect_events(0, acc), do: Enum.reverse(acc)

  defp collect_events(count, acc) do
    receive do
      {:troupe_event, _topic, _id, %Event{seq: nil}} -> collect_events(count, acc)
      {:troupe_event, _topic, _id, event} -> collect_events(count - 1, [event | acc])
    after
      5_000 -> raise "timed out with #{count} events still expected"
    end
  end

  defp collect_until(predicate, acc \\ []) do
    receive do
      {:troupe_event, _topic, _id, event} ->
        acc = [event | acc]
        if predicate.(event), do: Enum.reverse(acc), else: collect_until(predicate, acc)
    after
      8_000 -> Enum.reverse(acc)
    end
  end

  defp collect_for(ms, acc \\ []) do
    receive do
      {:troupe_event, _topic, _id, event} -> collect_for(ms, [event | acc])
    after
      ms -> Enum.reverse(acc)
    end
  end

  defp flush do
    receive do
      _ -> flush()
    after
      0 -> :ok
    end
  end

  # What `fun` answers once it answers something, for what the daemon notices in its own
  # time: a session that went down is listed from its log once the index has heard.
  # A session of another workspace and state directory, stopped and so dormant, as one an
  # earlier test in the VM leaves.
  defp leave_a_session(context) do
    other = Path.join(context.base, "other")
    File.mkdir_p!(Path.join(other, "workspace"))

    elsewhere = %{
      context
      | workspace: Path.join(other, "workspace"),
        state_dir: Path.join(other, "state")
    }

    %{session: session} = start_session(elsewhere, [{:text, "hi"}])

    Troupe.stop_session(session.id)
    session
  end

  defp await_idle(session_id, attempts \\ 200) do
    case Troupe.snapshot(session_id) do
      %{state: state} when state in [:idle, :done] ->
        :ok

      _ when attempts > 0 ->
        Process.sleep(25)
        await_idle(session_id, attempts - 1)

      _ ->
        :ok
    end
  end
end
