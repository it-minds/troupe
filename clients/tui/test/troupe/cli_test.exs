defmodule Troupe.CLITest do
  use ExUnit.Case, async: true

  import Troupe.TestHelpers

  import Troupe.TUIHelpers,
    only: [start_tui: 1, start_tui: 2, user_state: 1, screen_text: 2, type: 2]

  alias Troupe.{CLI, Client}
  alias Troupe.CLI.Runner
  alias Troupe.UI.Headless.Printer

  test "parses the documented command lines" do
    assert {:ok, %{mode: :tui, watch: nil}} = CLI.parse([])
    assert {:ok, %{mode: :tui, watch: true}} = CLI.parse(["--watch"])

    assert {:ok, %{mode: :run, agent: "build", task: "fix it", headless: true}} =
             CLI.parse(["run", "fix it", "--headless"])

    assert {:ok, %{mode: :run, agent: "plan", task: "x", worktree: true, auto_approve: true}} =
             CLI.parse(["run", "plan", "x", "--worktree", "--auto-approve"])

    assert {:ok, %{mode: :run, agent: "build", task: "x", full_send: true}} =
             CLI.parse(["run", "x", "--full-send"])

    assert {:ok, %{mode: :tui, full_send: true}} = CLI.parse(["--full-send"])

    assert {:ok, %{mode: :resume, session_id: "abc"}} = CLI.parse(["resume", "abc"])
    assert {:ok, %{mode: :resume, session_id: nil}} = CLI.parse(["resume"])
    assert {:ok, %{mode: :doctor}} = CLI.parse(["doctor"])
    assert CLI.usage() =~ "troupe doctor"
    assert {:ok, %{mode: :version}} = CLI.parse(["--version"])
    assert {:error, _} = CLI.parse(["--bogus"])
    assert {:error, _} = CLI.parse(["run"])
    # The umbrella's `VERSION`, which the TUI shares with everything it is released with.
    assert CLI.version() == "troupe " <> (File.read!("../../VERSION") |> String.trim())
  end

  # Issue #76, TUI Decision 153: the first run's questions as one screen, at any time.
  test "troupe setup is a command line" do
    assert {:ok, %{mode: :setup, workspace: ws}} = CLI.parse(["setup"])
    assert ws == File.cwd!()
    tmp = Path.expand(System.tmp_dir!())
    assert {:ok, %{mode: :setup, workspace: ^tmp}} = CLI.parse(["setup", "--workspace", tmp])
    assert {:error, _} = CLI.parse(["setup", "now"])
    assert CLI.usage() =~ "troupe setup"
    # Without a terminal it says so and asks line by line, so it is not refused here.
    assert {:ok, %{mode: :setup}} = Runner.needs_terminal(CLI.parse(["setup"]), false)
  end

  # Issue #484, Decision 812: `latest` is the newest session here, not a session called
  # `latest`; `--private` the newest private one; `--headless "message"` one turn on it.
  test "troupe resume takes latest, --private and --headless with a message" do
    assert {:ok, %{mode: :resume, session_id: nil, latest: true}} =
             CLI.parse(["resume", "latest"])

    assert {:ok, %{mode: :resume, session_id: nil, latest: false}} = CLI.parse(["resume"])
    assert {:ok, %{mode: :resume, session_id: "abc", latest: false}} = CLI.parse(["resume", "abc"])

    assert {:ok, %{mode: :resume, session_id: nil, latest: true, private: true}} =
             CLI.parse(["resume", "--private"])

    assert {:ok, %{mode: :resume, session_id: "abc", headless: true, task: "hello"}} =
             CLI.parse(["resume", "abc", "--headless", "hello"])

    assert {:ok, %{mode: :resume, latest: true, headless: true, task: "hi"}} =
             CLI.parse(["resume", "latest", "--headless", "hi"])

    assert {:ok, %{mode: :resume, latest: true, private: true, task: "hi"}} =
             CLI.parse(["resume", "--private", "--headless", "hi"])

    # Headless names its session: a lone word could be either, and is neither.
    assert {:error, "usage: troupe resume " <> _} = CLI.parse(["resume", "abc", "--headless"])
    assert {:error, _} = CLI.parse(["resume", "--headless", "hi"])
    assert {:error, _} = CLI.parse(["resume", "a", "b"])

    # `--resume` is the same command line, the spelling issue #484 asked for.
    assert CLI.parse(["--resume", "latest"]) == CLI.parse(["resume", "latest"])

    assert CLI.parse(["--resume", "abc", "--headless", "x"]) ==
             CLI.parse(["resume", "abc", "--headless", "x"])
  end

  # Issue #378: the VS Code extension runs `troupe --workspace DIR` in a terminal it opens
  # at DIR. The flag is parsed for every mode, and the TUI's session is rooted where it
  # says, not where `troupe` was started; a relative DIR is from the current directory.
  test "--workspace roots the TUI at DIR, wherever troupe runs" do
    ws = Path.expand(tmp_workspace())
    refute File.cwd!() == ws

    assert {:ok, %{mode: :tui, workspace: ^ws} = args} = CLI.parse(["--workspace", ws])

    assert {:ok, %{mode: :tui, mouse: false, workspace: ^ws}} =
             CLI.parse(["--no-mouse", "--workspace", ws])

    assert {:ok, %{mode: :resume, workspace: ^ws}} = CLI.parse(["resume", "--workspace", ws])
    assert {:ok, %{workspace: sub}} = CLI.parse(["--workspace", "sub"])
    assert sub == Path.join(File.cwd!(), "sub")

    # The session as the TUI mode asks for it, and the window the daemon's record roots.
    {sid, _, _} =
      start_session!(
        workspace: args.workspace,
        params: %{config: CLI.session_config(args), private: args.private}
      )

    {pid, _session} = start_tui(sid)
    assert user_state(pid).model.workspace == ws
    assert {:ok, listed} = Client.sessions({:local, ws})
    assert sid in Enum.map(listed, & &1.id)
  end

  # Issue #378: the VS Code extension's "Ask Troupe About This File" runs `troupe --workspace
  # DIR --prompt "@path "`. The TUI opens with the text in its input and the cursor after it,
  # for the question to be typed, and nothing is sent until Enter.
  test "--prompt opens the TUI with TEXT in its input, cursor at the end, nothing sent" do
    ws = Path.expand(tmp_workspace())
    text = ~s(@"docs/my notes.md" )

    assert {:ok, %{mode: :tui, prompt: ^text, workspace: ^ws} = args} =
             CLI.parse(["--workspace", ws, "--prompt", text])

    assert {:ok, %{mode: :tui, prompt: nil}} = CLI.parse([])

    assert {:ok, %{mode: :tui, prompt: "x", mouse: false}} =
             CLI.parse(["--prompt", "x", "--no-mouse"])

    {sid, _, _} =
      start_session!(
        workspace: args.workspace,
        params: %{config: CLI.session_config(args), private: args.private}
      )

    {pid, session} = start_tui(sid, Runner.window_opts(args))
    state = user_state(pid)
    assert {state.focus, state.cmd_text, state.cmd_pos} == {:command, text, String.length(text)}
    assert screen_text(pid, session) =~ ~s(@"docs/my notes.md")

    # Typed after it, as a person would type the question.
    type(pid, "why?")
    assert user_state(pid).cmd_text == text <> "why?"
    refute Enum.any?(Client.events(sid), &(&1.type == :input))
  end

  # The task after `--`, as the extension types it: a task that starts with a dash is the
  # task, not a switch.
  test "a task after -- is the task, whatever it starts with" do
    assert {:ok, %{mode: :run, task: "-v is broken", workspace: ws}} =
             CLI.parse(["run", "--workspace", ".", "--no-mouse", "--", "-v is broken"])

    assert ws == File.cwd!()
  end

  # The config files' `auto_approve`, `watch` and `full_send` apply to a session `troupe`
  # starts unless the command line says otherwise; it used to send all three as false.
  test "a session is asked for only the switches the command line gave" do
    session_config = fn argv ->
      {:ok, args} = CLI.parse(argv)
      CLI.session_config(args)
    end

    assert session_config.([]) == %{}
    assert session_config.(["run", "x", "--headless"]) == %{}
    assert session_config.(["--watch"]) == %{watch: true}
    assert session_config.(["--full-send"]) == %{full_send: true}

    assert session_config.(["run", "x", "--auto-approve", "--no-watch"]) ==
             %{auto_approve: true, watch: false}
  end

  # Issue #365: a private session from the terminal, asked for beside the config as the
  # daemon reads it, and only when the command line says so.
  test "--private asks the daemon for a private session" do
    assert {:ok, %{mode: :tui, private: false}} = CLI.parse([])
    assert {:ok, %{mode: :tui, private: true}} = CLI.parse(["--private"])
    assert CLI.usage() =~ "--private"

    {:ok, args} = CLI.parse(["run", "x", "--private", "--headless"])
    assert %{private: true, config: config} = Runner.run_params(args)
    refute Map.has_key?(config, :private)

    {:ok, args} = CLI.parse(["run", "x"])
    assert %{private: false} = Runner.run_params(args)
  end

  # Root Decision 787, Decision 147: the daemon names a session's model calls by what the
  # connection that created it called itself.
  test "a headless run tells the daemon it is one, and the terminal UI is troupe" do
    {:ok, headless} = CLI.parse(["run", "x", "--headless"])
    {:ok, run} = CLI.parse(["run", "x"])

    assert Runner.client_name(headless) == "troupe-headless"
    assert Runner.client_name(run) == "troupe"
    assert %{"name" => "troupe"} = Troupe.Client.Daemon.Link.client_info()
  end

  test "parses the config command lines" do
    assert {:ok, %{mode: :config}} = CLI.parse(["config"])

    assert {:ok, %{mode: :config_explain, key: nil, json: false}} =
             CLI.parse(["config", "--explain"])

    assert {:ok, %{mode: :config_explain, key: "max_turns"}} =
             CLI.parse(["config", "--explain", "max_turns"])

    assert {:ok, %{mode: :config_explain, key: nil, json: true}} = CLI.parse(["config", "--json"])

    assert {:ok, %{mode: :config_explain, key: "models", json: true}} =
             CLI.parse(["config", "--explain", "models", "--json"])

    assert {:ok, %{mode: :config_validate, path: nil}} = CLI.parse(["config", "validate"])

    assert {:ok, %{mode: :config_validate, path: "a.yaml"}} =
             CLI.parse(["config", "validate", "a.yaml"])

    assert {:ok, %{mode: :config_migrate, path: nil, write: false}} =
             CLI.parse(["config", "migrate"])

    assert {:ok, %{mode: :config_migrate, path: nil, write: true}} =
             CLI.parse(["config", "migrate", "--write"])

    assert {:ok, %{mode: :config_pull}} = CLI.parse(["config", "pull"])
    assert {:ok, %{mode: :config_key}} = CLI.parse(["config", "key"])
    assert CLI.usage() =~ "troupe config --explain"

    assert {:ok, %{mode: :config_trust, path: nil}} = CLI.parse(["config", "trust"])
    assert {:ok, %{mode: :config_trust, path: "../r"}} = CLI.parse(["config", "trust", "../r"])
    assert {:ok, %{mode: :config_trust_list}} = CLI.parse(["config", "trust", "--list"])
    assert {:ok, %{mode: :config_untrust, path: nil}} = CLI.parse(["config", "untrust"])
    assert {:ok, %{mode: :config_untrust, path: "../r"}} = CLI.parse(["config", "untrust", "../r"])
    assert {:error, _} = CLI.parse(["config", "untrust", "--list"])
    assert {:error, _} = CLI.parse(["config", "trust", "a", "b"])
    assert CLI.usage() =~ "troupe config trust [PATH]"
  end

  test "config --explain and validate answer from the files, with the exit status" do
    ws = tmp_workspace(%{".troupe/config.yaml" => "max_turns: 12\nmax_tokns: 1\n"})

    {text, 0} = Troupe.Config.explain(ws, "max_turns")
    assert text =~ "max_turns = 12"

    {text, 1} = Troupe.Config.validate(ws, Path.join(ws, ".troupe/config.yaml"))
    assert text =~ "did you mean max_tokens?"
  end

  test "parses the remote command lines" do
    assert {:ok, %{mode: :login, plane_url: "https://plane.example"}} =
             CLI.parse(["login", "https://plane.example"])

    assert {:error, _} = CLI.parse(["login"])

    assert {:ok, %{mode: :logout, plane_url: nil, all: false}} = CLI.parse(["logout"])
    assert {:ok, %{mode: :logout, all: true}} = CLI.parse(["logout", "--all"])

    assert {:ok, %{mode: :logout, plane_url: "https://plane.example"}} =
             CLI.parse(["logout", "https://plane.example"])

    assert {:ok, %{mode: :whoami, plane_url: nil}} = CLI.parse(["whoami"])

    assert {:ok, %{mode: :whoami, plane_url: "https://plane.example"}} =
             CLI.parse(["whoami", "https://plane.example"])

    # `--remote` stays the TUI: HQ is a page, not a mode
    assert {:ok, %{mode: :tui, remote: true, plane_url: nil}} = CLI.parse(["--remote"])

    assert {:ok, %{mode: :tui, remote: true, plane_url: "https://plane.example"}} =
             CLI.parse(["--remote", "https://plane.example"])

    assert {:ok, %{mode: :tui, remote: false}} = CLI.parse([])
    assert CLI.usage() =~ "troupe login"
    assert CLI.usage() =~ "troupe --remote"
  end

  # nil, not false: no flag has to stay distinguishable from `--mouse`, because
  # only then can the `mouse` setting decide.
  test "the mouse flag is tri-state" do
    assert {:ok, %{mode: :tui, mouse: nil}} = CLI.parse([])
    assert {:ok, %{mode: :tui, mouse: false}} = CLI.parse(["--no-mouse"])
    assert {:ok, %{mode: :tui, mouse: true}} = CLI.parse(["--mouse"])
    assert {:ok, %{mode: :resume, mouse: false}} = CLI.parse(["resume", "--no-mouse"])
  end

  test "headless printer prints agent_path-prefixed lines and reports rest" do
    ws = tmp_workspace()

    script = [
      {:tool, "write_file", %{"path" => "out.txt", "content" => "hi"}},
      {:tool, "shell", %{"command" => "cat out.txt"}},
      {:finish, "wrote and read"}
    ]

    {sid, _, _} = start_session!(workspace: ws, script: script, auto_approve: true)
    {:ok, io} = StringIO.open("")
    me = self()

    {:ok, _} =
      Printer.start_link(
        session_id: sid,
        target: "root",
        io: io,
        on_rest: fn code -> send(me, {:rest, code}) end
      )

    say!(sid, "write then read")
    assert_receive {:rest, 0}, 15_000
    {_, out} = StringIO.contents(io)
    assert out =~ "root> < write then read"
    assert out =~ "root> → write_file"
    assert out =~ "root> → shell"
    assert out =~ "hi"

    assert Enum.all?(
             String.split(String.trim(out), "
"),
             &String.starts_with?(&1, "root> ")
           )
  end

  # `troupe run "task" --headless` asks for the `build` agent and printed `spawned /root`.
  test "a headless run's window is named for the agent it runs" do
    {sid, _, _} = start_session!(script: [{:finish, "done"}], profile: "build")
    {io, _pid} = printer!(sid)

    say!(sid, "go")
    assert_receive {:rest, 0}, 15_000
    assert contents(io) =~ "root> spawned /build (shared)"
    refute contents(io) =~ "spawned /root"
  end

  # `branch_spawned` carries no `seq`, so the copy read back from the journal and the
  # copy published live were both printed. A branch is spawned once, so it is said once.
  test "a branch's spawned line is printed once, however many copies of it arrive" do
    {sid, _, _} = start_session!(script: [])
    {io, pid} = printer!(sid)

    spawned = %Troupe.Event{
      session_id: sid,
      agent_path: "build-1",
      type: :branch_spawned,
      seq: nil,
      ts: 1,
      data: %{name: "build", isolation: :worktree, prompt: "go"}
    }

    send(pid, {:troupe_event, spawned})
    send(pid, {:troupe_event, spawned})
    _ = :sys.get_state(pid)

    lines = contents(io) |> String.split("\n") |> Enum.filter(&(&1 =~ "spawned /build"))
    assert lines == ["build-1> spawned /build (worktree)"]
  end

  # The daemon can go — stopped, or crashed — and a run must not wait for ever on a rest
  # that cannot come. A connection back within the bound costs nothing.
  test "headless printer ends a run 1 when the daemon's connection stays down" do
    {sid, _, _} = start_session!(script: [])
    eventually(fn -> Client.capability(sid).up? end)
    {:ok, io} = StringIO.open("")
    me = self()

    {:ok, pid} =
      Printer.start_link(
        session_id: sid,
        target: "root",
        io: io,
        reconnect_ms: 1_000,
        on_rest: fn code -> send(me, {:rest, code}) end
      )

    send(pid, {:troupe_event, connection(sid, false)})
    send(pid, {:troupe_event, connection(sid, true)})
    refute_receive {:rest, _}, 1_500

    send(pid, {:troupe_event, connection(sid, false)})
    assert_receive {:rest, 1}, 5_000

    out = contents(io)
    assert out =~ "root> lost the connection to the daemon; waiting 1 s for it"

    assert out =~
             "root> exit 1: lost the connection to the daemon, and it did not come back within 1 s"
  end

  # The terminal UI drawn into a file never ends: nothing can press the key that quits it.
  test "a command line that draws the terminal UI is refused without a terminal" do
    for argv <- [[], ["resume"], ["resume", "latest"], ["run", "x"], ["--remote"], ["--watch"]] do
      assert {:no_terminal, message} = Runner.needs_terminal(CLI.parse(argv), false)
      assert message =~ "`troupe run \"task\" --headless`"
      assert message =~ "`troupe config`"
      refute message =~ "\n"
      assert {:ok, _args} = Runner.needs_terminal(CLI.parse(argv), true)
    end

    for argv <- [
          ["run", "x", "--headless"],
          ["resume", "id", "--headless", "x"],
          ["config"],
          ["models"],
          ["--version"],
          ["daemon"]
        ] do
      assert {:ok, _args} = Runner.needs_terminal(CLI.parse(argv), false)
    end

    assert {:error, _} = Runner.needs_terminal(CLI.parse(["--bogus"]), false)
  end

  # A session starts working the moment it is created, before anything can subscribe to
  # it, so a quick run can rest before the printer exists. Found by CI's clean-container
  # check, where a slow runner let the smoke run finish first and `troupe run --headless`
  # then waited for a rest it had already missed, until the job's timeout.
  test "headless printer reports a rest that happened before it started, and prints it once" do
    ws = tmp_workspace()

    script = [
      {:tool, "write_file", %{"path" => "out.txt", "content" => "hi"}},
      {:finish, "done before anyone looked"}
    ]

    {sid, _, _} = start_session!(workspace: ws, script: script, auto_approve: true)
    say!(sid, "write early")
    await_done()

    {:ok, io} = StringIO.open("")
    me = self()

    {:ok, _} =
      Printer.start_link(
        session_id: sid,
        target: "root",
        io: io,
        on_rest: fn code -> send(me, {:rest, code}) end
      )

    assert_receive {:rest, 0}, 5_000
    {_, out} = StringIO.contents(io)
    assert out =~ "root> → write_file"
    assert [_once] = Regex.scan(~r/^root> < write early$/m, out)
  end

  # A line sent while the agent works comes back twice, queued and then taken, and every
  # copy names the send's command id: printed once, as the TUI draws it once (Decision
  # 117), whether the printer saw it live or read it back from the journal.
  test "headless printer prints a line sent mid-turn once, live and read back" do
    script = [
      {:tool, "shell", %{"command" => "sleep 2"}},
      {:text_and_tools, "Slept.", []},
      {:text_and_tools, "And that too.", []}
    ]

    {sid, _, _} = start_session!(script: script)
    {live, _} = printer!(sid)

    say!(sid, "go")
    await_event("root", :tool_started, 10_000)
    say!(sid, "and then this")
    eventually(fn -> contents(live) =~ "root> And that too." end, 15_000)

    {read_back, _} = printer!(sid)
    eventually(fn -> contents(read_back) =~ "root> And that too." end)

    for io <- [live, read_back] do
      assert [_once] = Regex.scan(~r/^root> < go$/m, contents(io))
      assert [_once] = Regex.scan(~r/^root> < and then this$/m, contents(io))
    end
  end

  # A line another client sends while the agent works is queued, and the agent takes
  # it as its next turn the moment this one ends. The run exited at that first rest, and
  # the reply to the line was never printed; it waits for that turn now.
  test "headless printer waits for a line queued mid-turn, and prints its reply" do
    script = [
      {:tool, "shell", %{"command" => "sleep 2"}},
      {:text_and_tools, "Slept.", []},
      {:text_and_tools, "And that too.", []}
    ]

    {sid, _, _} = start_session!(script: script)
    {io, _} = printer!(sid)

    say!(sid, "go")
    await_event("root", :tool_started, 10_000)
    say!(sid, "and then this")

    assert_receive {:rest, 0}, 20_000
    out = contents(io)
    assert out =~ "root> Slept."
    assert out =~ "root> < and then this"
    assert out =~ "root> And that too."
    refute_receive {:rest, _}, 200
  end

  # An agent that ended short takes no more input: the harness drops a queued line
  # (`input_after_done`), so there is no turn to wait for.
  test "headless printer does not wait for a queued line an agent that ended short drops" do
    script = [
      {:tool, "shell", %{"command" => "sleep 2"}},
      %{"stop" => "refusal", "text" => "I will not."}
    ]

    {sid, _, _} = start_session!(script: script)
    {io, _} = printer!(sid)

    say!(sid, "go")
    await_event("root", :tool_started, 10_000)
    say!(sid, "and then this")

    assert_receive {:rest, 1}, 20_000
    assert contents(io) =~ "root> exit 1: the agent ended refused"
  end

  # A queued line can be lost (an agent that crashes takes its mailbox with it), and a run
  # must not wait for ever on a turn that is not coming.
  test "headless printer ends the run when a queued line is not taken in time" do
    {sid, _, _} = start_session!(script: [])
    {:ok, io} = StringIO.open("")
    me = self()

    {:ok, pid} =
      Printer.start_link(
        session_id: sid,
        target: "root",
        io: io,
        queued_ms: 1_000,
        on_rest: fn code -> send(me, {:rest, code}) end
      )

    queued = %{content: "later", source: :user, command_id: "c-lost", actor: "a", queued: true}
    send(pid, {:troupe_event, durable(sid, 1_000_001, :input, queued)})
    send(pid, {:troupe_event, durable(sid, 1_000_002, :agent_state, %{to: :idle})})

    refute_receive {:rest, _}, 500
    assert_receive {:rest, 0}, 5_000
    assert contents(io) =~ "root> a line sent while the agent worked was not taken within 1 s"
  end

  # Nobody can press a key in headless mode: an approval the printer cannot answer is
  # denied, and the run still rests — with 3, because what the agent was refused may be
  # what the task needed.
  test "headless printer denies an approval it cannot ask about, and the session still rests" do
    ws = tmp_workspace()
    script = [{:tool, "write_file", %{"path" => "out.txt", "content" => "hi"}}, {:finish, "tried"}]
    {sid, _, _} = start_session!(workspace: ws, script: script, auto_approve: false)
    {io, _} = printer!(sid)

    say!(sid, "write")
    assert_receive {:rest, 3}, 15_000
    out = contents(io)
    assert out =~ "approval needed for write_file; headless mode denies it"
    assert out =~ "root> exit 3: an approval was refused, with nobody to ask (use --auto-approve)"
    refute File.exists?(Path.join(ws, "out.txt"))
  end

  # Issue #127: a real model usually ends its turn with prose and never calls `finish`,
  # and a headless run waited for a `finish` that never came, until something killed it.
  test "headless printer rests when the agent's turn ends without finish" do
    ws = tmp_workspace()

    script = [
      {:tool, "write_file", %{"path" => "out.txt", "content" => "hi"}},
      {:text_and_tools, "Wrote out.txt. I am done.", []}
    ]

    {sid, _, _} = start_session!(workspace: ws, script: script)
    {io, _} = printer!(sid)

    say!(sid, "write it")
    assert_receive {:rest, 0}, 15_000
    out = contents(io)
    assert out =~ "root> Wrote out.txt. I am done."
    refute out =~ "exit "
    assert File.read!(Path.join(ws, "out.txt")) == "hi"
  end

  test "headless printer reports a turn that ended before it started" do
    {sid, _, _} = start_session!(script: [{:text_and_tools, "answered early", []}])
    say!(sid, "answer early")
    await_event("root", :assistant_message, 10_000)
    await_state("root", :idle, 10_000)

    {io, _} = printer!(sid)
    assert_receive {:rest, 0}, 5_000
    assert [_once] = Regex.scan(~r/^root> answered early$/m, contents(io))
  end

  test "headless printer rests without finish when an approval was refused, with 3" do
    ws = tmp_workspace()

    script = [
      {:tool, "write_file", %{"path" => "out.txt", "content" => "hi"}},
      {:text_and_tools, "I was not allowed to write out.txt.", []}
    ]

    {sid, _, _} = start_session!(workspace: ws, script: script, auto_approve: false)
    {io, _} = printer!(sid)

    say!(sid, "write")
    assert_receive {:rest, 3}, 15_000
    assert contents(io) =~ "root> I was not allowed to write out.txt."
    refute File.exists?(Path.join(ws, "out.txt"))
  end

  test "headless printer exits 1 when the model request fails, and says so" do
    {sid, _, _} = start_session!(script: [{:error, "the gateway is down"}])
    {io, _} = printer!(sid)

    say!(sid, "anything")
    assert_receive {:rest, 1}, 15_000
    out = contents(io)
    assert out =~ "root> model error: "
    assert out =~ "the gateway is down"
    assert out =~ "root> exit 1: the model request failed"
  end

  # A first run on a machine with no model settings: the default provider and no key.
  test "headless printer exits 1 on a provider with no key, and names the next step" do
    {sid, _, _} =
      start_session!(config: %{provider: "anthropic", models: %{"default" => "claude-sonnet-5"}})

    {io, _} = printer!(sid)

    say!(sid, "say hi")
    assert_receive {:rest, 1}, 15_000
    out = contents(io)
    assert out =~ "root> model error: no API key is configured for the provider"
    assert out =~ "root> run `troupe config` to set up a provider"
  end

  # troupe-remote Decision 687: a model that keeps calling the same failing tool is asked
  # about at the tenth failure, headless answers with the first option, `stop`, and the
  # run ends 1 rather than 0, because nothing was done.
  test "headless printer exits 1 when a tool kept failing and the turn was stopped" do
    script = List.duplicate({:tool, "read_file", %{"path" => "missing.txt"}}, 12)
    {sid, _, _} = start_session!(script: script)
    {io, _} = printer!(sid)

    say!(sid, "read it")
    assert_receive {:rest, 1}, 15_000
    out = contents(io)
    assert out =~ "root> question: read_file has failed 10 times in a row"
    assert out =~ ~s{(headless: answered "stop")}
    assert out =~ "root> exit 1: a tool kept failing, and the harness stopped the turn"
  end

  # Decision 727: a root agent that crashes as often as its Node restarts it ends its turn
  # with `agent_failed` and what it raised, and its session stops. A headless run took that
  # for an ordinary rest and exited 0. The crash is the daemon's own, on the daemon
  # this VM embeds: tool results only the agent folds, and cannot, so every start fails, as
  # `crash_loop_test.exs` makes one.
  test "headless printer exits 1 when the agent kept crashing, and says what it raised" do
    {sid, _, _} = start_session!(script: [])
    {io, _} = printer!(sid)

    Troupe.Session.Log.append(sid, ["root"], :tool_results, %{"results" => "not a list"})
    Process.exit(Troupe.Registry.agent_pid(sid, ["root"]), :kill)

    assert_receive {:rest, 1}, 15_000

    assert [[line]] =
             Regex.scan(
               ~r/^root> exit 1: the agent kept crashing, and its session stopped: .*$/m,
               contents(io)
             )

    assert line =~ "(Protocol.UndefinedError)"
  end

  # The harness's notes reach a client as `remote_note`, and the printer had no clause
  # for one, so since the daemon move a headless run said nothing of a finish's summary, a
  # compaction, a budget, a reply cut or empty, or what the harness told the model then.
  # Printed before the run ends, which is where `troupe run` stops listening.
  test "headless printer prints a finish's summary" do
    {sid, _, _} = start_session!(script: [{:finish, "wrote and read"}])
    {:ok, io} = StringIO.open("")
    me = self()

    {:ok, _} =
      Printer.start_link(
        session_id: sid,
        target: "root",
        io: io,
        on_rest: fn code -> send(me, {:rest, code, contents(io)}) end
      )

    say!(sid, "go")
    assert_receive {:rest, 0, out}, 15_000
    assert out =~ "root> done: wrote and read"
  end

  test "headless printer prints a reply cut at the output cap, and the harness's note" do
    script = [%{"stop" => "max_tokens", "text" => "Half a"}, {:text_and_tools, "The answer.", []}]
    {sid, _, _} = start_session!(script: script)
    {io, _} = printer!(sid)

    say!(sid, "go")
    assert_receive {:rest, 0}, 15_000
    out = contents(io)
    assert out =~ "root> the reply was cut at the output cap; asking again"
    assert out =~ ~r/^root> harness: \S/m
    assert out =~ "root> The answer."
  end

  test "headless printer prints an empty reply" do
    {sid, _, _} = start_session!(script: [%{"text" => ""}, {:text_and_tools, "There.", []}])
    {io, _} = printer!(sid)

    say!(sid, "go")
    assert_receive {:rest, 0}, 15_000
    out = contents(io)
    assert out =~ "root> the reply had no text and no tool call; asking again"
    assert out =~ "root> There."
  end

  test "headless printer prints a compaction" do
    script = [
      {:tools, [{"todo_read", %{}}]},
      {:tools, [{"todo_read", %{}}]},
      {:tools, [{"todo_read", %{}}]},
      {:text_and_tools, "a summary of the earlier turns", []},
      {:text_and_tools, "Carrying on.", []}
    ]

    {sid, _, _} =
      start_session!(script: script, config: %{"context_window" => 120, "compact_at" => 0.5})

    {io, _} = printer!(sid)

    say!(sid, "go")
    assert_receive {:rest, 0}, 15_000
    assert contents(io) =~ "root> context compacted"
  end

  # Issue #389: what a turn cost is the line the window puts under it (Decision 139), and
  # a headless run prints the same line when the turn ends, after its reply.
  test "headless printer prints what a turn cost when it ends" do
    script = [{:tools, [{"todo_read", %{}}]}, {:text_and_tools, "Read it.", []}]
    {sid, _, _} = start_session!(script: script)
    {io, _} = printer!(sid)

    say!(sid, "go")
    assert_receive {:rest, 0}, 15_000
    out = contents(io)

    assert [[line]] = Regex.scan(~r/^root> turn: .*$/m, out)

    assert line =~
             ~r/^root> turn: 2 calls · ↑ [\d.]+k? sent · 0 cached · ↓ [\d.]+k? received · (under a cent|\$\d+\.\d\d)$/

    assert out =~ "root> Read it.\n" <> line
  end

  test "headless printer prints each ended turn's line in the window's words, and nothing for a turn without calls" do
    {sid, _, _} = start_session!(script: [])
    {io, pid} = printer!(sid)

    turn = %{
      calls: 3,
      usage: %{input: 300, output: 3, cache_read: 3_000, cache_write: 0},
      cost_micros: 37_500,
      unpriced: 0
    }

    send(pid, {:troupe_event, durable(sid, 1_000_001, :agent_state, %{to: :idle, turn: turn})})
    assert_receive {:rest, 0}, 5_000

    big = %{turn | calls: 40, usage: %{turn.usage | input: 6_000_000, cache_read: 999_999}}
    cancelled = %{to: :idle, reason: "cancelled", turn: %{big | unpriced: 2}}
    send(pid, {:troupe_event, durable(sid, 1_000_002, :agent_state, cancelled)})
    none = %{turn | calls: 0}
    send(pid, {:troupe_event, durable(sid, 1_000_003, :agent_state, %{to: :idle, turn: none})})
    send(pid, {:troupe_event, durable(sid, 1_000_004, :agent_state, %{to: :idle})})
    # Answered once the four before it are handled.
    :sys.get_state(pid)

    assert Regex.scan(~r/^root> turn: .*$/m, contents(io)) == [
             ["root> turn: 3 calls · ↑ 300 sent · 3.0k cached · ↓ 3 received · $0.04"],
             [
               "root> turn: 40 calls · ↑ 6.0M sent · 1000.0k cached · ↓ 3 received · " <>
                 "$0.04, 2 calls unpriced"
             ]
           ]
  end

  test "headless printer exits 1 when the agent ends short of finishing" do
    {sid, _, _} = start_session!(script: [%{"stop" => "refusal", "text" => "I will not."}])
    {io, _} = printer!(sid)

    say!(sid, "do the thing")
    assert_receive {:rest, 1}, 15_000
    assert contents(io) =~ "root> exit 1: the agent ended refused"
  end

  # The budget question is a question (Decision 120), and headless mode answers it
  # through the question path with its `stop` option: an approval sent on its id was
  # answered by nothing.
  test "headless printer stops at the budget question and exits 1" do
    script = [{:tools, [{"todo_read", %{}}]}, {:tools, [{"todo_read", %{}}]}, {:text, "done"}]
    {sid, _, _} = start_session!(script: script, config: %{"max_turns" => 1})
    {io, _} = printer!(sid)

    say!(sid, "go")
    assert_receive {:rest, 1}, 15_000
    assert %{data: %{decision: "deny"}} = await_event("root", :budget_ask_answered, 5_000)
    out = contents(io)
    assert [_once] = Regex.scan(~r/budget exhausted.*; headless mode stops here/, out)
    # The harness's own word on it, as the window shows it, before the run ends, and
    # what the turn cost between the two.
    assert out =~
             ~r/root> done \(budget_exhausted\)\nroot> turn: 1 call · .*\nroot> exit 1: the agent ended budget_exhausted/
  end

  # The harness says the budget ran out a moment before it asks the question beside it,
  # and a stop sent in between answered no question: the session drops an answer to one it
  # has not asked, and the run waited for good. Here that moment is held
  # open. The agent asks from a task, so its tasks are held while it says the budget ran
  # out, and let go once the printer has had its say. They are held once the shell call
  # runs, not once the agent says it started: the agent says so first and then starts the
  # call from a task of its own, which a hold taken in between would keep from starting.
  test "headless printer stops the budget question once it is asked, not when the budget runs out" do
    script = [
      {:tool, "shell", %{"command" => "touch running; while [ ! -e go ]; do sleep 0.05; done"}},
      {:tools, [{"todo_read", %{}}]},
      {:text, "done"}
    ]

    {sid, _, ws} = start_session!(script: script, config: %{"max_turns" => 1})
    {io, printer} = printer!(sid)

    say!(sid, "go")
    assert %{data: %{name: "shell"}} = await_event("root", :tool_started, 15_000)
    eventually(fn -> File.exists?(Path.join(ws, "running")) end, 15_000)
    tasks = Troupe.Registry.tasks(sid, ["root"])
    :sys.suspend(tasks)

    try do
      File.write!(Path.join(ws, "go"), "")
      assert %{data: %{call_id: _}} = await_event("root", :budget_ask_started, 15_000)
      eventually(fn -> contents(io) =~ "headless mode stops here" end, 15_000)
      # Answered once anything the printer sent as it said so has reached the daemon.
      :sys.get_state(printer)
    after
      :sys.resume(tasks)
    end

    assert_receive {:rest, 1}, 15_000
    assert %{data: %{decision: "deny"}} = await_event("root", :budget_ask_answered, 5_000)
    assert [_once] = Regex.scan(~r/headless mode stops here/, contents(io))
  end

  # A librarian on a repository with no brief is a branch of its own, window `librarian-1`,
  # and its events reach a printer beside root's: `troupe run` without `--headless` starts
  # one, and so does `/memory refresh` from anyone attached. It coming to rest is not the
  # run coming to rest.
  test "headless printer waits for root when the librarian's branch rests first" do
    {sid, _, _} =
      start_session!(
        workspace: git_init!(tmp_workspace()),
        script: [{:text_and_tools, "the answer", []}],
        config: %{memory_auto_refresh: true}
      )

    eventually(
      fn ->
        Enum.any?(
          Client.events(sid),
          &match?(%{agent_path: "librarian-1", type: :agent_state, data: %{to: :idle}}, &1)
        )
      end,
      10_000
    )

    {io, _} = printer!(sid)
    refute_receive {:rest, _}, 300

    say!(sid, "go")
    assert_receive {:rest, 0}, 15_000
    out = contents(io)
    assert out =~ "librarian-1> "
    assert out =~ "root> the answer"
  end

  # `troupe run "task" --headless` in a repository with no brief, whose config approves
  # writes: the config's `auto_approve` holds, where the run used to send `false` and the
  # printer refused the write (exit 3); no librarian starts beside the task; and the
  # session's window says it is the checkout's own, not "remote".
  test "a headless run takes the config's approvals, starts no librarian, and is local" do
    ws = git_init!(tmp_workspace())
    {:ok, args} = CLI.parse(["run", "write out.txt", "--headless", "--workspace", ws])

    {sid, _, _} =
      start_session!(
        workspace: ws,
        script: [
          {:tool, "write_file", %{"path" => "out.txt", "content" => "hi"}},
          {:text_and_tools, "wrote it", []}
        ],
        config: %{memory_auto_refresh: true},
        params: Runner.run_params(args)
      )

    {io, _} = printer!(sid)
    assert_receive {:rest, 0}, 15_000
    assert File.read!(Path.join(ws, "out.txt")) == "hi"

    out = contents(io)
    assert out =~ ~r/root> spawned \/\w+ \(shared\)/
    refute out =~ "(remote)"
    refute Enum.any?(Client.events(sid), &(&1.agent_path == "librarian-1"))
  end

  defp printer!(sid) do
    {:ok, io} = StringIO.open("")
    me = self()

    {:ok, pid} =
      Printer.start_link(
        session_id: sid,
        target: "root",
        io: io,
        on_rest: fn code -> send(me, {:rest, code}) end
      )

    {io, pid}
  end

  defp contents(io) do
    {_, out} = StringIO.contents(io)
    out
  end

  # An event of the session's log as the printer receives it, with a `seq` of its own.
  defp durable(sid, seq, type, data) do
    %Troupe.Event{session_id: sid, agent_path: "root", type: type, seq: seq, ts: 1, data: data}
  end

  # What the session's worker publishes when its connection goes down or comes back.
  defp connection(sid, up?) do
    Troupe.Event.transient(sid, "root", :remote_status, %{
      state: :active,
      scopes: ["observe", "control", "admin"],
      can_input?: up?,
      can_approve?: up?,
      reason: if(up?, do: nil, else: "reconnecting to the worker"),
      up?: up?,
      remote?: true,
      endpoint: "ws://127.0.0.1:1/v1/socket",
      plane_url: nil
    })
  end

  test "a headless run answers every question asked at once, leaving an optional one blank" do
    questions = [
      %{"id" => "a", "question" => "Which colour?", "options" => ["red", "blue"]},
      %{"id" => "b", "question" => "Which name?"},
      %{"id" => "c", "question" => "Anything else?", "required" => false}
    ]

    {sid, _, _} =
      start_session!(
        script: [{:tools, [{"ask_user", %{"questions" => questions}}]}, {:finish, "asked"}]
      )

    {io, _} = printer!(sid)

    say!(sid, "ask me")
    assert_receive {:rest, 0}, 15_000
    out = contents(io)
    assert out =~ ~s{question: Which colour? (headless: answered "red")}
    assert out =~ "question: Which name? (headless: answered \"No user is available"
    assert out =~ "question: Anything else? (headless: left blank)"

    completed = Client.events(sid) |> Enum.find(&(&1.type == :tool_call_completed))
    assert completed.data.content =~ "[c] Anything else?\n(left blank)"
  end
end
