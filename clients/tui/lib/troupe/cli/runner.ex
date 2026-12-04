defmodule Troupe.CLI.Runner do
  @moduledoc """
  Entry point inside a Burrito-wrapped binary (or `TROUPE_CLI=1`). Runs
  synchronously during application start so the VM stays alive for the
  TUI's lifetime, then halts with an exit code. The TUI and the headless
  printer run supervised under `Troupe.UI.Windows`, so a TUI crash is a
  restart and a redraw, not an exit.

  Every session is the daemon's — the one on this machine, or the one this VM embeds
  when none answers — and every command here reaches it through `Troupe.Client`, which
  is the same door the UI uses.
  """

  use Task

  alias Troupe.{CLI, Client}
  alias Troupe.CLI.{Interrupt, LocalOnly, Terminal}
  alias Troupe.Protocol.Words
  alias Troupe.UI.Headless.Printer
  alias Troupe.UI.TUI

  def start_link(_arg) do
    # Runs inside the UI supervisor process on purpose (see moduledoc); remember who to wake for quit.
    :persistent_term.put({__MODULE__, :waiter}, self())

    argv = argv()
    halt(guard(fn -> main(argv) end), draws?(argv))
    :ignore
  end

  @doc """
  Runs `fun`, the command line, to an exit status, whatever happens on the way.

  The runner is the application's start (see the moduledoc), so an exception or an exit
  that escaped it failed the VM's boot: the person saw the boot's own wreckage,
  `{exit,terminating,[{application_controller,call,2,…`, never the reason, while the VM
  hung stopping everything else (#231). Here it is one line on standard error, `troupe:
  could not start: <reason>`, printed after every window has closed and given the
  terminal back, and the status is 1.
  """
  @spec guard((-> non_neg_integer())) :: non_neg_integer()
  def guard(fun) do
    fun.()
  catch
    kind, reason ->
      message = failure(kind, reason, __STACKTRACE__)
      close_windows()
      IO.puts(:stderr, "troupe: could not start: " <> message)
      1
  end

  # Burrito passes the wrapper's argv as plain Erlang arguments; `burrito` itself is a
  # `runtime: false` dependency, so this mirrors `Burrito.Util.Args.argv/0` without needing it.
  @doc false
  def argv do
    if System.get_env("__BURRITO"),
      do: Enum.map(:init.get_plain_arguments(), &to_string/1),
      else: System.argv()
  end

  @doc "Tells the runner the TUI wants to quit."
  def quit(code \\ 0) do
    case :persistent_term.get({__MODULE__, :waiter}, nil) do
      pid when is_pid(pid) ->
        send(pid, {:quit, code})

      _ ->
        # standalone but no waiter (should not happen): never leave the user stuck
        if System.get_env("__BURRITO"), do: System.halt(code), else: :ok
    end

    :ok
  end

  @spec main([String.t()]) :: non_neg_integer()
  def main(argv) do
    parsed = argv |> CLI.parse() |> needs_terminal(Terminal.stdout?())
    if interruptible?(parsed), do: Interrupt.watch(fn -> halt(130, false) end)
    parsed = local_only(parsed)

    case parsed do
      {:no_terminal, message} ->
        fail(message)

      {:local_only, message} ->
        fail(message)

      {:ok, %{mode: :version}} ->
        IO.puts(CLI.version())
        0

      {:ok, %{mode: :help}} ->
        IO.puts(CLI.help())
        0

      {:ok, %{mode: :config} = args} ->
        Troupe.CLI.ConfigSetup.run(args.workspace)

      # The first run's questions as one screen, ending in the session it started (TUI
      # Decision 153).
      {:ok, %{mode: :setup} = args} ->
        case Troupe.CLI.ConfigSetup.setup(args.workspace) do
          {:open, sid} -> tui(sid, mouse_opts(args))
          status -> status
        end

      # A running session's is what is in force in it, which only where it runs can say:
      # this machine's daemon, or its worker pod.
      {:ok, %{mode: :config_explain, explain_session: sid} = args} when is_binary(sid) ->
        print(Troupe.CLI.SessionConfig.explain(sid, args.key, json: args.json))

      # Read here, from the same files the daemon reads: the answers are about files, and
      # need no daemon to give them.
      {:ok, %{mode: :config_explain} = args} ->
        print(Troupe.Config.explain(args.workspace, args.key, json: args.json))

      {:ok, %{mode: :config_validate} = args} ->
        print(Troupe.Config.validate(args.workspace, args.path))

      {:ok, %{mode: :config_migrate} = args} ->
        print(Troupe.Config.migrate(args.workspace, args.path, write: args.write))

      {:ok, %{mode: :config_trust} = args} ->
        print(Troupe.Config.trust(args.path || args.workspace))

      {:ok, %{mode: :config_untrust} = args} ->
        print(Troupe.Config.untrust(args.path || args.workspace))

      {:ok, %{mode: :config_trust_list}} ->
        print(Troupe.Config.list_trusted())

      {:ok, %{mode: :config_pull} = args} ->
        Troupe.CLI.ModelConfig.pull(args.plane_url)

      {:ok, %{mode: :config_key} = args} ->
        Troupe.CLI.ConfigSetup.key(args.workspace)

      # The person's own memory on the plane, through this machine's daemon (root #55).
      {:ok, %{mode: :memory} = args} ->
        Troupe.CLI.Memory.run(args)

      # The person's artifacts on the plane, through this machine's daemon (root #62).
      {:ok, %{mode: :artifacts} = args} ->
        Troupe.CLI.Artifacts.run(args.artifacts)

      # What a profile the person may use gives a session, from the plane signed in to.
      {:ok, %{mode: :profiles} = args} ->
        Troupe.CLI.Profiles.run(args.profiles)

      # The schedules on this computer, kept and run by this machine's daemon (root #1282).
      {:ok, %{mode: :schedule} = args} ->
        Troupe.CLI.Schedule.run(args.schedule)

      {:ok, %{mode: :models} = args} ->
        case models_report(args) do
          {:ok, report} ->
            IO.puts(report)
            0

          {:error, message} ->
            fail(message)
        end

      {:ok, %{mode: :doctor} = args} ->
        Troupe.CLI.Doctor.run(args)

      # Read here too: the files a session would read, and this machine's PATH.
      {:ok, %{mode: :instructions_check} = args} ->
        print(Troupe.Instructions.Check.run(args.workspace, json: args.json))

      # Read and written here too, a file at a time as the person says (root Decision 823).
      {:ok, %{mode: :onboard} = args} ->
        Troupe.CLI.Onboard.run(args)

      {:ok, %{mode: :bench} = args} ->
        Troupe.CLI.Bench.run(args)

      {:ok, %{mode: :run} = args} ->
        run(args)

      {:ok, %{mode: :resume} = args} ->
        resume(args)

      {:ok, %{mode: :login} = args} ->
        Troupe.CLI.Remote.login(args.plane_url)

      {:ok, %{mode: :logout} = args} ->
        Troupe.CLI.Remote.logout(args.plane_url, all: args.all)

      {:ok, %{mode: :whoami} = args} ->
        Troupe.CLI.Remote.whoami(args.plane_url)

      {:ok, %{mode: :plane_key} = args} ->
        Troupe.CLI.Remote.plane_key(args.plane_url)

      {:ok, %{mode: :plane_key_accept} = args} ->
        Troupe.CLI.Remote.accept_plane_key(args.key, args.plane_url)

      {:ok, %{mode: :daemon} = args} ->
        Troupe.CLI.Daemon.run(args.daemon_args)

      # This troupe and the troupe-daemon beside it, only from a release the release key
      # signed; the version the plane signed in to recommends, or with --latest the newest
      # release that supports it, and never one the plane blocks or holds below its minimum.
      {:ok, %{mode: :update} = args} ->
        action =
          cond do
            args.check -> :check
            args.rollback -> :rollback
            true -> :update
          end

        # A person at a terminal is told what the wait is, on the error stream: what
        # the command prints stays what a script reads.
        if action != :rollback and Troupe.CLI.Terminal.stdout?(),
          do:
            IO.puts(
              :stderr,
              Troupe.UI.Lines.first(:checking_for_an_update, System.os_time(:millisecond)) <>
                " — checking for an update…"
            )

        Troupe.Update.run(action,
          version: args.update_version,
          pick: args.update_pick,
          installed: to_string(Application.spec(:troupe, :vsn)),
          plane:
            if(action != :rollback and not LocalOnly.on?(), do: Troupe.CLI.Remote.client_versions())
        )

      {:ok, %{mode: :tui} = args} ->
        # A first run meets the setup before a session it could not use: the setup's
        # screen on a machine with no settings and no key, whose first session is the one
        # opened, and nothing otherwise (TUI Decision 153).
        first_run =
          if args.remote, do: :ok, else: Troupe.CLI.ConfigSetup.before_session(args.workspace)

        with :ok <- first_run,
             {:ok, sid} <-
               Client.create_session({:local, args.workspace}, %{
                 worktree: "never",
                 config: CLI.session_config(args),
                 private: args.private
               }) do
          tui(sid, window_opts(args))
        else
          {:open, sid} -> tui(sid, window_opts(args))
          {:error, reason} -> fail("troupe: could not start: " <> reason(reason))
        end

      {:error, msg} ->
        IO.puts(:stderr, msg)
        IO.puts(:stderr, CLI.usage())
        2
    end
  end

  @doc """
  Local only, read from the person's config as the command starts and held for the run
  (`Troupe.CLI.LocalOnly`): a command that would call a plane itself is
  `{:local_only, why}`; anything else is passed on as it came.
  """
  @spec local_only(term()) :: term()
  def local_only({:ok, %{mode: mode} = args} = parsed) when mode not in [:version, :help] do
    if LocalOnly.load(args.workspace) and plane_call?(args),
      do: {:local_only, LocalOnly.refusal(plane_command(args))},
      else: parsed
  end

  def local_only(parsed), do: parsed

  defp plane_call?(%{mode: mode}) when mode in [:login, :whoami, :config_pull, :profiles], do: true
  defp plane_call?(%{mode: :tui, remote: true}), do: true
  # A private session is sealed to the plane.
  defp plane_call?(%{mode: mode, private: true}) when mode in [:tui, :run, :resume], do: true
  defp plane_call?(%{mode: :run, profile: profile}) when is_binary(profile), do: true
  defp plane_call?(_args), do: false

  defp plane_command(%{mode: :login}), do: "troupe login"
  defp plane_command(%{mode: :whoami}), do: "troupe whoami"
  defp plane_command(%{mode: :profiles}), do: "troupe profiles"
  defp plane_command(%{mode: :config_pull}), do: "troupe config pull"
  defp plane_command(%{remote: true}), do: "troupe --remote"
  defp plane_command(%{private: true}), do: "troupe --private"
  defp plane_command(%{profile: profile}) when is_binary(profile), do: "troupe run --profile"

  @doc """
  A command line that would draw the terminal UI, when standard output is not a
  terminal: `{:no_terminal, why}`. Anything else is passed on as it came.

  Drawn into a file or a pipe, the UI is escape codes nobody reads, and nothing can press
  the key that quits it, so the command never ends. It is refused before a session is
  made, with the command a script wants instead.
  """
  @spec needs_terminal({:ok, CLI.args()} | {:error, String.t()}, boolean()) ::
          {:ok, CLI.args()} | {:error, String.t()} | {:no_terminal, String.t()}
  def needs_terminal({:ok, %{mode: mode} = args}, false)
      when mode == :tui or (mode in [:run, :resume] and not args.headless) do
    {:no_terminal,
     "troupe: stdout is not a terminal; run a task with `troupe run \"task\" --headless`, " <>
       "or set up a provider with `troupe config`"}
  end

  def needs_terminal(parsed, _terminal?), do: parsed

  @doc """
  Whether Ctrl-C is watched for while the command runs (`Troupe.CLI.Interrupt`): the
  commands that print, read nothing and may wait, on something outside this machine or on
  a daemon until it is stopped. The rest draw the terminal UI or ask questions, and read
  the key themselves, or are over before it could matter.
  """
  @spec interruptible?({:ok, CLI.args()} | term()) :: boolean()
  def interruptible?({:ok, %{mode: mode} = args}) when mode in [:run, :resume], do: args.headless

  def interruptible?({:ok, %{mode: mode}}),
    do:
      mode in [
        :daemon,
        :login,
        :logout,
        :whoami,
        :plane_key,
        :plane_key_accept,
        :models,
        :doctor,
        :bench,
        :config_pull,
        :memory,
        :artifacts,
        :profiles,
        :update
      ]

  def interruptible?(_parsed), do: false

  @doc """
  What the terminal UI that `troupe` opens starts with. `--remote` opens on HQ: the local
  session still starts behind it, so the page can list local sessions next to the plane's
  and Esc lands somewhere real. `--prompt` is the text its input opens with (Decision 150).
  Then the mouse.
  """
  @spec window_opts(CLI.args()) :: keyword()
  def window_opts(args) do
    page = if args.remote, do: [page: :hq, plane: plane(args)], else: []
    prompt = if args.prompt, do: [prompt: args.prompt], else: []
    page ++ prompt ++ mouse_opts(args)
  end

  # `troupe --remote https://plane…` beats the plane last logged in to.
  defp plane(%{plane_url: url}) when is_binary(url), do: url
  defp plane(_args), do: nil

  # `troupe run AGENT "task"`: one session, one agent, one task, in its own worktree
  # when asked. Headless prints the transcript and exits when the agent rests, with a
  # code that says how (`Troupe.UI.Headless.Printer`); the TUI opens on it otherwise.
  defp run(args) do
    # Said before this VM first speaks to the daemon, which names the session to the
    # provider by what the connection called itself (root Decision 787).
    Application.put_env(:troupe, :client_name, client_name(args))

    case Troupe.CLI.RunTarget.resolve(args) do
      {:error, sentence} -> fail("troupe: " <> sentence)
      {origin, params} -> run_on(args, origin, params)
    end
  end

  defp run_on(args, origin, params) do
    case Client.create_session(origin, params) do
      {:ok, sid} when args.headless ->
        me = self()

        spec =
          {Printer,
           session_id: sid, target: "root", on_rest: fn code -> send(me, {:quit, code}) end}

        {:ok, _} = DynamicSupervisor.start_child(Troupe.UI.Windows, spec)
        wait()

      {:ok, sid} ->
        tui(sid, mouse_opts(args))

      {:error, {:choose_team, teams}} ->
        fail("troupe: could not start: " <> choose_team(params[:profile], teams))

      {:error, reason} ->
        fail("troupe: could not start: " <> reason(reason))
    end
  end

  @doc """
  The line a run gets where more than one of the person's teams may use the profile and it
  named none: the teams, and the flag that picks one.
  """
  @spec choose_team(String.t() | nil, [String.t()]) :: String.t()
  def choose_team(profile, teams) do
    on = profile || "the profile"
    both = if length(teams) == 2, do: "both", else: "all"

    "#{Words.and_list(teams)} can #{both} use #{on}; " <>
      "say which team it is for with --team, as in --team #{hd(teams)}"
  end

  @doc """
  What `troupe run` tells the daemon it is (Decision 147): a headless run, or the
  terminal UI.
  """
  @spec client_name(CLI.args()) :: String.t()
  def client_name(%{headless: true}), do: "troupe-headless"
  def client_name(_args), do: "troupe"

  @doc """
  The session `troupe run` asks for. A headless run is a script's, and starts no
  librarian beside the task it was given.
  """
  @spec run_params(CLI.args()) :: map()
  def run_params(args) do
    %{
      profile: args.agent,
      prompt: args.task,
      worktree: if(args.worktree, do: "always", else: "never"),
      config: CLI.session_config(args),
      private: args.private,
      lifespan: Map.get(args, :lifespan),
      refresh_brief: not args.headless
    }
  end

  # `troupe resume` (Decision 812). With an id: that session, whichever directory it is in.
  # With `latest`, or `--private`: the newest (private) session this directory has,
  # straight in. With neither: the newest on the session picker, so the others are one
  # keypress away. One that cannot be carried on here is refused in the words the TUI
  # says it in, and `--headless "message"` runs one turn on it and prints it as
  # `troupe run --headless` does. `--repair` first wakes it past each event its agent
  # cannot read, which is what a session whose log it cannot fold needs to wake at all.
  defp resume(args) do
    # Said before this VM first speaks to the daemon, as `run/1` says it.
    if args.headless, do: Application.put_env(:troupe, :client_name, client_name(args))

    with {:ok, row} <- resumable(args),
         nil <- Client.resume_refusal(row),
         {:ok, sid} <- open(row),
         :ok <- repaired(sid, args.repair) do
      if args.headless,
        do: one_turn(sid, args.task),
        else: tui(sid, resume_page(args) ++ mouse_opts(args))
    else
      refusal when is_binary(refusal) -> fail("troupe: " <> refusal)
      {:error, sentence} -> fail("troupe: " <> sentence)
    end
  end

  defp repaired(_sid, false), do: :ok

  defp repaired(sid, true) do
    case Client.repair(sid) do
      {:ok, []} ->
        :ok

      {:ok, skipped} ->
        IO.puts(
          :stderr,
          "troupe: woken past #{Words.count(length(skipped), "event")} it could not read"
        )

        :ok

      {:error, {:repairable, sentence}} ->
        {:error, sentence}

      {:error, reason} ->
        {:error, reason(reason)}
    end
  end

  defp open(row) do
    case Client.open_session(row.origin, row.id, :read, []) do
      {:ok, sid} -> {:ok, sid}
      {:error, reason} -> {:error, Client.open_refusal(row.id, reason)}
    end
  end

  defp resume_page(%{session_id: nil, latest: false}), do: [page: :sessions]
  defp resume_page(_args), do: []

  defp resumable(%{session_id: sid} = args) when is_binary(sid) do
    case Client.get_session({:local, args.workspace}, sid) do
      {:ok, row} -> {:ok, row}
      {:error, reason} -> {:error, Client.open_refusal(sid, reason)}
    end
  end

  defp resumable(args) do
    case newest(args) do
      nil ->
        kind = if args.private, do: "private session", else: "session"
        {:error, "no #{kind} to resume in #{Troupe.Paths.display(args.workspace)}"}

      row ->
        {:ok, row}
    end
  end

  # The most recently active session in this directory, as the daemon lists them: not a
  # branch, which is a window of its parent's, and one that did something before a scratch
  # session `troupe` opened and left empty; with `--private`, a private one. The picker
  # opens on one it can carry on; `latest` names the newest, and is refused if it cannot.
  defp newest(args) do
    case Client.sessions({:local, args.workspace}) do
      {:ok, rows} ->
        rows =
          Enum.filter(rows, fn row ->
            row.parent == nil and (not args.private or row.kind == "private") and
              (args.latest or Client.resume_refusal(row) == nil)
          end)

        Enum.find(rows, &worked?/1) || List.first(rows)

      {:error, _reason} ->
        nil
    end
  end

  defp worked?(row), do: row.branches != [] or (row.tokens || 0) > 0

  @doc """
  One turn on a session that already has a history, printed to `io` as `troupe run
  --headless` prints its run, and its exit code (Decision 812). The printer starts from
  now and from the last event this client has of the session, so what the session did
  before is neither printed nor taken for the turn's end, and the message goes once it
  listens.
  """
  @spec one_turn(Client.session_id(), String.t(), IO.device()) :: non_neg_integer()
  def one_turn(sid, message, io \\ :stdio) do
    me = self()

    spec =
      {Printer,
       session_id: sid,
       target: "root",
       io: io,
       since: System.system_time(:millisecond),
       after_seq: last_seq(sid),
       on_rest: fn code -> send(me, {:quit, code}) end}

    {:ok, printer} = DynamicSupervisor.start_child(Troupe.UI.Windows, spec)

    code =
      case Client.send_input(sid, "root", message) do
        :ok ->
          wait()

        {:error, {:repairable, sentence}} ->
          fail(
            "troupe: could not send the message: #{sentence}; " <>
              "troupe resume #{sid} --repair wakes it past what its agent cannot read"
          )

        {:error, reason} ->
          fail("troupe: could not send the message: " <> reason(reason))
      end

    _ = DynamicSupervisor.terminate_child(Troupe.UI.Windows, printer)
    code
  end

  # The newest durable event this client holds of the session: a run ended by the last
  # turn's rest has every event of that turn by then, whatever its stamp says.
  defp last_seq(sid) do
    sid
    |> Client.events()
    |> Enum.map(& &1.seq)
    |> Enum.filter(&is_integer/1)
    |> Enum.max(fn -> nil end)
  end

  # Mouse reporting: `--mouse`/`--no-mouse` beats the `mouse` setting, which
  # defaults to on. Off means the terminal keeps its own click-and-drag
  # selection, at the cost of clicking tiles and wheel scrolling.
  defp mouse_opts(%{mouse: nil} = args) do
    case Troupe.Config.resolve(args.workspace) do
      {:ok, config, _layers} -> [mouse_capture: Troupe.Settings.mouse?(config)]
      # The session started, so the daemon read the files; a file this VM refuses is not
      # a reason to leave the person without a terminal UI.
      {:error, _error} -> [mouse_capture: true]
    end
  end

  defp mouse_opts(args), do: [mouse_capture: args.mouse]

  defp tui(sid, extra) do
    # `extra` first: a Keyword lookup takes the earliest match, so the caller's
    # `mouse_capture:` beats the default here.
    # The window tells the runner to quit; the UI itself knows nothing about the
    # CLI, which is what `mix troupe.xref` enforces.
    opts =
      extra ++
        [
          session_id: sid,
          name: TUI.Server.via(sid),
          mouse_capture: true,
          on_quit: &__MODULE__.quit/0
        ]

    spec = %{
      id: TUI.Server,
      start: {TUI.Server, :start_link, [opts]},
      # a crash restarts and redraws; a deliberate quit (normal exit) does not come back
      restart: :transient
    }

    case DynamicSupervisor.start_child(Troupe.UI.Windows, spec) do
      {:ok, _} ->
        wait()

      {:error, reason} ->
        fail("troupe: could not start the terminal UI (is this a TTY?): #{inspect(reason)}")
    end
  end

  defp wait do
    receive do
      {:quit, code} -> code
    end
  end

  # `troupe models`: what the providers serve, asked first when the cache is stale or
  # for another provider (root Decision 778), and always with `--refresh`; the report
  # says which it was. A session never waits for this: the daemon refreshes in the
  # background when one starts. `--json` is the same report as one object, for a program
  # (root Decision 783).
  defp models_report(args) do
    case Troupe.Config.resolve(args.workspace) do
      {:ok, cfg, _layers} -> {:ok, models_report(args, cfg)}
      {:error, error} -> {:error, Exception.message(error)}
    end
  end

  defp models_report(args, cfg) do
    %{asked: asked, reason: reason} = Troupe.LLM.Catalog.Store.ensure(cfg, force: args.refresh)
    cfg = if reason, do: Troupe.Config.load(args.workspace), else: cfg

    if args.json,
      do: Jason.encode!(Troupe.Config.models_json(cfg, asked: asked), pretty: true),
      else: Troupe.Config.describe(cfg, command: "troupe", asked: asked)
  end

  defp print({text, code}) do
    IO.write(text)
    code
  end

  defp fail(msg) do
    IO.puts(:stderr, msg)
    1
  end

  # A reason given in words is printed as it was given; any other, as the term it is.
  defp reason(reason) when is_binary(reason), do: reason
  defp reason(reason), do: inspect(reason)

  # One line a person can act on. An exit that came up through calls is told by its
  # reason and the innermost call it stopped: `exited in: GenServer.call(…)`, twice over,
  # says where it was and not why.
  defp failure(:error, error, stacktrace),
    do: :error |> Exception.normalize(error, stacktrace) |> Exception.message() |> one_line()

  defp failure(:exit, reason, _stacktrace) do
    case innermost(reason, nil) do
      {reason, nil} ->
        one_line(Exception.format_exit(reason))

      {reason, {mod, fun, args}} ->
        call = Enum.map_join(args, ", ", &inspect(&1, limit: 5, printable_limit: 80))
        one_line("#{Exception.format_exit(reason)}, in #{inspect(mod)}.#{fun}(#{call})")
    end
  end

  defp failure(:throw, value, _stacktrace), do: one_line("uncaught throw " <> inspect(value))

  defp innermost({reason, {mod, fun, args} = call}, _call)
       when is_atom(mod) and is_atom(fun) and is_list(args),
       do: innermost(reason, call)

  defp innermost(reason, call), do: {reason, call}

  defp one_line(text), do: text |> String.split(~r/\s*\R\s*/, trim: true) |> Enum.join(" ")

  # Each window gives the terminal back as it stops: the terminal UI leaves raw mode and
  # the alternate screen and shows the cursor. They are stopped, and waited for, before
  # anything is printed or the VM goes, so the shell never gets a console the UI still
  # holds.
  defp close_windows do
    for {_, pid, _, _} <- DynamicSupervisor.which_children(Troupe.UI.Windows), is_pid(pid) do
      DynamicSupervisor.terminate_child(Troupe.UI.Windows, pid)
    end

    :ok
  catch
    :exit, _ -> :ok
  end

  # Keys typed while the terminal UI was starting were meant for it, and when it never
  # came nothing read them: left in the console's input, the shell would read them as a
  # command line once troupe exits. Windows only, where the console holds them and the VM
  # reads none of them itself (`rel/vm.args.eex`).
  defp forget_typeahead do
    if match?({:win32, _}, :os.type()) and Terminal.stdout?(), do: drain(2_000, 0)
    :ok
  end

  # A poll takes one record off the console's input and answers nothing for a record that
  # is no event of its own, a Ctrl key going down before its C for one, so the input is
  # empty only after a run of empty answers, not the first.
  defp drain(0, _empty), do: :ok
  defp drain(_left, 10), do: :ok

  defp drain(left, empty) do
    case ExRatatui.poll_event(0) do
      nil -> drain(left - 1, empty + 1)
      _event -> drain(left - 1, 0)
    end
  rescue
    _ -> :ok
  end

  # Whether the command line is one that draws the terminal UI.
  defp draws?(argv), do: match?({:no_terminal, _}, needs_terminal(CLI.parse(argv), false))

  defp halt(code, draws?) do
    close_windows()
    if code != 0 and draws?, do: forget_typeahead()
    # Let stdout flush before the VM goes away.
    Process.sleep(50)
    System.halt(code)
  end
end
