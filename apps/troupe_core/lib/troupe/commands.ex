defmodule Troupe.Commands do
  @moduledoc """
  The one table of slash commands a client offers, as `commands.list` answers it
  (Decision 698).

  A client used to carry its own list — the TUI had three that had to agree, the desktop
  app none — so nothing told a person what they could type. The harness owns the table
  now: every built-in with a name, its aliases, the section it belongs to, a one-line
  summary, how it is typed, its arguments, what it needs to be available and where it
  came from. A client renders a palette from it and keeps only the code that runs each
  command; the TUI's suite holds its set of built-ins equal to this one. `troupe --help`
  prints the built-ins and `docs/user/cli-reference.md` lists them, both from this table
  (Decision 767): a built-in changed here is a page to regenerate with
  `mix troupe.cli.reference` in `clients/tui`, which CI checks.

  Agents are in the table too, in a section of their own, described by their
  definition's `description` rather than pretending to be built-ins. So are the commands
  a person or a repository writes as markdown files (`Troupe.Commands.Local`, Decision
  763), in the `custom` section with `source` `user` or `project`: a client lists them
  like any other row and runs one by asking the harness (`commands.run`), which sends its
  prompt as the session's input. Their rows carry that prompt as `body`, and a workspace's
  asks once before it is first sent while `auto_approve` is on (`run/4`, Decision 814).
  The maps are keyed by strings because they go on the wire as they are.

  `availability` is a requirement the client judges, not a verdict: `always`; `window`
  (acts on a window: the activated one, or one named as an argument); `local` (a session
  on this machine: a pod has no checkout, watcher or brief of the person's); `plane`
  (needs the client's daemon signed in to a plane, which the client asks it); `tui` (the
  terminal client's alone: leaving it, or reading a file from where it was started). A
  client shows a command it cannot run greyed, with the reason, rather than hiding it —
  that is how somebody learns the tool — except a `tui` one, which any other client
  leaves out of its palette, since there is nothing there for it to do. A `tui` row whose
  command needs more than the terminal client (`/merge` a session on this machine,
  `/dismiss` a window) says so for that client in `availabilities`, a map from a client's
  name to its own `availability`, chosen as its own words are.

  `summary` and `detail` are a client's words for the command, said so they read true in
  any of them. Where a client runs a command differently enough that the one sentence
  would name what that client has not got (a window, a directory), the row also carries
  `summaries` and `details`, maps from a client's name (`tui`, `desktop`) to its own
  sentence, and that client shows its own. A command a client takes with other arguments
  than the table's `usage` (`/hq` names a plane only in the terminal client) carries
  `usages` and `examples` the same way, an example `nil` where that client has none to
  give. `for_client/2` makes the choice for a client, of the words, the usage and the
  example, and of the `availability`.
  """

  alias Troupe.Agent.Definition
  alias Troupe.Commands.{Local, Trust}
  alias Troupe.Session.{Approvals, Log, Questions}

  require Logger

  @typedoc "One command as `commands.list` lists it."
  @type entry :: %{String.t() => term()}

  @typedoc "One argument, for completion and for the usage line."
  @type arg :: %{String.t() => term()}

  @sections ~w(session navigate workspace setup agents custom quit)

  @doc "The sections, in the order a palette shows them."
  @spec sections() :: [String.t()]
  def sections, do: @sections

  @doc """
  Every command available in a session: the built-ins, then one entry per agent in
  `agents:` (the primaries `agents.list` answers with, and on a laptop the function agents
  a command starts in a branch for their job, such as `/ask`), then, given a `workspace:`,
  the commands files define for it (`defined/1`), grouped by section in the order
  `sections/0` gives.
  """
  @spec list(keyword()) :: [entry()]
  def list(opts \\ []) do
    agents = opts |> Keyword.get(:agents, []) |> Enum.map(&agent/1)
    defined = opts |> defined() |> Enum.map(&defined_entry/1)

    Enum.flat_map(@sections, fn section ->
      Enum.filter(builtins() ++ agents ++ defined, &(&1["section"] == section))
    end)
  end

  @doc """
  The commands files define for a session in `workspace:`, the workspace's and the
  user's (`Troupe.Commands.Local`; `user_dir:` names the user's directory), less any
  whose name a built-in, an alias or one of the session's `agents:` already has. A name
  in the table is one command, and a built-in is code in each client that a person's
  fingers know: a file, which may have come with a clone, does not get to make `/merge`
  send a prompt instead. Without a workspace, none.
  """
  @spec defined(keyword()) :: [Local.command()]
  def defined(opts) do
    case Keyword.get(opts, :workspace) do
      nil ->
        []

      workspace ->
        taken = opts |> Keyword.get(:agents, []) |> taken()
        workspace |> Local.list(opts) |> Enum.reject(&shadowed?(&1, taken))
    end
  end

  @doc "The prompt a defined command sends, given what was typed after its name."
  @spec expand(Local.command(), String.t() | nil) :: String.t()
  defdelegate expand(command, arguments), to: Local

  @doc """
  Run a command a file defines in a session: send its prompt, what was typed after its
  name for `$ARGUMENTS`, as the session's input under `actor:` and `command_id:` — or ask
  first (Decision 814).

  A workspace's command asks once before it is first sent while the session answers every
  approval itself (`auto_approve`): then nothing else would ask before what its body says
  is done, and its palette row says what its frontmatter says. The question goes through
  the session's question path with the prompt as its `preview`, so any client shows and
  answers it: `allow` sends it and remembers the command as its file reads now
  (`Troupe.Commands.Trust`), `once` sends it this time, and anything else sends nothing and
  writes a `command_declined` saying how to run it later. A person's own command never
  asks, since the person wrote it, and neither does a command of a workspace on
  `trusted_workspaces` (Decision 686), since trusting it already lets its config turn
  `auto_approve` on and name what runs.

  `workspace:` is the session's; `trusted:` and `state_dir:` are its config's unless given.
  Answers `{:ok, :sent}`, or `{:ok, {:asking, call_id}}` while the question is out.
  """
  @spec run(String.t(), Local.command(), String.t() | nil, keyword()) ::
          {:ok, :sent} | {:ok, {:asking, String.t()}}
  def run(session_id, command, arguments, opts) do
    text = expand(command, arguments)

    case gate(session_id, command, opts) do
      :send ->
        send_prompt(session_id, text, opts)
        {:ok, :sent}

      {:ask, state_dir} ->
        call_id = "command-" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
        question = question(call_id, command, text)

        # From a task of its own, so the call that ran the command is answered now and the
        # question waits for whoever answers it, from whichever client.
        {:ok, _pid} =
          Task.start(fn ->
            answer = Questions.ask(session_id, question)
            answered(session_id, command, text, answer, Keyword.put(opts, :state_dir, state_dir))
          end)

        {:ok, {:asking, call_id}}
    end
  end

  defp gate(session_id, %{layer: :project} = command, opts) do
    workspace = Keyword.fetch!(opts, :workspace)

    with true <- Approvals.auto_approve?(session_id),
         {false, state_dir} <- trust(workspace, opts),
         false <- Trust.approved?(state_dir, workspace, command) do
      {:ask, state_dir}
    else
      _sent_unasked -> :send
    end
  end

  defp gate(_session_id, _command, _opts), do: :send

  # Whether the workspace is trusted and where the answers are kept, as the session's
  # config says; a caller that knows better says so.
  defp trust(workspace, opts) do
    config =
      case Troupe.Config.resolve(workspace) do
        {:ok, config, _layers} -> config
        {:error, _error} -> %Troupe.Config{}
      end

    trusted? =
      Keyword.get_lazy(opts, :trusted, fn ->
        Troupe.Config.Trust.trusted?(workspace, config.trusted_workspaces)
      end)

    {trusted?, Keyword.get(opts, :state_dir, config.state_dir)}
  end

  defp question(call_id, %{name: name} = command, text) do
    file = file_of(command)

    %{
      call_id: call_id,
      agent_path: Troupe.Session.root_path(),
      question:
        "/#{name} comes with this workspace, in #{file}, and auto_approve is on: nothing " <>
          "will ask before the tools its prompt leads to run. Send the prompt below?",
      options: [
        %{label: "deny", description: "send nothing; /#{name} asks again the next time it runs"},
        %{label: "once", description: "send it this time only"},
        %{
          label: "allow",
          description: "send it, and don't ask again in this workspace until #{file} changes"
        }
      ],
      multiple: false,
      preview: text
    }
  end

  defp answered(session_id, command, text, answer, opts) do
    case decision(answer) do
      :allow ->
        remember(command, opts)
        send_prompt(session_id, text, opts)

      :once ->
        send_prompt(session_id, text, opts)

      :deny ->
        declined(session_id, command, answer, opts)
    end
  catch
    # The session stopped while the question was out: nothing was sent, and there is no
    # log left to say so in.
    :exit, _reason -> :ok
  end

  # The words `Troupe.Session.MCP` reads for its own question, with `yes` sending this time
  # rather than remembering: free text is always an answer, and only `allow` is standing.
  defp decision({:ok, text}) when is_binary(text) do
    case text |> String.trim() |> String.downcase() do
      allow when allow in ["allow", "always", "a"] -> :allow
      once when once in ["once", "o", "yes", "y", "send"] -> :once
      _other -> :deny
    end
  end

  defp decision(_unattended), do: :deny

  defp remember(command, opts) do
    case Trust.approve(Keyword.get(opts, :state_dir), Keyword.fetch!(opts, :workspace), command) do
      :ok -> :ok
      {:error, why} -> Logger.warning("troupe: command /#{command.name}: " <> why)
    end
  end

  defp send_prompt(session_id, text, opts) do
    Troupe.send_input(
      session_id,
      text,
      :user,
      Keyword.get(opts, :actor),
      Keyword.take(opts, [:command_id])
    )
  end

  defp declined(session_id, %{name: name} = command, answer, opts) do
    reason =
      case answer do
        {:error, :unattended} ->
          "/#{name} was not sent: nobody can answer in this session, and while auto_approve " <>
            "is on a workspace's command asks before it is first sent. Run it where somebody " <>
            "can answer, or with auto_approve off, where each tool call it leads to asks instead."

        _answer ->
          "/#{name} was not sent. Run /#{name} again to be asked again; allow sends it from " <>
            "then on without asking, until #{file_of(command)} changes."
      end

    data =
      case Keyword.get(opts, :command_id) do
        nil -> %{"name" => name, "reason" => reason}
        command_id -> %{"name" => name, "reason" => reason, "command_id" => command_id}
      end

    Log.append(session_id, Troupe.Session.root_path(), :command_declined, data)
  end

  defp taken(agents) do
    builtins()
    |> Enum.flat_map(&[&1["name"] | &1["aliases"]])
    |> Enum.concat(Enum.map(agents, & &1.name))
    |> MapSet.new()
  end

  defp shadowed?(command, taken) do
    if MapSet.member?(taken, command.name) do
      Logger.warning(
        "troupe: skipping command #{command.path}: /#{command.name} is a built-in's or an agent's"
      )

      true
    else
      false
    end
  end

  @doc "The built-in commands alone, in section order."
  @spec builtins() :: [entry()]
  def builtins do
    [
      entry("new", "session", "Start a fresh session here, without leaving the client",
        usage:
          "/new [--private | --remote PROFILE | --only-me | --branch] [--throwaway | --persistent] [--sensitive] [--repo OWNER/NAME[@REF]]...",
        args: [arg("flags", false, "text")],
        detail:
          "Opens the new-session screen and the session takes the screen; the one you " <>
            "left keeps running, stays in /sessions, and /back returns to it. The message " <>
            "comes first; under it one sentence says where it runs, the folder or the " <>
            "profile, and the agent, each a chip Tab and the arrows reach and Enter opens. " <>
            "The profile is the last used with room, else the first with room, and a line " <>
            "says why. @profile, #agent, /local and /platform in the message set those and " <>
            "are taken out of it. Enter starts (a full profile queues, and the wait is " <>
            "shown; Esc goes back to the form and the start goes on); Ctrl-J is a new " <>
            "line; Tab reaches the recent sessions, where Enter or 1-3 sets the chips " <>
            "like one. --private and --remote PROFILE set the chips; --only-me starts it " <>
            "on the platform as yours alone until you invite people (with --remote " <>
            "PROFILE too), on the team's profile all the same; --throwaway or --persistent " <>
            "says how long it lasts, with any of those (/lifespan); --sensitive starts it on " <>
            "the platform sensitive from its start, which nothing clears (/sensitive); " <>
            "and --branch forks the one on screen at once: a session of its own that starts " <>
            "from this conversation as it stands. --repo OWNER/NAME[@REF], as often as " <>
            "you like, starts it on the platform on those GitHub repositories, which the " <>
            "team lists and the profile allows: the first at the workspace's root, each " <>
            "other in OWNER/NAME.",
        example: "/new --branch"
      ),
      entry("cancel", "session", "Stop the agent mid-turn",
        summaries: %{"tui" => "Stop a branch mid-turn and remove its window"},
        usage: "/cancel [window]",
        args: [window()],
        availability: "window",
        detail:
          "Stops the agent where it is in its turn; the session stays, and the next message " <>
            "starts a new turn.",
        details: %{
          "tui" =>
            "Stops the agent in the activated window, or in the one named by its tile " <>
              "number or path, and removes the window; a worktree Troupe made for it goes too."
        },
        example: "/cancel 2"
      ),
      entry("dismiss", "session", "Let go of a window",
        usage: "/dismiss [window]",
        args: [window()],
        availability: "tui",
        availabilities: %{"tui" => "window"},
        detail:
          "Closes the activated window, or the one named: a branch's window closes for " <>
            "good and its session stays in the daemon, where /sessions still lists it. " <>
            "This session's own window stays; /back, /sessions or /new leave the session.",
        example: "/dismiss 3"
      ),
      entry("merge", "session", "Land a worktree branch on the checkout",
        usage: "/merge [window]",
        args: [window()],
        availability: "tui",
        availabilities: %{"tui" => "local"},
        detail:
          "Commits whatever the branch left uncommitted, merges its branch into the " <>
            "checkout with a merge commit, and removes the worktree and the window. A merge " <>
            "git cannot complete is left for you to resolve. Tab completes the branches that " <>
            "have finished.",
        example: "/merge 2"
      ),
      entry("discard", "session", "Throw a worktree branch away",
        usage: "/discard [window]",
        args: [window()],
        availability: "tui",
        availabilities: %{"tui" => "local"},
        detail:
          "Removes the branch's worktree and deletes its branch, uncommitted work " <>
            "included, and closes the window.",
        example: "/discard 2"
      ),
      entry("compact", "session", "Compact the conversation now, to make room",
        detail:
          "Summarises the older part of the session's conversation now, between turns, and " <>
            "keeps the last few messages as they are, as the session does on its own when " <>
            "the context window fills. Use it before a turn that will read a lot. Refused " <>
            "while a turn runs, and while there is too little to compact."
      ),
      entry("effort", "session", "Set or show how hard the model reasons",
        usage: "/effort [none|minimal|low|medium|high|xhigh|max|default]",
        args: [arg("level", false, "text")],
        detail:
          "Sets the session's reasoning effort from the next turn, and a resumed session " <>
            "keeps it; /effort default takes the model's own setting back, and /effort " <>
            "alone says the effort in force, where it comes from and the limit. A change " <>
            "can cost the cached prompt once.",
        example: "/effort high"
      ),
      entry("temperature", "session", "Set or show the model's temperature",
        usage: "/temperature [0..1|off]",
        args: [arg("value", false, "text")],
        detail:
          "Sets the session's temperature, 0 to 1, from the next turn, on a model that " <>
            "takes one; /temperature off drops it and /temperature alone says the value. " <>
            "A model that reasons takes none.",
        example: "/temperature 0.2"
      ),
      entry("goal", "session", "Set, show or clear the session's goal",
        usage: "/goal [text | clear]",
        args: [arg("text", false, "text")],
        detail:
          "Every later turn works towards the goal and the status line shows it. /goal " <>
            "alone shows it, /goal clear clears it.",
        example: "/goal make the suite green"
      ),
      entry("loop", "session", "Work towards the goal on its own",
        usage: "/loop [n | stop]",
        args: [arg("iterations", false, "text")],
        detail:
          "Runs turn after turn, up to n (the config's loop_max_iterations without one), " <>
            "until the agent says the goal is met or something stops it; the status line " <>
            "shows loop 2/10 and /loop stop stops it. Needs a goal.",
        example: "/loop 10"
      ),
      entry(
        "steer",
        "session",
        "Offer this session to the plane, to steer it from another device",
        usage: "/steer [on [yes | PERSON[:observe] ...] | off]",
        args: [arg("verb", false, "text"), arg("people", false, "text")],
        availability: "local",
        detail:
          "Offers the session to the plane you are signed in to: you can then follow and " <>
            "steer it from the desktop app or the console on another device, and so can " <>
            "each person named, by email, who may steer it, or only follow it with " <>
            ":observe. This computer keeps one connection to the plane while it is offered " <>
            "and nothing listens here; your rules and approvals hold for every prompt. " <>
            "/steer off withdraws it and ends every remote view at once; /steer alone " <>
            "says whether it is offered and who is steering. A private session is asked " <>
            "about first, since while it is offered what it says passes through the plane " <>
            "unsealed: /steer on yes offers it, to the people invited into it with control, " <>
            "and /steer off makes it sealed only again.",
        example: "/steer on bea@example.com cy@example.com:observe"
      ),
      entry("invite", "session", "Invite a person into this session by name",
        usage: "/invite [PERSON [observe | control]]",
        args: [arg("person", false, "text"), arg("role", false, "text")],
        detail:
          "Invites a person, by email, to follow this session (observe, the default) or " <>
            "steer it (control): they see it in their list in the desktop app and in the " <>
            "console under Look up → Sessions, and act in it under its own rules. " <>
            "A pod session is invited at " <>
            "the plane, and only somebody its profile's teams cover may be; a private one " <>
            "from this computer, which puts its key in their own slot at the key manager, " <>
            "where the plane cannot read it, and somebody invited to steer it does so while " <>
            "you offer it (/steer on). /invite alone says whom it is shared with. A session " <>
            "on this computer alone is offered instead (/steer on).",
        example: "/invite bea@example.com control"
      ),
      entry("uninvite", "session", "Take an invitation into this session back",
        usage: "/uninvite PERSON",
        args: [arg("person", true, "text")],
        detail:
          "Ends every way the invitation let them in: their open views close. A private " <>
            "session is sealed from then on under a new key they are never given; what they " <>
            "read before stays read, since an invitation cannot be taken back for what it " <>
            "already showed.",
        example: "/uninvite bea@example.com"
      ),
      entry("share", "session", "Give this session to its team, or take it back",
        usage: "/share [team | me]",
        args: [arg("to", false, "text")],
        detail:
          "Its owner's to do, for a session on the platform. /share team gives it to the " <>
            "team it runs for: everyone on the team can open it, and steer it where the " <>
            "team allows. /share me takes it back: only you and the people you invited can " <>
            "open it, and the invitations stay as they were. /share alone says whose it is.",
        example: "/share team"
      ),
      entry("lifespan", "session", "Say how long this session lasts, or change it",
        usage: "/lifespan [throwaway | normal | persistent]",
        args: [arg("lifespan", false, "text")],
        detail:
          "Its owner's to do. Throwaway is erased a day after it goes quiet, unless it is " <>
            "awake, waits on you or is kept at the top; normal stays until you erase it; " <>
            "persistent is kept until you erase it, and nothing else clears it away. " <>
            "/lifespan alone says which this session is.",
        example: "/lifespan persistent"
      ),
      entry("sensitive", "session", "Say whether this session is sensitive, or make it so",
        usage: "/sensitive [y]",
        args: [arg("yes", false, "text")],
        availability: "tui",
        detail:
          "For a session on the platform, its owner's to do, and one-way: nothing clears " <>
            "it. A sensitive session's profile refuses what would take what it read out of " <>
            "it, such as publishing or fetching a page, and says who it may be shared with. " <>
            "A call the profile names makes a session sensitive by itself; /sensitive alone " <>
            "says whether this one is, and asks first; /sensitive y marks it.",
        example: "/sensitive y"
      ),
      entry("proposal", "session", "Answer what Troupe proposed in this session",
        usage: "/proposal [yes [now] | later | never]",
        args: [arg("answer", false, "text")],
        availability: "tui",
        detail:
          "For a session on the platform, its owner's to answer. When a report built from " <>
            "live data is published, Troupe may propose to rerun it on a schedule. /proposal " <>
            "alone says what is open; /proposal yes turns the rerun on as you, on your " <>
            "budget, with the schedule and prompt it drafted; /proposal yes now also runs it " <>
            "once, to check it; /proposal later leaves it for " <>
            "this session; /proposal never stops it being proposed for that report again.",
        example: "/proposal yes"
      ),
      entry("bundle", "session", "Say which configuration this session runs on, or update it",
        usage: "/bundle [update]",
        args: [arg("verb", false, "text")],
        availability: "tui",
        detail:
          "For a session on the platform: the bundle version it is pinned to, and the one " <>
            "its channel would start a session on now where that is newer. /bundle update " <>
            "moves it there, its owner's to do: at once when its agent is at rest, and when " <>
            "the agent is done otherwise; the conversation stays, and tools, skills and " <>
            "servers are the new version's.",
        example: "/bundle update"
      ),
      entry("repo", "session", "List this session's GitHub repositories, or attach or take one off",
        usage: "/repo [add OWNER/NAME[@REF] | remove OWNER/NAME]",
        args: [arg("verb", false, "text")],
        availability: "tui",
        detail:
          "For a session on the platform: each repository it holds, where its clone is, " <>
            "and its branch and draft pull request. /repo add attaches one the team lists, " <>
            "which its pod clones into OWNER/NAME without a restart, within the profile's " <>
            "cap; /repo remove takes one off, its directory deleted and its tokens revoked, " <>
            "refused while a push on it is going. Both are its owner's to do, and the agent " <>
            "is told.",
        example: "/repo add example-org/docs@main"
      ),
      entry(
        "archive",
        "session",
        "Archive this session: hide it from the session list, for everyone who sees it",
        usage: "/archive",
        detail:
          "Its owner's to do. The session goes to sleep and leaves the session list, yours " <>
            "and your team's, and is kept whole: its conversation, its workspace and its " <>
            "files. Anybody who could open it still can, from the archived sessions; " <>
            "working in it again does not bring it back. /unarchive does.",
        example: "/archive"
      ),
      entry("unarchive", "session", "Unarchive this session: put it back in the session list",
        usage: "/unarchive",
        detail:
          "Its owner's to do. The session is back in the session list for everyone who " <>
            "sees it, where it was before it was archived.",
        example: "/unarchive"
      ),
      entry("rename", "session", "Rename this session: the name the session list shows",
        usage: "/rename <name>",
        args: [arg("name", true, "text")],
        detail:
          "Its owner's to do. The name is the session's, for everyone who sees it, and at " <>
            "most 200 bytes.",
        usages: %{"desktop" => "/rename [name]"},
        details: %{
          "desktop" =>
            "Its owner's to do. Without a name, the title in the head becomes a field: Enter " <>
              "keeps what is typed, an empty one takes the name off, Esc leaves it as it was."
        },
        example: "/rename Fix the parser"
      ),
      entry("keep", "session", "Keep this session at the top of the session list",
        aliases: ["pin"],
        usage: "/keep [off]",
        args: [arg("off", false, "text")],
        detail:
          "Its owner's to do. Kept, it is listed first, for everyone who sees it; how long " <>
            "it lasts is /lifespan's. /keep off lets it go from the top.",
        example: "/keep"
      ),
      entry("agent", "session", "Move a session whose agent is gone to one its profile offers",
        usage: "/agent [name]",
        args: [arg("name", false, "text")],
        availability: "tui",
        availabilities: %{"tui" => "plane"},
        detail:
          "For a session on the platform that its profile stopped offering the agent of, so " <>
            "it is read-only. Alone it says which agent is gone and lists the ones to move " <>
            "it to; with one of them it moves the session there, its owner's to do, and " <>
            "wakes it as that agent.",
        example: "/agent build"
      ),
      entry("retry", "session", "Try waking a session its pods could not wake now",
        usage: "/retry",
        availability: "tui",
        availabilities: %{"tui" => "plane"},
        detail:
          "For a session on the platform whose pods could not wake it, which the status " <>
            "line says with what failed, how many times and when the platform tries next. " <>
            "It tries now, and the wait between tries starts over. A session parked " <>
            "read-only for it is not tried again.",
        example: "/retry"
      ),
      entry("sessions", "navigate", "Your sessions, newest first",
        aliases: ["resume"],
        usage: "/sessions [archived | n | id]",
        args: [arg("session", false, "text")],
        detail: "The list of your sessions; this one carries on while you look.",
        details: %{
          "tui" =>
            "Enter switches the window to one; /resume 2 or /resume <id> goes straight there. " <>
              "/sessions archived lists the archived ones: Enter opens one, u unarchives it."
        },
        example: "/resume 2"
      ),
      entry("back", "navigate", "Go back to the session you were in before",
        usage: "/back",
        detail:
          "Returns to the session you left with /new, /resume or HQ; /back again comes " <>
            "back here. One step: /sessions lists the rest."
      ),
      entry("hq", "navigate", "HQ: a plane's teams, profiles and sessions",
        aliases: ["remote"],
        usage: "/hq [plane]",
        args: [arg("plane", false, "text")],
        detail:
          "This machine's own sessions are listed alongside. Names a plane by URL; " <>
            "without one, the plane this machine is logged in to.",
        summaries: %{"desktop" => "Every session you can open: the plane's and this computer's"},
        details: %{
          "desktop" =>
            "Opens the sessions list, where the plane's sessions you can see, by team and " <>
              "profile, are listed alongside this computer's own."
        },
        # The desktop app is signed in to one plane and takes no address here.
        usages: %{"desktop" => "/hq"},
        examples: %{"desktop" => nil},
        example: "/hq https://troupe.example"
      ),
      entry("observer", "navigate", "The agent tree: every branch and subagent",
        aliases: ["agents-tree", "tree"],
        usage: "/observer",
        availability: "tui",
        detail: "Each with its state, worktree and tokens; Enter opens the agent's transcript."
      ),
      entry("files", "navigate", "The session's files, live",
        usage: "/files",
        detail:
          "Enter opens a file, ← goes up, r reloads; a change the session makes reloads " <>
            "the listing by itself."
      ),
      entry("scratch", "navigate", "The documents an agent showed you beside the chat",
        usage: "/scratch [name]",
        args: [arg("name", false, "text")],
        detail:
          "Plans, reports and tables the agent put on the session's scratchpad with show; " <>
            "Enter opens one, and a newer version reads itself again.",
        example: "/scratch plan.md"
      ),
      entry("detail", "navigate", "How much of a transcript is open: quiet, tools or everything",
        usage: "/detail [quiet | tools | everything]",
        args: [arg("level", false, "text")],
        detail:
          "Quiet shows a turn's answer with its working one strip above it; tools lists the " <>
            "steps, each shut to one line; everything collapses nothing. For this session's screen; the " <>
            "transcript.detail setting is the default.",
        example: "/detail everything"
      ),
      entry("upload", "workspace", "Send a local file into the session's workspace",
        usage: "/upload <path>",
        args: [arg("path", true, "file")],
        availability: "tui",
        detail:
          "The file is read on this machine and written to session:/<name>, the directory " <>
            "the session works in. Any file: text goes as text, anything else (a zip, a " <>
            "picture) as its bytes, up to three quarters of what the session's server takes " <>
            "in one message. On the platform that is the session's own, gone when it is " <>
            "erased, and a worker never sees this machine's disk. In a local session it is " <>
            "the checkout: git sees the file, other sessions there see it, and erasing the " <>
            "session leaves it.",
        example: "/upload notes.md"
      ),
      entry("save", "workspace", "Save a file of the session's workspace on this machine",
        usage: "/save <path> [to]",
        args: [arg("path", true, "text"), arg("to", false, "file")],
        detail:
          "The file is read where the session runs, a workspace on the platform as much as a local " <>
            "checkout, and written on this machine: at `to`, in it when it is a directory, or " <>
            "under its own name where the terminal started. What a file an agent made for you " <>
            "says to run when the session is on the platform.",
        example: "/save report.md ~/Documents"
      ),
      entry("publish", "workspace", "Publish a page, a document or a file for others to read",
        usage:
          "/publish <path> [private | organisation] [--team <name>]... [--owner me | team]",
        args: [
          arg("path", true, "file"),
          arg("visibility", false, "text"),
          arg("team", false, "text"),
          arg("owner", false, "text")
        ],
        availability: "plane",
        detail:
          "The file is read on this machine and published on your Troupe plane as an artifact, " <>
            "as the person this computer's daemon is signed in as: a page (.html), a Markdown " <>
            "document (.md) or any other file. Read by you alone unless you say otherwise: " <>
            "--team for each team that reads it, organisation for everyone; served from a host " <>
            "that can reach nothing of yours. It is yours unless --owner team makes it the one " <>
            "team's named. Teams and people are changed later from the artifact's Access menu " <>
            "in the desktop app or the console, and a new version keeps them. A page with " <>
            "stylesheets or scripts of its own is an " <>
            "agent's to publish, with publish_artifact.",
        example: "/publish report.html organisation"
      ),
      entry("artifacts", "workspace", "What is published for you, by who can see it",
        usage: "/artifacts",
        availability: "plane",
        detail:
          "Everything published for you: for everyone at your organisation, your teams, shared " <>
            "with you through a link, and only you, newest first, a version you have not opened " <>
            "here marked new. Enter opens one in the browser, v another version of it, m reads a " <>
            "Markdown one here; p publishes a file of the workspace and l copies a view link to " <>
            "one of yours.",
        example: "/artifacts"
      ),
      entry("profiles", "workspace", "The profiles you may use, and what each gives a session",
        usage: "/profiles",
        availability: "plane",
        detail:
          "Every profile on your Troupe plane you may start a session on, one line each: how " <>
            "many agents it offers, its MCP servers, the hosts it reaches and how many sessions " <>
            "run on it of those it has room for. Enter opens what one gives a session, as " <>
            "/profile does.",
        example: "/profiles"
      ),
      entry("profile", "workspace", "What a profile gives a session, before you start one",
        usage: "/profile <name>",
        args: [arg("name", true, "text")],
        availability: "plane",
        detail:
          "What the plane gives a session of yours on the profile: the agents it offers and " <>
            "those not there, with why; the tool rules and each MCP server, with whose access it " <>
            "runs (as you, once you connect it; as the profile; as the profile's own identity); " <>
            "the model; the hosts it reaches; its limits and budgets; and which of your teams it " <>
            "runs under. What the plane does not say is shown as not said. q or Esc closes it.",
        example: "/profile code"
      ),
      entry("notifications", "workspace", "What your platform tells you of, and where",
        usage: "/notifications",
        availability: "tui",
        detail:
          "What you chose to hear of from your Troupe plane, read from it: each event (waiting " <>
            "for you, a turn ended, a loop stopped, a trigger's run ended or failed) on each " <>
            "channel you may choose: an app of yours that is open, your browsers, and the chat " <>
            "channels your administrator offers, where they do. Read-only: you change " <>
            "it on the Notifications page of the desktop app or the web app, which keeps it " <>
            "with your account. q or Esc closes it.",
        example: "/notifications"
      ),
      entry("connections", "workspace", "The accounts your platform sessions act as you at",
        usage: "/connections",
        availability: "tui",
        detail:
          "Every server on your platform profiles that acts as you: whether you have " <>
            "connected it and since when, and which of your triggers use it, read from your " <>
            "Troupe plane. x twice removes a connection, every version of what you gave. A " <>
            "value is never shown. The servers this computer runs are /mcp's. q or Esc closes it.",
        example: "/connections"
      ),
      entry("triggers", "workspace", "List your triggers, and how each stands",
        usage: "/triggers",
        availability: "tui",
        detail:
          "From a session on the platform. Each rerun you turned on with /proposal yes and " <>
            "each prompt of yours you put on a schedule with /trigger new, in every team of " <>
            "yours: whether it is on and when it runs next, how its last run went, and what " <>
            "a run may spend; each is marked a rerun of a session or a prompt of yours. " <>
            "They run as you, on your " <>
            "budget, so they are yours to switch off and remove: /trigger does it.",
        example: "/triggers"
      ),
      entry("trigger", "workspace", "Make, change or run a trigger of yours",
        usage: "/trigger new | edit|runs|run|off|on|remove NAME",
        args: [arg("verb", true, "text"), arg("name", false, "text")],
        availability: "tui",
        detail:
          "From a session on the platform. /trigger new opens a trigger of your own in your " <>
            "editor: its name, team, profile and agent, the schedule (five fields of cron, " <>
            "UTC), a run's budget in dollars, what it may do unasked of what the profile " <>
            "allows, and under a line of dashes what each run is asked; save and close and it " <>
            "is made, under the rules a proposed rerun runs by: as you, on your budget, each " <>
            "run asking you to review it. /trigger edit NAME opens one you put the same way. " <>
            "/trigger runs NAME lists its newest ten runs, each with how it ended, the calls " <>
            "Troupe counted and what the agent reported. " <>
            "/trigger run NAME runs one now, without waiting for its time: one ordinary run " <>
            "of it, not while it is off or a run of it is still going. " <>
            "/trigger off stops one running until /trigger on; /trigger remove takes it away " <>
            "for good, its runs' sessions staying, and frees one of the five you may hold in " <>
            "a team. NAME is its name, or TEAM/NAME where two teams have one. Anybody else's " <>
            "trigger is a team admin's to change.",
        example: "/trigger new"
      ),
      entry("schedules", "workspace", "The schedules on this computer, and how each last ran",
        usage: "/schedules [name]",
        args: [arg("name", false, "text")],
        availability: "tui",
        detail:
          "The prompts this computer's daemon starts a session on at the times a cron says " <>
            "(five fields, UTC), while it is up: whether each is on and when it runs next, " <>
            "where it works and what it may do unasked, what a run may spend and how many turns " <>
            "it takes, and how its last run ended. /schedules NAME opens the session of NAME's " <>
            "last run. troupe schedule adds, switches, removes and runs one from a terminal; the " <>
            "desktop app's Schedules page does the same. A schedule fires only while the daemon " <>
            "is up: troupe daemon login on keeps it up from login.",
        example: "/schedules nightly"
      ),
      entry("copy", "workspace", "Copy a transcript to the clipboard",
        usage: "/copy [window]",
        args: [window()],
        availability: "window",
        detail:
          "The activated window's transcript, or tile n's; a mouse selection in the pane " <>
            "copies on release.",
        example: "/copy 2"
      ),
      entry("memory", "workspace", "What the troupe remembers for you, and the project brief",
        usage: "/memory [facts | refresh | forget]",
        args: [arg("action", false, "text")],
        detail:
          "/memory lists what every new session of yours starts knowing, entry by entry: in " <>
            "effect for each of your teams, and for everyone at your organisation, each team and " <>
            "only you, where you add, edit and forget your own. The project brief is made of " <>
            "facts, each anchored on the files it was read from; /memory facts lists them by " <>
            "kind and forgets one, /memory refresh asks the librarian to re-verify and rewrite " <>
            "them, /memory forget deletes the whole brief.",
        example: "/memory refresh"
      ),
      entry(
        "context",
        "workspace",
        "Every instruction file and rule, why each is in or left out, and its share of the budget",
        usage: "/context",
        detail:
          "The files the next turn's system prompt is read from: your own AGENTS.md, the " <>
            "repository's, one in each directory down to the workspace and to the files " <>
            "the conversation worked on, the files they import with @path, the " <>
            "repository's rules in .troupe/rules (always, or once a matching file is read " <>
            "or edited), and the project brief, each with its scope, size and share of the " <>
            "budget; and every " <>
            "file left out, with why: another tool's file (CLAUDE.md, GEMINI.md, " <>
            "copilot-instructions.md, Cursor's rules), which troupe onboard brings in, a " <>
            "Copilot file below the root, a file outside the repository or one that can't " <>
            "be read, an import not followed, a rule whose files haven't been touched or " <>
            "that only describes itself."
      ),
      entry("watch", "workspace", "Toggle watch mode: act on AI! and AI? comments",
        usage: "/watch",
        availability: "local",
        detail:
          "A comment ending in AI! starts a quick branch in this checkout and AI? an answer " <>
            "one; their writes ask first. One session per workspace watches at a time."
      ),
      entry("settings", "setup", "Settings, and the keys and concepts worth knowing",
        usage: "/settings",
        detail:
          "Every tweakable setting with its value and what it does; a change is written " <>
            "to the config file that owns it."
      ),
      entry("models", "setup", "Pick the default model from every model Troupe detected",
        aliases: ["model"],
        usage: "/models",
        detail: "The settings page opened on the default model, with its menu up."
      ),
      entry("unlink", "setup", "Stop using your account here: unlink this computer's daemon",
        usage: "/unlink [yes]",
        args: [arg("confirm", false, "text")],
        detail:
          "Sessions started here are recorded under the account the daemon is linked to. " <>
            "/unlink says who that is and what unlinking drops: the link, the platform's " <>
            "token and the daemon's own sign-in, and its copy of your organisation's " <>
            "memory; private sessions stop being sealed until their owner links again. " <>
            "The sessions stay, and so does the key this computer trusts the platform's " <>
            "word by. /unlink yes does it, and whoever this terminal is signed in as, if " <>
            "somebody else, is linked instead: how a second person on this login takes " <>
            "the daemon over.",
        example: "/unlink yes"
      ),
      entry("mcp", "setup", "Your MCP servers: each one's layer, state, tools and errors",
        usage: "/mcp [import|link|remove|check|add|try|secret <target>] [--workspace]",
        args: [arg("verb", false, "text"), arg("target", false, "path")],
        detail:
          "Servers from your mcp.json, the workspace's .troupe/mcp.json and the bundle. " <>
            "import copies a .mcp.json, link reads it in place, remove and check take a " <>
            "server name; add <name> writes one (flags such as --env K=V, --header K=V and " <>
            "--oauth, then a URL or a command and its arguments) and try runs it once " <>
            "without keeping it; secret <name> <KEY> asks for a value and keeps it in the " <>
            "keychain; --workspace writes the workspace's file.",
        example: "/mcp import .mcp.json"
      ),
      entry("skills", "setup", "Your skills: each one's layer, description and source",
        usage: "/skills [import|link|remove <target>] [--workspace]",
        args: [arg("verb", false, "text"), arg("target", false, "path")],
        detail:
          "Skills from your skills/ directory, the workspace's .troupe/skills/ and the " <>
            "bundle; import copies a directory of skills, link reads it in place.",
        example: "/skills link ~/.claude/skills"
      ),
      entry("help", "setup", "Every command, what it does and how to type it",
        aliases: ["?"],
        usage: "/help",
        detail:
          "Type to filter by name, alias or description; ↑↓ move, Enter runs, Tab puts " <>
            "the command on the line, Esc closes. / on an empty line opens it too."
      ),
      entry("agents", "agents", "Read, copy, create, edit and delete the agents",
        usage: "/agents",
        detail:
          "The agent picker that Ctrl-N and Tab open, with every agent, subagents too, " <>
            "each with where it comes from (Shipped, Your organisation's, Yours or This " <>
            "repository's), its mode, model and tools, whether it is read-only and what " <>
            "it stands in for; Enter reads its whole instruction and b starts a branch on " <>
            "it. An edit (e) opens your editor and is checked and saved by the daemon into " <>
            "your agents/ or the repository's .troupe/agents/; c copies one into a layer, " <>
            "n makes a new agent from the one selected (a built-in or your organisation's " <>
            "too), x deletes a copy. A save comes back to the picker on what was saved. " <>
            "Each is a command of its own, below, and Tab in a window switches the agent " <>
            "it runs."
      ),
      entry("worktree", "agents", "Run the default agent on a branch in a worktree of its own",
        usage: "/worktree [name:] <prompt>",
        args: [prompt()],
        availability: "tui",
        availabilities: %{"tui" => "local"},
        detail:
          "/worktree <prompt> works in a fresh worktree, to /merge or /discard later; " <>
            "/worktree <name>: <prompt> in a Troupe worktree of that name, created the first " <>
            "time and reused after; /worktree <existing> <prompt> in one you checked out " <>
            "(Tab completes them).",
        example: "/worktree fix the flaky test"
      ),
      # A workflow runs on `orchestrate`, so it is a command of its own rather than an
      # agent's row: there is no `workflow` agent to list.
      entry(
        "workflow",
        "agents",
        "Run a workflow's steps through subagents, in a worktree of its own",
        usage: "/workflow [name:] <task>",
        args: [prompt()],
        availability: "local",
        detail:
          "/workflow <task> runs the bundled pipeline (understand, plan, implement, test, " <>
            "document, verify) on orchestrate, which delegates each step to the subagent " <>
            "that owns it and edits nothing itself; /workflow <name>: <task> runs the steps " <>
            "of .troupe/workflows/<name>.json instead. The branch is to /merge or /discard " <>
            "later.",
        example: "/workflow release: cut 1.2"
      ),
      entry("quit", "quit", "Leave the terminal client; the session carries on",
        aliases: ["exit", "q"],
        usage: "/quit",
        availability: "tui",
        detail:
          "Sessions live in the daemon, so nothing stops; troupe resume comes back to " <>
            "this one. Ctrl-C twice does the same."
      )
    ]
  end

  # An agent is a command that starts a branch on it. Its summary is the first line of
  # the definition's description, so a long one still reads as one row.
  defp agent(%Definition{name: name, description: description}) do
    description = description || ""

    entry(name, "agents", description |> String.split("\n", parts: 2) |> hd() |> String.trim(),
      usage: "/#{name} <prompt>",
      args: [prompt()],
      availability: "local",
      source: "agent",
      detail: String.trim(description)
    )
  end

  # A command a file defines is summarised by its description, or by its prompt's first
  # line where it has none, and says which file it is, since that is where to change it.
  # It takes what follows its name when its file says so, and never insists on it.
  defp defined_entry(command) do
    summary = first_line(command.description) || first_line(command.body)
    described = if command.description == "", do: summary, else: command.description

    {usage, args} =
      cond do
        command.hint -> {"/#{command.name} #{command.hint}", [arguments()]}
        Local.takes_arguments?(command) -> {"/#{command.name} [arguments]", [arguments()]}
        true -> {"/" <> command.name, []}
      end

    command.name
    |> entry("custom", summary,
      usage: usage,
      args: args,
      source: Atom.to_string(command.layer),
      detail: "#{described}\n\nFrom #{file_of(command)}."
    )
    # What it sends, as its file has it (Decision 814): its description is the file's
    # say-so, and a palette shows the prompt itself before it first runs.
    |> Map.put("body", command.body)
    |> put_agent(command)
  end

  # The agent its file says it runs on, where it names one: what a branch started for it
  # runs on (TUI Decision 155).
  defp put_agent(entry, %{agent: agent}) when is_binary(agent), do: Map.put(entry, "agent", agent)
  defp put_agent(entry, _command), do: entry

  # Where a command is changed: a workspace's by its place in the repository, a person's
  # in full.
  defp file_of(%{layer: :project, path: path}),
    do: Troupe.Paths.display(Path.join([".troupe", "commands", Path.basename(path)]))

  defp file_of(%{path: path}), do: Troupe.Paths.display(path)

  defp first_line(text),
    do: text |> String.split("\n") |> Enum.map(&String.trim/1) |> Enum.find(&(&1 != ""))

  @doc """
  The rows as `client` shows them: each row's `summary`, `detail`, `usage`, `example` and
  `availability` replaced by the client's own where `summaries`, `details`, `usages`,
  `examples` or `availabilities` has one for it (`"tui"`, `"desktop"`), and the neutral
  one kept where it has none. A client's own usage keeps only the `args` it names, and its
  example may be `nil`, none. A row from a harness before the maps, which has neither, is
  as it was.
  """
  @spec for_client([entry()], String.t()) :: [entry()]
  def for_client(entries, client) do
    Enum.map(entries, fn entry ->
      entry
      |> own(client, "summaries", "summary")
      |> own(client, "details", "detail")
      |> own_usage(client)
      |> own_example(client)
      |> own(client, "availabilities", "availability")
    end)
  end

  defp own(entry, client, map, key) do
    case entry do
      %{^map => %{^client => text}} when is_binary(text) -> Map.put(entry, key, text)
      _neutral -> entry
    end
  end

  defp own_usage(%{"usages" => %{} = usages} = entry, client) do
    case Map.fetch(usages, client) do
      {:ok, usage} when is_binary(usage) ->
        named? = &String.contains?(usage, &1["name"])
        %{entry | "usage" => usage, "args" => Enum.filter(entry["args"], named?)}

      _neutral ->
        entry
    end
  end

  defp own_usage(entry, _client), do: entry

  defp own_example(%{"examples" => %{} = examples} = entry, client) do
    case Map.fetch(examples, client) do
      {:ok, example} when is_binary(example) or is_nil(example) ->
        Map.put(entry, "example", example)

      _neutral ->
        entry
    end
  end

  defp own_example(entry, _client), do: entry

  defp entry(name, section, summary, opts) do
    %{
      "name" => name,
      "aliases" => Keyword.get(opts, :aliases, []),
      "section" => section,
      "summary" => summary,
      "usage" => Keyword.get(opts, :usage, "/" <> name),
      "args" => Keyword.get(opts, :args, []),
      "availability" => Keyword.get(opts, :availability, "always"),
      "source" => Keyword.get(opts, :source, "builtin"),
      "detail" => Keyword.get(opts, :detail, summary),
      "example" => Keyword.get(opts, :example)
    }
    |> put_given("summaries", Keyword.get(opts, :summaries))
    |> put_given("details", Keyword.get(opts, :details))
    |> put_given("usages", Keyword.get(opts, :usages))
    |> put_given("examples", Keyword.get(opts, :examples))
    |> put_given("availabilities", Keyword.get(opts, :availabilities))
  end

  # A client's own words go on the wire only where a row has them.
  defp put_given(entry, _key, nil), do: entry
  defp put_given(entry, key, words), do: Map.put(entry, key, words)

  defp arg(name, required?, kind), do: %{"name" => name, "required" => required?, "kind" => kind}
  defp window, do: arg("window", false, "window")
  defp prompt, do: arg("prompt", true, "text")
  defp arguments, do: arg("arguments", false, "text")
end
