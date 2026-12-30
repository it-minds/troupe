defmodule Troupe.Client.Daemon do
  @moduledoc """
  `Troupe.Client` over the local daemon.

  A session on this machine runs in `troupe-daemon` — or in the daemon this process
  embeds when none answers (`Troupe.Client.Daemon.Link`) — and the TUI reaches it the way
  it reaches a worker pod: the daemon's loopback WebSocket, one `Troupe.Remote.Worker`
  per attached session, the same `Troupe.Remote.Translate` at the edge. Nothing here
  calls the harness in-process; if the TUI can do something, any protocol client can.

  Fleet-level calls — listing, creating and opening sessions, the agents a workspace
  offers, its worktrees — go through the link's own connection to the daemon.

  A **branch** — `/build fix the test` typed on this session's screen — is a session of
  its own in the daemon (decision 7.3 b), created with `parent` set to this one and in
  its own worktree when the checkout is busy, and shown here as a window named the way a
  local branch always was: `build-1`. Its worker publishes under that name
  (`Troupe.Remote.Branch`), its events are read back beside this session's, input typed
  into the window goes to it, an approval it asks is answered through it, and `/merge`
  and `/discard` end its worktree through `worktree.merge` and `worktree.discard`. The
  parent's journal remembers which windows exist (`branch_spawned` with the branch's
  session id, `window_dismissed`), which is what re-opens them with the session.

  The **project brief** (`.troupe/memory.md`, troupe-remote Decision 649) is the
  daemon's: it reads it into every prompt and `remember` writes it. What is the client's
  is `/memory` — showing it, forgetting it, and asking the `librarian` to write it — and
  what a new session asks at its start (`Troupe.Client.Daemon.Start`, TUI Decision 154):
  onboarding other tools' files first, then the refresh when the brief is missing or stale
  and the workspace config asks for one (`memory_auto_refresh`): a `librarian` branch in
  the checkout itself, since all it writes is the brief.

  What a daemon session does not have yet says so in words: the settings that changed a
  running agent (phase 3 of the daemon plan).
  """

  @behaviour Troupe.Client

  alias Troupe.Client.{Archive, Marks}
  alias Troupe.Client.Daemon.{Link, Start}
  alias Troupe.Client.Events
  alias Troupe.Config
  alias Troupe.Remote.{Branch, Capability, Journal, Worker}

  @scopes ["observe", "control", "admin"]
  # The journal keys its directory by where the session lives; a daemon session lives here.
  @journal_key "daemon"
  # What this session's own window is called, as a window command names it.
  @own_window [nil, "root", "session", "session-1"]
  # How long a cancelled branch is waited on to come to rest before its worktree is kept.
  @cancel_wait_ms 60_000

  ## Session-scoped

  @impl true
  def subscribe(sid), do: Events.subscribe(sid)

  @impl true
  def unsubscribe(sid), do: Events.unsubscribe(sid)

  # This session's transcript and its branches', the latter under their window names,
  # in the order they happened. A branch's window opens with the `branch_spawned` this
  # client records once `session.create` has answered, and the daemon stamped the branch's
  # first events (`session created as …`, its prompt) before that: sorted by time alone,
  # they came ahead of the window they belong to, and a screen rebuilt from here dropped
  # them. So nothing of a branch sorts ahead of its window's opening, and nothing of this
  # session's own either: this client stamps the session's window as it opens it, the
  # daemon its first events, and on a busy machine the line typed into the new window
  # came out a millisecond ahead of it, and off a rebuilt screen.
  @impl true
  def events(sid) do
    own = Journal.all(sid)

    opened =
      for %{type: :branch_spawned, agent_path: window, ts: ts} <- own, into: %{}, do: {window, ts}

    branches =
      Enum.flat_map(branches(own), fn branch ->
        from = Map.get(opened, branch.window, 0)

        branch.session_id
        |> Journal.all()
        # This journal's own `branch_spawned` opened the window, with the right name.
        |> Enum.reject(&(&1.type == :branch_spawned))
        |> Enum.map(fn event ->
          {max(event.ts, from),
           %{event | session_id: sid, agent_path: Branch.rewrite(event.agent_path, branch.window)}}
        end)
      end)

    # Stable, and this session's own events first: at an equal time the window opens
    # before anything is drawn in it.
    (Enum.map(own, &{max(&1.ts, Map.get(opened, Branch.window_of(&1.agent_path), 0)), &1}) ++
       branches)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end

  # The daemon's sessions are read over the same worker connection a pod's are.
  @impl true
  def earlier(sid, before), do: Worker.earlier(sid, before)

  # The agents a slash command may start a branch on, plus `/worktree`: the default
  # agent, always in a worktree of its own; and `/workflow`: `orchestrate` on a step list,
  # in one too.
  @impl true
  def commands(sid) do
    case profiles({:local, workspace(sid)}, nil) do
      {:ok, profiles} -> Enum.uniq(Enum.map(profiles, & &1.name) ++ ["worktree", "workflow"])
      _ -> ["worktree", "workflow"]
    end
  end

  # The command table is the daemon's (Decision 698), read over the session's socket
  # like anything else about it; a session that is not open has no socket to ask.
  @impl true
  def command_table(sid) do
    case Worker.whereis(sid) && Worker.rpc(sid, "commands.list", %{}) do
      {:ok, %{"commands" => commands}} when is_list(commands) -> commands
      _ -> []
    end
  end

  @impl true
  def context(sid) do
    workspace = workspace(sid)
    {workspace, config(workspace)}
  end

  # A screen, not a session: a file refused after the session started shows the
  # defaults with the reason as the config's one warning, rather than taking the
  # terminal UI down with it. The next session is refused with the same reason.
  defp config(workspace) do
    case Config.resolve(workspace) do
      {:ok, config, _layers} -> config
      {:error, error} -> %Config{warnings: [Exception.message(error)]}
    end
  end

  @impl true
  def capability(sid) do
    case Worker.whereis(sid) do
      nil ->
        %{
          state: :dormant,
          scopes: @scopes,
          can_input?: false,
          can_approve?: false,
          reason: "this session is not open",
          up?: Link.up?(),
          remote?: false
        }

      _pid ->
        status = Worker.status(sid)

        %{Capability.of(status.state, status.scopes, status.up?) | remote?: false}
        |> Map.put(:always_allow?, Map.get(status, :always_allow?, false))
        |> Map.put(:attach_artifact?, Map.get(status, :attach_artifact?, false))
    end
  end

  # `/build fix the test` starts a branch: a session of its own in this workspace
  # (decision 7.3 b), with `parent` set to this one and its own worktree when the
  # checkout is busy — which it is, since this session works in it — shown here as the
  # window `build-1`. `/worktree …` is the default agent, always in a worktree: a fresh
  # one, the Troupe worktree `<name>:` names, or one the person checked out.
  @impl true
  def dispatch(sid, name, args) do
    with {:ok, profile, mode, kind} <- branch_profile(sid, name),
         mode = chosen_mode(args, kind, mode),
         {place, prompt} = placement(sid, name, mode, prompt_of(args)),
         {workflow, prompt} = workflow_and_prompt(sid, kind, prompt),
         window = Branch.next_name(window_names(sid), name),
         {:ok, child} <- create_branch(sid, profile, prompt, place, workflow),
         {:ok, _} <- open_branch(sid, child, window, profile, prompt) do
      {:ok, window}
    end
  end

  # Where a branch works: where its agent's mode puts it, and for `/worktree` what its
  # first word says. A word ending in a colon names a Troupe worktree, made the first time
  # and the same one after (TUI Decision 42: the colon is what makes it a name, so
  # `/worktree fix the login bug` makes no worktree called `fix`); a word naming a
  # worktree the person checked out, by its directory or its branch, is that one (TUI
  # Decision 39). Anything else is the prompt, whole, in a fresh worktree.
  defp placement(sid, "worktree", mode, prompt) do
    {word, rest} =
      case String.split(prompt, ~r/\s+/, parts: 2) do
        [word, rest] -> {word, String.trim(rest)}
        [word] -> {word, ""}
      end

    cond do
      String.ends_with?(word, ":") and word != ":" ->
        {%{worktree: mode, name: String.trim_trailing(word, ":")}, rest}

      tree = word != "" && their_worktree(sid, word) ->
        {%{worktree: "never", theirs: tree}, rest}

      true ->
        {%{worktree: mode}, prompt}
    end
  end

  defp placement(_sid, _name, mode, prompt), do: {%{worktree: mode}, prompt}

  defp their_worktree(sid, word) do
    {theirs, _troupe} = worktrees(workspace(sid))
    Enum.find(theirs, &(word in [&1.rel, &1.branch]))
  end

  # A branch the daemon started — a saved `AI!` or `AI?` comment's, in this session's
  # checkout (root Decision 844) — opens its window as one typed here does: the journal
  # records it, its worker publishes under the window's name. Once; a branch that has a
  # window keeps it.
  @impl true
  def adopt_branch(sid, child, profile, prompt) do
    case Enum.find(branches(sid), &(&1.session_id == child)) do
      %{window: window} ->
        {:ok, window}

      nil ->
        window = Branch.next_name(window_names(sid), profile)

        branch = %{
          id: child,
          workspace: workspace(sid),
          worktree: nil,
          git_branch: nil,
          managed: true
        }

        with {:ok, _} <- open_branch(sid, branch, window, profile, prompt), do: {:ok, window}
    end
  end

  @impl true
  def send_input(sid, path, text), do: route(sid, path, &Worker.input(&1, text))

  # A command a file defines goes to this session, whatever window is activated: it is
  # the session's table that listed it.
  @impl true
  def run_command(sid, name, arguments), do: describe(Worker.run_command(sid, name, arguments))

  # In command mode a command a file defines starts a branch, as a plain line does (TUI
  # Decision 155, amending Decision 763 there): a branch with no prompt of its own, on the
  # agent the file names, and the command run in it, so the daemon expands its prompt and
  # asks first where it would (Decision 814), in that window.
  @impl true
  def start_command(sid, agent, name, arguments, mode) do
    with {:ok, window} <- dispatch(sid, agent, %{prompt: "", worktree: mode}),
         :ok <- route(sid, window, &Worker.run_command(&1, name, arguments)) do
      {:ok, window}
    end
  end

  # The person's own command runs in the daemon, in the session's workspace, as the agent's
  # shell does (root Decision 813); this session's, whatever window is activated.
  @impl true
  def shell_run(sid, command, agent?) do
    case Worker.shell_run(sid, command, agent?) do
      {:ok, %{"run_id" => run_id}} -> {:ok, run_id}
      {:ok, other} -> {:error, "unexpected shell.run answer: #{inspect(other)}"}
      {:error, reason} -> {:error, message(reason)}
    end
  end

  @impl true
  def shell_cancel(sid, run_id), do: describe(Worker.shell_cancel(sid, run_id))

  @impl true
  def approve(sid, call_id, decision, answer),
    do: describe(Worker.approve(call_target(sid, call_id), call_id, decision, answer))

  @impl true
  def answer(sid, call_id, text),
    do: describe(Worker.answer(call_target(sid, call_id), call_id, text))

  # A question this client asked at the session's start (TUI Decision 154).
  @impl true
  def answer_local(sid, id, key), do: Start.answer(sid, id, key)

  @impl true
  def edit_todo(sid, path, change), do: route(sid, path, &Worker.edit_todo(&1, change))

  @impl true
  def switch_profile(sid, path, name), do: route(sid, path, &Worker.switch_profile(&1, name))

  # The session's goal is the daemon's: the root agent writes it as an event and reads it
  # into every later prompt, so this only asks, and the window hears the event.
  @impl true
  def goal(sid) do
    case Worker.goal(sid) do
      {:ok, %{"goal" => goal}} -> {:ok, goal}
      {:ok, other} -> {:error, "unexpected session.goal.get answer: #{inspect(other)}"}
      {:error, reason} -> {:error, message(reason)}
    end
  end

  @impl true
  def set_goal(sid, text), do: describe(Worker.set_goal(sid, text))

  @impl true
  def clear_goal(sid), do: describe(Worker.set_goal(sid, nil))

  @impl true
  def effort(sid) do
    case Worker.effort(sid) do
      {:ok, %{"effort" => _} = view} -> {:ok, view}
      {:ok, other} -> {:error, "unexpected session.effort.get answer: #{inspect(other)}"}
      {:error, reason} -> {:error, message(reason)}
    end
  end

  # A refusal is the server's own sentence, shown as it is.
  @impl true
  def set_effort(sid, change) do
    case Worker.set_effort(sid, change) do
      {:error, {:refused, sentence}} -> {:error, sentence}
      other -> describe(other)
    end
  end

  # A loop is the harness's too (`session.loop.*`): this asks, and the window follows the
  # session's own `loop_*` events.
  @impl true
  def loop(sid) do
    case Worker.loop(sid) do
      {:ok, %{"loop" => loop}} -> {:ok, loop}
      {:ok, other} -> {:error, "unexpected session.loop.get answer: #{inspect(other)}"}
      {:error, reason} -> {:error, message(reason)}
    end
  end

  @impl true
  def start_loop(sid, n), do: describe(Worker.start_loop(sid, n))

  @impl true
  def stop_loop(sid), do: describe(Worker.stop_loop(sid))

  @impl true
  def compact(sid), do: describe(Worker.compact(sid))

  @impl true
  def repair(sid) do
    case Worker.repair(sid) do
      {:ok, %{"skipped" => skipped}} -> {:ok, skipped}
      other -> describe(other)
    end
  end

  # `/cancel` and `x x` on a branch (TUI Decision 57): its turn is cancelled, and once it is
  # at rest the worktree Troupe made for it is discarded and the window closed, so nothing
  # is writing the tree as it goes. That waits on the daemon, which refuses the discard
  # while the branch still works, so it is asked again until it is not; a worktree that
  # is still kept after that says so in this session's window. A branch in the checkout,
  # or in a worktree the person checked out, keeps its files and loses its window. On this
  # session's own window `/cancel` cancels its turn and nothing more.
  @impl true
  def cancel_branch(sid, path) do
    case branch(sid, path) do
      nil ->
        route(sid, path, &Worker.cancel/1)

      %{worktree: tree, managed: true} = branch when is_binary(tree) ->
        _ = Worker.cancel(branch.session_id)
        deadline = System.monotonic_time(:millisecond) + @cancel_wait_ms
        task = {Task, fn -> discard_at_rest(sid, branch, deadline) end}

        case DynamicSupervisor.start_child(Troupe.Remote.Sessions, task) do
          {:ok, _pid} -> :ok
          {:error, reason} -> {:error, message(reason)}
        end

      branch ->
        _ = Worker.cancel(branch.session_id)
        close_branch(sid, branch, %{cancelled: true})
        :ok
    end
  end

  # A window already gone was taken by a second cancel, a discard or a merge meanwhile.
  defp discard_at_rest(sid, branch, deadline) do
    case branch(sid, branch.window) && discard_worktree(sid, branch) do
      nil ->
        :ok

      :ok ->
        :ok

      {:error, "conflict: session " <> _} ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(200)
          discard_at_rest(sid, branch, deadline)
        else
          kept(sid, branch, "it had not stopped a minute later")
        end

      {:error, reason} ->
        kept(sid, branch, reason)
    end
  end

  defp kept(sid, branch, why) do
    _ =
      Worker.note(
        sid,
        "#{branch.window} was cancelled and its worktree kept (#{why}); " <>
          "/discard #{branch.window} removes it"
      )

    :ok
  end

  # Dismissing a branch's window closes it for good and leaves the session to the daemon,
  # where the picker still lists it. This session's own window stays (Decision 843):
  # letting go of the session left the screen on one it no longer reached. `/back`,
  # `/sessions` and `/new` leave it.
  @impl true
  def dismiss(sid, path) do
    case {path, branch(sid, path)} do
      {_path, %{} = branch} ->
        close_branch(sid, branch)
        :ok

      {path, nil} when path in @own_window ->
        {:error, Troupe.Client.own_window()}

      {path, nil} ->
        {:error, "no window #{path}"}
    end
  end

  @impl true
  def merge(sid, path) do
    with {:ok, branch} <- worktree_branch(sid, path, "merge") do
      params = %{
        workspace: workspace(sid),
        path: branch.worktree,
        message: "troupe(#{branch.window}): #{first_line(branch.prompt)}",
        command_id: Troupe.Remote.RPC.command_id()
      }

      case Link.call("worktree.merge", params) do
        {:ok, %{} = result} ->
          record(sid, branch.window, :worktree_merged, %{
            output: result["output"] || "",
            conflicts: false
          })

          close_branch(sid, branch)
          {:ok, merged(branch, result)}

        # git stopped and the daemon aborted it (Decision 647): the checkout is as it was,
        # nothing in it to resolve, and the window and its worktree stay.
        {:error, "conflict: merge conflicts" <> _ = reason} ->
          record(sid, branch.window, :worktree_merged, %{output: reason, conflicts: true})

          {:error,
           "#{branch.window} is not merged: #{branch.git_branch} conflicts with the checkout, " <>
             "so the merge was aborted and the checkout is as it was; merge " <>
             "#{branch.git_branch} by hand, then /discard #{branch.window}"}

        # git would not start it: nothing conflicted, and the checkout is as it was.
        {:error, "conflict: local changes" <> _} ->
          {:error,
           "#{branch.window} is not merged: the checkout has uncommitted changes the merge " <>
             "would overwrite; commit or stash them, then /merge again"}

        {:error, reason} ->
          {:error, message(reason)}
      end
    end
  end

  # A merge that landed is said as one, and a tree git then could not remove beside it.
  defp merged(branch, %{"removed" => false} = result) do
    "merged #{branch.git_branch} into the checkout, but its worktree #{branch.worktree} " <>
      "could not be removed and is left with its branch: #{result["removal_error"]}"
  end

  defp merged(branch, _result), do: "merged #{branch.git_branch} into the checkout"

  @impl true
  def discard(sid, path) do
    with {:ok, branch} <- worktree_branch(sid, path, "discard"),
         :ok <- discard_worktree(sid, branch) do
      {:ok, "discarded #{branch.git_branch}"}
    end
  end

  # The worktree and its branch go, then the window.
  defp discard_worktree(sid, branch) do
    params = %{
      workspace: workspace(sid),
      path: branch.worktree,
      command_id: Troupe.Remote.RPC.command_id()
    }

    case Link.call("worktree.discard", params) do
      {:ok, _} ->
        record(sid, branch.window, :worktree_discarded, %{})
        close_branch(sid, branch)
        :ok

      {:error, reason} ->
        {:error, message(reason)}
    end
  end

  # Settings are the daemon's to read and write (#57): `config.get` for this session's
  # workspace, and `config.set` of one key into the scope the page names. `watch` is the
  # one a running session can take, through the protocol.
  @impl true
  def settings(sid) do
    case Link.call("config.get", %{workspace: workspace(sid)}) do
      {:ok, %{} = answer} -> {:ok, answer}
      {:ok, other} -> {:error, "unexpected config.get answer: #{inspect(other)}"}
      {:error, reason} -> {:error, message(reason)}
    end
  end

  # A daemon from before #57 reads a `config.set` with no `provider` as the model panel's
  # and would write the default provider, so it is not asked to set one key.
  @impl true
  def put_setting(sid, key, value, scope) do
    params = %{
      key: key,
      value: value,
      scope: scope,
      workspace: workspace(sid),
      command_id: Troupe.Remote.RPC.command_id()
    }

    with {:ok, current} <- settings(sid),
         :ok <- serves_keys(current),
         {:ok, answer} <- Link.call("config.set", params),
         :ok <- apply_live(sid, key, value) do
      {:ok, answer}
    else
      {:error, reason} -> {:error, message(reason)}
    end
  end

  defp serves_keys(%{"keys" => keys}) when is_list(keys), do: :ok

  defp serves_keys(_answer),
    do:
      {:error,
       "the daemon answering is older than this troupe and cannot set one setting; start this version's"}

  defp apply_live(sid, "watch", enabled?) when is_boolean(enabled?) do
    case watch(sid, enabled?) do
      {:ok, _backend} -> :ok
      :ok -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp apply_live(_sid, _key, _value), do: :ok

  # This session is the one that watches (root Decision 844): a branch in the same
  # checkout never is, unless named.
  @impl true
  def watch(sid, enabled?) do
    case Worker.whereis(sid) do
      nil ->
        {:error, "this session is not open"}

      _pid ->
        params = %{workspace: workspace(sid), enabled: enabled?, session_id: sid}

        case Worker.rpc(sid, "watch.set", params) do
          {:ok, %{"backend" => backend}} when is_binary(backend) ->
            Link.put_watch(sid, enabled?, backend)
            {:ok, String.to_atom(backend)}

          {:ok, _} ->
            Link.put_watch(sid, enabled?, nil)
            :ok

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  # What the daemon says (`watch.get`), so a watch another client turned on shows
  # here and the next `/watch` turns it off; a daemon from before it is answered with
  # what this client last set.
  @impl true
  def watch_status(sid) do
    case Link.call("watch.get", %{workspace: workspace(sid)}) do
      {:ok, %{"enabled" => true, "backend" => backend}} -> %{enabled: true, backend: backend}
      {:ok, %{"enabled" => false}} -> %{enabled: false, backend: nil}
      _older_or_unreachable -> Link.watch_status(sid)
    end
  end

  # The workspace's own MCP servers (troupe-remote Decision 654), as the `/mcp` page
  # draws them: a count of tools, and the error when there is one.
  @impl true
  def mcp_status(sid) do
    case Worker.rpc(sid, "mcp.status", %{}) do
      {:ok, %{"servers" => servers}} when is_list(servers) ->
        Enum.map(servers, fn server ->
          %{
            name: server["name"],
            state: mcp_state(server["state"]),
            tools: server["tools"] |> List.wrap() |> length(),
            error: server["error"]
          }
        end)

      _ ->
        []
    end
  end

  defp mcp_state("ready"), do: :ready
  defp mcp_state("connecting"), do: :connecting
  defp mcp_state("error"), do: :error
  defp mcp_state("stopped"), do: :stopped
  defp mcp_state("pending"), do: :pending
  defp mcp_state("disabled"), do: :disabled
  defp mcp_state("sign_in"), do: :sign_in
  defp mcp_state(_other), do: :unknown

  # The person's own servers and skills (troupe-remote Decision 700), as the `/mcp`
  # page lists them: every server the layers give this session's workspace, with its
  # live state where the session runs it, every skill with its layer, and every skill
  # the layers hold and do not offer, with why (root Decision 822).
  @impl true
  def sources(sid) do
    workspace = workspace(sid)

    with {:ok, %{"servers" => servers} = listed} <-
           Link.call("mcp.list", %{workspace: workspace, session_id: sid}),
         {:ok, %{"skills" => skills} = offered} <-
           Link.call("skills.list", %{workspace: workspace}) do
      {:ok,
       %{
         servers: Enum.map(servers, &server_entry/1),
         skills: Enum.map(skills, &skill_entry/1),
         skipped: offered["skipped"] |> List.wrap() |> Enum.map(&skipped_entry/1),
         found: found_skills(workspace),
         warnings: List.wrap(listed["warnings"])
       }}
    else
      {:ok, other} -> {:error, "unexpected answer: #{inspect(other)}"}
      {:error, reason} -> {:error, message(reason)}
    end
  end

  # The directories of skills other tools keep here that no layer has yet, for the page to
  # offer bringing in. A daemon from before `skills.discover` has none to say.
  defp found_skills(workspace) do
    case Link.call("skills.discover", %{workspace: workspace}) do
      {:ok, %{"found" => found}} when is_list(found) ->
        for d <- found, d["state"] == "available" do
          %{
            app: d["app"],
            dir: d["dir"],
            from: d["from"],
            scope: d["scope"],
            skills: Enum.map(List.wrap(d["skills"]), & &1["name"])
          }
        end

      _none ->
        []
    end
  end

  # `mcp.add`, `mcp.remove`, `mcp.check`, `mcp.sign_in`, `mcp.sign_out`, `mcp.secret`,
  # `skills.add` and `skills.remove` on this session's workspace; a command gets its id
  # here, as every other does.
  @impl true
  def manage_sources(sid, method, params)
      when method in ~w(mcp.add mcp.remove mcp.sign_in mcp.sign_out mcp.secret skills.add skills.remove) do
    params =
      Map.merge(%{workspace: workspace(sid), command_id: Troupe.Remote.RPC.command_id()}, params)

    manage(method, params)
  end

  def manage_sources(sid, "mcp.check", params),
    do: manage("mcp.check", Map.merge(%{workspace: workspace(sid)}, params))

  def manage_sources(_sid, method, _params), do: {:error, "unknown method #{method}"}

  # The agents of this session's workspace, read, checked and written by the daemon (root
  # Decision 841). Listing, reading and checking name the session too, so `agents.list`
  # and `agents.get` answer with the session's own definitions (root #594) and the windows
  # of its family that run one, and go
  # over the session's own socket, as the command table does, so a fleet call the link is
  # busy with never holds them; a write gets its command id here, as every other does.
  @impl true
  def agents(sid, method, params) when method in ~w(agents.list agents.get agents.validate) do
    params = Map.merge(%{workspace: workspace(sid), session_id: sid}, params)

    case Worker.whereis(sid) do
      nil ->
        manage(method, params)

      _pid ->
        case Worker.rpc(sid, method, params) do
          {:ok, answer} when is_map(answer) -> {:ok, answer}
          {:ok, other} -> {:error, "unexpected #{method} answer: #{inspect(other)}"}
          {:error, reason} -> {:error, message(reason)}
        end
    end
  end

  def agents(sid, method, params) when method in ~w(agents.put agents.delete) do
    base = %{workspace: workspace(sid), command_id: Troupe.Remote.RPC.command_id()}
    manage(method, Map.merge(base, params))
  end

  def agents(_sid, method, _params), do: {:error, "unknown method #{method}"}

  defp manage(method, params) do
    case Link.call(method, params) do
      {:ok, answer} when is_map(answer) -> {:ok, answer}
      {:ok, other} -> {:error, "unexpected #{method} answer: #{inspect(other)}"}
      {:error, reason} -> {:error, message(reason)}
    end
  end

  defp server_entry(server) do
    %{
      name: server["name"],
      layer: layer(server["layer"]),
      source: server["source"],
      linked?: server["linked"] == true,
      transport: server["transport"],
      command: server["command"],
      args: List.wrap(server["args"]),
      url: server["url"],
      state: if(server["state"], do: mcp_state(server["state"])),
      tools: List.wrap(server["tools"]),
      error: server["error"] || server["refused"],
      env: List.wrap(server["env"]),
      headers: List.wrap(server["headers"]),
      secrets: List.wrap(server["secrets"]),
      missing: List.wrap(server["missing"]),
      about: server["about"] |> List.wrap() |> Enum.map(&about_entry/1),
      permission: server["permission"],
      stores: server["stores"],
      files: server["files"],
      returns: server["returns"],
      outside_text: server["outside_text"],
      oauth: server["oauth"],
      disabled?: server["disabled"] == true,
      trust: server["trust"],
      auth: auth_entry(server["auth"])
    }
  end

  # How the person's sign-in to a server that wants them stands (troupe-remote
  # Decision 741), or `nil` for a server that takes none; `step_up`, the scope the server
  # wanted on top of it, which the next sign-in asks for (Decision 872).
  defp auth_entry(%{"state" => state} = auth) do
    %{
      state:
        case state do
          "signed_in" -> :signed_in
          "signing_in" -> :signing_in
          "expired" -> :expired
          _other -> :signed_out
        end,
      account: auth["account"],
      error: auth["error"],
      step_up: auth["step_up"]
    }
  end

  defp auth_entry(_none), do: nil

  defp skill_entry(skill) do
    %{
      name: skill["name"],
      description: skill["description"] || "",
      layer: layer(skill["layer"]),
      source: skill["source"],
      dir: skill["dir"],
      linked?: skill["linked"] == true
    }
  end

  # A skill a nearer layer's name hid, or one outside its edge and never read; an
  # `.agents/skills` linked out whole has no name.
  # A tool as its server describes it for a person: title, summary, and whether it only reads.
  defp about_entry(about) do
    %{
      name: about["name"],
      title: about["title"],
      summary: about["summary"],
      read_only?: about["read_only"] == true
    }
  end

  defp skipped_entry(skill) do
    %{
      name: skill["name"],
      layer: layer(skill["layer"]),
      source: skill["source"],
      dir: skill["dir"],
      linked?: skill["linked"] == true,
      status: if(skill["status"] == "outside", do: :outside, else: :skipped),
      reason: skill["reason"] || ""
    }
  end

  # The layers `mcp.list` and `skills.list` name, `.agents/skills` among them (root
  # Decision 822); one this client does not know is shown as the daemon names it.
  defp layer("user"), do: :user
  defp layer("workspace"), do: :workspace
  defp layer("config"), do: :config
  defp layer("agents"), do: :agents
  defp layer("user_agents"), do: :user_agents
  defp layer("session"), do: :session
  defp layer(other) when is_binary(other) and other != "", do: other
  defp layer(_none), do: :session

  # `/memory` shows the brief (its line, where there are no facts to list: root Decision
  # 839), `/memory refresh` has the librarian rewrite it as a branch of this session,
  # `/memory forget` deletes it.
  @impl true
  def memory(sid, "") do
    case Link.call("memory.get", %{workspace: workspace(sid)}) do
      {:ok, %{"status" => "absent"}} ->
        {:ok, "no project brief yet; /memory refresh writes one"}

      {:ok, %{"status" => "disabled"}} ->
        {:ok, "the project brief is off (memory: false in the workspace config)"}

      {:ok, %{"status" => status} = brief} ->
        built = if brief["built_at"], do: String.slice(brief["built_at"], 0, 10), else: "never"
        sections = Enum.join(brief["sections"] || [], ", ")
        {:ok, "project brief (#{status}, built #{built}): #{sections}"}

      {:ok, other} ->
        {:error, "unexpected memory.get answer: #{inspect(other)}"}

      {:error, reason} ->
        {:error, message(reason)}
    end
  end

  def memory(sid, "refresh") do
    case dispatch(sid, "librarian", Start.refresh_prompt()) do
      {:ok, window} -> {:ok, "refreshing the project brief in #{window}"}
      {:error, reason} -> {:error, reason}
    end
  end

  def memory(sid, "forget") do
    params = %{workspace: workspace(sid), command_id: Troupe.Remote.RPC.command_id()}

    case Link.call("memory.forget", params) do
      {:ok, _} -> {:ok, "project brief forgotten; /memory refresh writes a new one"}
      {:error, reason} -> {:error, message(reason)}
    end
  end

  def memory(_sid, other),
    do: {:error, "unknown /memory #{other}; use /memory, /memory refresh or /memory forget"}

  # The facts the brief is made of (root Decision 839), for `/memory`'s page. A daemon
  # from before facts answers no `facts`, and a brief that is off has none to show: both
  # are `/memory`'s line, as before.
  @impl true
  def memory_facts(sid) do
    case Link.call("memory.get", %{workspace: workspace(sid)}) do
      {:ok, answer} -> memory_page(answer)
      {:error, reason} -> {:error, message(reason)}
    end
  end

  @doc false
  @spec memory_page(map()) :: {:ok, Troupe.Client.memory()} | :no_facts | {:error, String.t()}
  def memory_page(%{"status" => "disabled"}), do: :no_facts

  def memory_page(%{"facts" => facts, "status" => status} = answer) when is_list(facts),
    do: {:ok, %{facts: facts, status: status, path: answer["path"]}}

  def memory_page(%{"status" => _}), do: :no_facts
  def memory_page(other), do: {:error, "unexpected memory.get answer: #{inspect(other)}"}

  @impl true
  def forget_fact(sid, id) do
    params = %{workspace: workspace(sid), id: id, command_id: Troupe.Remote.RPC.command_id()}

    case Link.call("memory.forget", params) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, message(reason)}
    end
  end

  # `/context`: the provenance of the prompt, as the daemon reads it now (Decision 124).
  @impl true
  def instructions(sid) do
    case Worker.rpc(sid, "context.get", %{}) do
      {:ok, %{"files" => _} = answer} ->
        {:ok, Troupe.Client.Instructions.line(answer, workspace(sid))}

      {:ok, other} ->
        {:error, "unexpected context.get answer: #{inspect(other)}"}

      {:error, reason} ->
        {:error, message(reason)}
    end
  end

  # Offered to the plane for steering from another device (root #58): the daemon keeps the
  # offer and its one connection to the plane; this says what it answers.
  @impl true
  def remote_steering(sid, :status) do
    case Link.call("session.get", %{session_id: sid}) do
      {:ok, %{} = session} -> {:ok, Troupe.Client.Steering.line(session["remote"])}
      {:error, reason} -> {:error, refusal(reason)}
    end
  end

  # A private session is offered only with its person's yes (root #765): the daemon's
  # refusal carries, in its data, the consent it wants and the sentence every client asks
  # it in, and this asks it.
  def remote_steering(sid, {:offer, people}) do
    {consent, people} = Troupe.Client.Steering.consent(people)

    with {:ok, share} <- Troupe.Client.Steering.share(people) do
      params = %{session_id: sid, share: share, command_id: Troupe.Remote.RPC.command_id()}
      params = if consent, do: Map.put(params, :consent, consent), else: params

      case Link.call_with_data("remote.offer", params) do
        {:ok, %{"remote" => remote}} ->
          {:ok, Troupe.Client.Steering.offered(remote)}

        {:ok, _older} ->
          {:error, "this daemon does not offer sessions to the plane: update it"}

        {:error, %{data: %{"consent" => "private", "reason" => sentence}}}
        when is_binary(sentence) ->
          {:ok, Troupe.Client.Steering.consent_question(sentence)}

        # The daemon's sentence, as `Link.call/2` would have answered it.
        {:error, %{message: said}} when is_binary(said) ->
          {:error, said}

        {:error, reason} ->
          {:error, refusal(reason)}
      end
    end
  end

  def remote_steering(sid, :withdraw) do
    params = %{session_id: sid, command_id: Troupe.Remote.RPC.command_id()}

    case Link.call("remote.withdraw", params) do
      {:ok, _} -> {:ok, "Withdrawn from the plane: nobody steers it from another device now."}
      {:error, reason} -> {:error, refusal(reason)}
    end
  end

  # A private session's invitations, made from this computer, which seals it (root #765):
  # the daemon puts the session's key in the invitee's own slot and tells the plane where.
  @impl true
  def invites(sid, :list) do
    case Link.call("session.invites", %{session_id: sid}) do
      {:ok, %{"invites" => invites}} -> {:ok, Troupe.Client.Invites.line(invites)}
      {:error, reason} -> {:error, refusal(reason)}
    end
  end

  def invites(sid, {:invite, person, role}) do
    params = %{
      session_id: sid,
      person: person,
      role: role,
      command_id: Troupe.Remote.RPC.command_id()
    }

    case Link.call("session.invite", params) do
      {:ok, answer} -> {:ok, Troupe.Client.Invites.invited(answer, role)}
      {:error, reason} -> {:error, refusal(reason)}
    end
  end

  def invites(sid, {:uninvite, person}) do
    params = %{session_id: sid, person: person, command_id: Troupe.Remote.RPC.command_id()}

    case Link.call("session.uninvite", params) do
      {:ok, answer} -> {:ok, Troupe.Client.Invites.uninvited(answer, person)}
      {:error, reason} -> {:error, refusal(reason)}
    end
  end

  defp refusal(%{data: %{"reason" => reason}}) when is_binary(reason), do: reason
  defp refusal(reason), do: message(reason)

  # Only the session's owner archives it; on this computer a collaborator who steers a
  # session is refused as one who does not hold it.
  @impl true
  def archive(sid, archived?) do
    params = %{session_id: sid, command_id: Troupe.Remote.RPC.command_id()}

    case Link.call_with_data(Archive.method(archived?), params) do
      {:ok, _answer} -> {:ok, Archive.said(archived?)}
      {:error, %{code: "forbidden", data: data}} -> {:error, Archive.forbidden(data, archived?)}
      {:error, %{message: said}} when is_binary(said) -> {:error, said}
      {:error, reason} -> {:error, refusal(reason)}
    end
  end

  # A name and a place at the top are the owner's as archiving is, and kept beside the log.
  @impl true
  def rename(sid, title) do
    params = %{session_id: sid, title: title, command_id: Troupe.Remote.RPC.command_id()}

    case Link.call_with_data("session.title.set", params) do
      {:ok, %{"title" => named}} -> {:ok, Marks.renamed(named)}
      {:ok, _answer} -> {:ok, Marks.renamed(nil)}
      {:error, %{code: "forbidden", data: data}} -> {:error, Marks.forbidden(data, :rename)}
      {:error, %{data: %{"reason" => said}}} when is_binary(said) -> {:error, said}
      {:error, %{message: said}} when is_binary(said) -> {:error, said}
      {:error, reason} -> {:error, refusal(reason)}
    end
  end

  # A session on this computer, sealed here or not, is never a team's (root #1169).
  @impl true
  def share(_sid, _verb), do: {:error, Troupe.Client.Share.not_here()}

  # A session on this computer runs its agents from this computer's files (root #1177).
  @impl true
  def bundle(_sid, _verb), do: {:error, Troupe.Client.Bundle.not_here()}

  # How long a session on this computer lasts (root #1209): the daemon's mark beside its
  # log, which its sweep reads; everything here is the person's own.
  # A session on this computer marked sensitive by its person, at its daemon, one-way (root
  # #1239): the mark is a line of its log, which the daemon wakes a dormant one to write. A
  # daemon from before sensitive sessions answers so.
  @impl true
  def sensitive(sid, :status) do
    case Link.call("session.get", %{session_id: sid}) do
      {:ok, %{"sensitive" => %{} = mark}} -> {:ok, Troupe.Client.Sensitive.already(mark)}
      {:ok, %{} = _row} -> {:ok, Troupe.Client.Sensitive.ask(:here)}
      {:error, reason} -> {:error, refusal(reason)}
    end
  end

  def sensitive(sid, :mark) do
    params = %{session_id: sid, sensitive: true, command_id: Troupe.Remote.RPC.command_id()}

    case Link.call_with_data("session.sensitive.set", params) do
      {:ok, %{} = row} -> {:ok, Troupe.Client.Sensitive.set(row)}
      {:error, %{code: "method_not_found"}} -> {:error, Troupe.Client.Sensitive.not_known()}
      {:error, %{message: said}} when is_binary(said) -> {:error, said}
      {:error, reason} -> {:error, refusal(reason)}
    end
  end

  @impl true
  def lifespan(sid, :status) do
    case Link.call("session.get", %{session_id: sid}) do
      {:ok, %{} = row} -> {:ok, Troupe.Client.Lifespan.status(row)}
      {:error, reason} -> {:error, refusal(reason)}
    end
  end

  def lifespan(sid, {:set, word}) do
    params = %{session_id: sid, lifespan: word, command_id: Troupe.Remote.RPC.command_id()}

    case Link.call_with_data("session.lifespan.set", params) do
      {:ok, %{} = answer} ->
        {:ok, Troupe.Client.Lifespan.set(answer["lifespan"] || word, answer["erases_at"])}

      {:error, %{code: "method_not_found"}} ->
        {:error, Troupe.Client.Lifespan.not_known()}

      {:error, %{code: "forbidden", data: data}} ->
        {:error, Troupe.Client.Lifespan.forbidden(data)}

      {:error, %{message: said}} when is_binary(said) ->
        {:error, said}

      {:error, reason} ->
        {:error, refusal(reason)}
    end
  end

  # Nothing on this computer schedules, so nothing is proposed here (root #1208).
  @impl true
  def proposal(_sid, _verb), do: {:error, Troupe.Client.Proposal.not_here()}

  # A person's own triggers are the plane's, asked from a session there (root #1235).
  @impl true
  def own_triggers(_sid, _verb), do: {:error, Troupe.Client.OwnTriggers.not_here()}

  @impl true
  def own_trigger_form(_sid, _which), do: {:error, Troupe.Client.OwnTriggers.not_here()}

  @impl true
  def own_trigger_put(_sid, _form, _text), do: {:error, Troupe.Client.OwnTriggers.not_here()}
  # A session on this computer works in its own folder, not in a plane's clone (root #1207).
  @impl true
  def repositories(_sid, _verb), do: {:error, Troupe.Client.Repositories.not_here()}

  # The daemon never parks a session for its agent: its agents are files on this computer.
  @impl true
  def parked_agent(_sid, _name), do: {:error, Troupe.Client.Parked.local()}

  # The daemon wakes its own sessions; no plane tries one again.
  @impl true
  def retry_wake(_sid), do: {:error, Troupe.Client.NotWoken.local()}

  @impl true
  def keep(sid, kept?) do
    params = %{session_id: sid, command_id: Troupe.Remote.RPC.command_id()}

    case Link.call_with_data(Marks.keep_method(kept?), params) do
      {:ok, _answer} -> {:ok, Marks.kept(kept?)}
      {:error, %{code: "forbidden", data: data}} -> {:error, Marks.forbidden(data, :keep)}
      {:error, %{message: said}} when is_binary(said) -> {:error, said}
      {:error, reason} -> {:error, refusal(reason)}
    end
  end

  @impl true
  def fs_list(sid, path) do
    case Worker.fs_list(sid, path) do
      {:ok, %{"entries" => entries}} -> {:ok, Enum.map(entries, &entry/1)}
      {:ok, other} -> {:error, "unexpected fs.list answer: #{inspect(other)}"}
      {:error, reason} -> {:error, message(reason)}
    end
  end

  @impl true
  def fs_read(sid, path) do
    case Worker.fs_read(sid, path) do
      {:ok, %{"content" => content}} -> {:ok, content}
      {:ok, %{"content_base64" => b64}} -> {:ok, Base.decode64!(b64)}
      {:ok, other} -> {:error, "unexpected fs.read answer: #{inspect(other)}"}
      {:error, reason} -> {:error, message(reason)}
    end
  end

  # A branch's documents are on its own session's scratchpad, beside its own log.
  @impl true
  def scratch_read(sid, window, path) do
    case branch(sid, window) do
      %{session_id: child} -> fs_read(child, path)
      nil -> fs_read(sid, path)
    end
  end

  @impl true
  def scratch_lost(sid, window) do
    session =
      case branch(sid, window) do
        %{session_id: child} -> child
        nil -> sid
      end

    case Worker.rpc(session, "scratch.list", %{}) do
      {:ok, answer} -> {:ok, Troupe.Remote.Translate.lost_documents(answer)}
      {:error, reason} -> {:error, message(reason)}
    end
  end

  @impl true
  def fs_upload(sid, path, content), do: describe(Worker.fs_upload(sid, path, content))

  # The daemon fetches the artifact's files from the plane with its own sign-in.
  @impl true
  def attach_artifact(sid, artifact, version) do
    case Worker.fs_upload_artifact(sid, artifact, version) do
      {:ok, %{} = answer} -> {:ok, answer}
      {:ok, other} -> {:error, "unexpected fs.upload answer: #{inspect(other)}"}
      {:error, reason} -> {:error, message(reason)}
    end
  end

  @impl true
  def upload_fits(sid, size), do: Worker.upload_fits(sid, size)

  # Stopping means letting go: the daemon keeps the session and idles it on its own.
  # Its branches' windows go with the screen they were on.
  @impl true
  def stop_session(sid) do
    for branch <- branches(sid), do: Worker.detach(branch.session_id)
    Worker.detach(sid)
    :ok
  end

  @impl true
  def has_session?(sid), do: Worker.whereis(sid) != nil

  # The scratch session `troupe` opens is idle until somebody has typed into it, a `!`
  # command included, or started a branch from it: in command mode a plain line starts a
  # branch and the session's own agent hears nothing (TUI Decision 155).
  @impl true
  def idle?(sid) do
    has_session?(sid) and not Enum.any?(Journal.all(sid), &worked?/1)
  end

  defp worked?(%{type: type}) when type in [:input, :user_input, :user_shell], do: true
  defp worked?(%{type: :branch_spawned, data: %{session_id: child}}), do: is_binary(child)
  defp worked?(_event), do: false

  # The daemon's `session.fork` (root Decision 812): a session of its own whose log starts
  # as this one's, in the same workspace, attached as a created one is. Its screen is the
  # daemon's log of it; the windows this session's journal opened are this session's.
  @impl true
  def fork_session(sid) do
    params = %{session_id: sid, command_id: Troupe.Remote.RPC.command_id()}

    case Link.call("session.fork", params) do
      {:ok, %{"session_id" => child} = result} ->
        attach({:local, result["workspace"]}, child, %{
          workspace: result["workspace"],
          profile: Worker.whereis(sid) && Worker.attachment(sid)[:profile],
          title: nil
        })

      {:ok, other} ->
        {:error, "unexpected session.fork answer: #{inspect(other)}"}

      {:error, "invalid_params: private"} ->
        {:error,
         "a private session is not forked on this machine yet; /new --private starts a fresh one"}

      {:error, "method_not_found" <> _} ->
        {:error, "this daemon cannot fork a session; update it, or /new starts a fresh one"}

      {:error, reason} ->
        {:error, Troupe.Client.open_refusal(sid, message(reason))}
    end
  end

  # One agent as a session in this workspace would run it, for command mode's chooser
  # (TUI Decision 155): `agents.get`, whose `prompt` is its instruction (root Decision 841).
  # A daemon from before it answers `method_not_found`, and the row `agents.list` has is
  # all there is to show: its description.
  @impl true
  def agent_definition(sid, name) do
    case Link.call("agents.get", %{name: name, workspace: workspace(sid)}) do
      {:ok, %{} = agent} ->
        {:ok,
         %{
           name: agent["name"] || name,
           description: agent["description"] || "",
           prompt: agent["prompt"]
         }}

      {:error, "method_not_found" <> _} ->
        with {:ok, agents} <- profiles({:local, workspace(sid)}, nil),
             %{} = agent <- Enum.find(agents, &(&1.name == name)) do
          {:ok, %{name: name, description: agent.description, prompt: nil}}
        else
          nil -> {:error, "no agent #{name} here"}
          {:error, reason} -> {:error, reason}
        end

      {:error, reason} ->
        {:error, message(reason)}
    end
  end

  # Every worktree of the session's repository, as command mode lists them (TUI Decision
  # 155): `worktree.list`, with how far each is from the checkout's branch and what it
  # changed (root Decision 840), which a daemon from before that leaves out. `dirty` is nil
  # for a tree whose status the daemon's listing had no time left to read.
  @impl true
  def worktree_status(sid) do
    case Link.call_apart("worktree.list", %{workspace: workspace(sid)}) do
      {:ok, %{"worktrees" => list}} when is_list(list) ->
        {:ok,
         Enum.map(list, fn t ->
           %{
             path: t["path"],
             branch: blank_to_nil(t["branch"]),
             session_id: t["session_id"],
             dirty: if(t["checked"] == false, do: nil, else: t["dirty"] == true),
             ahead: t["ahead"],
             behind: t["behind"],
             added: t["added"],
             removed: t["removed"]
           }
         end)}

      {:ok, other} ->
        {:error, "unexpected worktree.list answer: #{inspect(other)}"}

      {:error, reason} ->
        {:error, message(reason)}
    end
  end

  ## Fleet-scoped

  @impl true
  def teams(_origin), do: {:ok, []}

  @impl true
  def profiles({:local, workspace}, _team) do
    case Link.call("agents.list", %{workspace: workspace}) do
      {:ok, %{"agents" => agents}} ->
        {:ok,
         Enum.map(agents, fn agent ->
           %{
             name: agent["name"],
             description: agent["description"] || "",
             health: "local",
             capacity: %{free: nil, total: nil}
           }
         end)}

      {:ok, other} ->
        {:error, "unexpected agents.list answer: #{inspect(other)}"}

      {:error, reason} ->
        {:error, message(reason)}
    end
  end

  def profiles(_origin, _team), do: {:ok, []}

  @impl true
  def sessions({:local, workspace} = origin, filter) do
    # Every session the daemon has, and this workspace's picked out here: a branch is a
    # session of its own with `parent` set (decision 7.3 b), and one in a worktree of its
    # own is listed under that worktree, not under the workspace its parent is in. Each
    # row carries the branches made from it. The daemon leaves archived sessions out
    # unless asked for them, and then lists only them.
    case Link.call("session.list", %{filter: list_filter(filter)}) do
      {:ok, %{"sessions" => sessions}} ->
        branches = Enum.group_by(sessions, & &1["parent"], &branch_entry/1)

        rows =
          sessions
          |> Enum.filter(&(&1["workspace"] == workspace))
          |> Enum.map(&summary(&1, origin, Map.get(branches, &1["id"], [])))
          |> Enum.sort_by(&(&1.updated_at || 0), :desc)

        {:ok, rows}

      {:ok, other} ->
        {:error, "unexpected session.list answer: #{inspect(other)}"}

      {:error, reason} ->
        {:error, message(reason)}
    end
  end

  def sessions(_origin, _filter), do: {:ok, []}

  defp list_filter(filter) do
    if filter[:archived] || filter["archived"], do: %{archived: true}, else: %{}
  end

  @impl true
  def get_session({:local, workspace}, sid) do
    case Link.call("session.get", %{session_id: sid}) do
      {:ok, %{"id" => ^sid} = row} ->
        {:ok, summary(row, {:local, row["workspace"] || workspace}, [])}

      {:ok, other} ->
        {:error, "unexpected session.get answer: #{inspect(other)}"}

      {:error, reason} ->
        {:error, message(reason)}
    end
  end

  def get_session(_origin, _sid), do: {:error, :unsupported}

  @doc """
  Create a session in a workspace and attach to it.

  `params`: `profile`, `prompt`, `worktree` (`"auto"`, `"never"`, `"always"`), a
  `config` map of what a client may set — `auto_approve`, `watch`, `full_send` — and
  `refresh_brief: false` for a session that must not start the librarian beside itself,
  such as a headless run's. `private: true` asks for a private session, which the daemon
  seals to the plane it is linked at, with the token this machine hands it (issue #365).
  """
  @impl true
  def create_session({:local, workspace} = origin, params) do
    body =
      %{
        workspace: workspace,
        profile: params[:profile],
        prompt: blank_to_nil(params[:prompt]),
        title: blank_to_nil(params[:title]),
        worktree: params[:worktree] || "never",
        config: params[:config] || %{},
        private: if(params[:private] == true, do: true),
        # How long it lasts, where it is not normal (root #1209).
        lifespan: if(params[:lifespan] in ["throwaway", "persistent"], do: params[:lifespan]),
        command_id: Troupe.Remote.RPC.command_id()
      }
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Map.new()

    case Link.call("session.create", body) do
      {:ok, %{"session_id" => sid} = result} ->
        with {:ok, ^sid} <-
               attach(origin, sid, %{
                 workspace: result["workspace"] || workspace,
                 profile: params[:profile],
                 title: blank_to_nil(params[:title]) || params[:prompt],
                 isolation: if(result["worktree"], do: :worktree, else: :shared)
               }) do
          # Onboarding, then the brief (root Decision 835, TUI Decision 154).
          if params[:refresh_brief] != false,
            do: Start.begin(sid, result["workspace"] || workspace)

          {:ok, sid}
        end

      {:ok, other} ->
        {:error, "unexpected session.create answer: #{inspect(other)}"}

      {:error, reason} ->
        {:error, message(reason)}
    end
  end

  def create_session(_origin, _params), do: {:error, :unsupported}

  # Opening never wakes a dormant session; the first activating command does, in the
  # daemon. So `mode` has nothing to decide here.
  @impl true
  def open_session({:local, workspace} = origin, sid, _mode, _opts) do
    if has_session?(sid) do
      {:ok, sid}
    else
      case Link.call("session.get", %{session_id: sid}) do
        {:ok, %{} = row} ->
          with {:ok, ^sid} <-
                 attach(origin, sid, %{
                   workspace: row["workspace"] || workspace,
                   profile: row["profile"],
                   title: row["title"]
                 }) do
            reopen_branches(sid)
            {:ok, sid}
          end

        {:error, reason} ->
          {:error, message(reason)}
      end
    end
  end

  def open_session(_origin, _sid, _mode, _opts), do: {:error, :unsupported}

  # A private session another device sealed last, taken over by this machine's daemon,
  # where this machine's copy holds what the plane has. Where it does not, the refusal is
  # `{:diverged, sentence}`, and the sentence offers what `restore: true` does: the plane's
  # copy restored over this one, which is kept aside, never deleted, and the claim made
  # again (root #1052). A refusal is said in the words the desktop app says it in.
  @impl true
  def claim_session({:local, _workspace}, sid, opts) do
    params = %{session_id: sid, command_id: Troupe.Remote.RPC.command_id()}

    params =
      if Keyword.get(opts, :restore, false), do: Map.put(params, :restore, true), else: params

    case Link.call("session.claim", params) do
      {:ok, %{} = claimed} -> {:ok, claimed}
      {:error, reason} -> {:error, claim_refusal(reason)}
    end
  end

  def claim_session(_origin, _sid, _opts), do: {:error, :unsupported}

  # `Link` says an error as `message: reason`.
  defp claim_refusal("conflict: diverged"),
    do:
      {:diverged,
       "another device sealed events this computer's copy does not have, so it stays with " <>
         "that device; c again restores the plane's copy over this computer's, which is " <>
         "kept aside, and claims it"}

  defp claim_refusal("stale_version" <> _), do: "another device claimed it first"
  defp claim_refusal("not_found: erased"), do: "it has been erased"

  defp claim_refusal("not_found: not_registered"),
    do: "it is not registered yet; it is once this computer is signed in"

  defp claim_refusal("unavailable: unlinked"), do: "sign in on this computer to claim it"
  defp claim_refusal(reason), do: message(reason)

  @impl true
  def whoami({:local, workspace}) do
    identity =
      case Link.call("identity.get", %{}) do
        {:ok, %{} = identity} -> identity
        _ -> %{}
      end

    {:ok,
     %{
       sub:
         identity["subject"] ||
           "local:" <> (System.get_env("USER") || System.get_env("USERNAME") || "local"),
       name: identity["display_name"] || "local",
       teams: [],
       plane_url: identity["plane_url"],
       workspace: workspace
     }}
  end

  def whoami(_origin), do: {:error, :unsupported}

  @doc "Who this computer's daemon records its sessions as: `identity.get`'s answer."
  @spec identity() :: {:ok, map()} | {:error, term()}
  def identity, do: Link.call("identity.get", %{})

  @doc """
  Unlink this computer's daemon (`identity.unlink`), answering who it was linked to. The
  person this terminal is signed in as then takes it, as at a new connection, unless that
  is the person just unlinked: a second person on this login takes it over from here.
  """
  @spec unlink() :: {:ok, map()} | {:error, term()}
  def unlink do
    with {:ok, was} <- Link.call("identity.get", %{}),
         {:ok, _now} <-
           Link.call("identity.unlink", %{command_id: Troupe.Remote.RPC.command_id()}) do
      :ok = Link.take_over(if was["linked"], do: was["subject"])
      {:ok, was}
    end
  end

  @impl true
  def fleet_status({:local, workspace}) do
    %{
      up?: Link.up?(),
      origin: {:local, workspace},
      principal: nil,
      scopes: @scopes,
      error: Link.error()
    }
  end

  def fleet_status(origin),
    do: %{up?: false, origin: origin, principal: nil, scopes: [], error: :unsupported}

  @impl true
  def subscribe_fleet(_origin), do: :ok

  ## Helpers the UI needs and cannot reach itself

  @doc """
  The worktrees `/worktree` works in beside this workspace, as the daemon lists them: the
  ones the person checked out, each by its directory's name and its branch (TUI Decision
  39), and the names of Troupe's own, on `troupe/<name>` (TUI Decision 42). The checkout
  itself, which git lists first, is neither, and nor is the workspace asked about. Asked
  without the trees' status, which nothing here shows.
  """
  @spec worktrees(String.t()) :: {[map()], [String.t()]}
  def worktrees(workspace) do
    case Link.call_apart("worktree.list", %{workspace: workspace, status: false}) do
      {:ok, %{"worktrees" => [_checkout | linked]}} ->
        {troupe, theirs} =
          linked
          |> Enum.reject(&same_dir?(&1["path"], workspace))
          |> Enum.map(
            &%{rel: Path.basename(&1["path"] || ""), path: &1["path"], branch: &1["branch"]}
          )
          |> Enum.split_with(&String.starts_with?(&1.branch || "", "troupe/"))

        {theirs, Enum.map(troupe, &String.replace_prefix(&1.branch, "troupe/", ""))}

      _ ->
        {[], []}
    end
  end

  defp same_dir?(a, b) when is_binary(a) and is_binary(b), do: dir_key(a) == dir_key(b)
  defp same_dir?(_a, _b), do: false

  # git lists a tree with forward slashes; a workspace on Windows is named with
  # backslashes, in whatever case it was typed.
  defp dir_key(path) do
    key = path |> Path.expand() |> String.replace("\\", "/") |> String.trim_trailing("/")
    if match?({:win32, _}, :os.type()), do: String.downcase(key), else: key
  end

  @doc """
  This session's branches whose windows were dismissed, by window and session id, with the
  first thing each was asked: each is still a session in the daemon, which the picker lists
  (the row of `/dismiss`), titled by that rather than the worktree it worked in. One
  merged, discarded or cancelled is not: it was ended, not let go.
  """
  @spec dismissed_branches(String.t()) :: [
          %{window: String.t(), session_id: String.t(), prompt: String.t()}
        ]
  def dismissed_branches(sid) do
    events = Journal.all(sid)
    open = MapSet.new(branches(events), & &1.window)
    ended = for event <- events, ended?(event), into: MapSet.new(), do: event.agent_path

    for %{type: :branch_spawned, agent_path: window, data: %{session_id: child} = data} <- events,
        is_binary(child),
        not MapSet.member?(open, window),
        not MapSet.member?(ended, window),
        do: %{window: window, session_id: child, prompt: first_prompt(child, data[:prompt])}
  end

  # A branch opened with no prompt was told its task in its window: its first input.
  defp first_prompt(child, prompt) when prompt in [nil, ""] do
    Enum.find_value(Journal.all(child), "", fn
      %{type: :input, data: %{content: text}} when is_binary(text) and text != "" -> text
      _event -> nil
    end)
  end

  defp first_prompt(_child, prompt), do: prompt

  defp ended?(%{type: :worktree_discarded}), do: true
  defp ended?(%{type: :worktree_merged, data: %{conflicts: false}}), do: true
  defp ended?(%{type: :window_dismissed, data: %{cancelled: true}}), do: true
  defp ended?(_event), do: false

  @doc "The text a multiple-choice answer is sent as."
  @spec answer_text([String.t()]) :: String.t()
  def answer_text(labels), do: Enum.join(labels, ", ")

  ## Attaching

  # One worker connection per attached session, over the daemon's loopback WebSocket
  # with the daemon's own token: a daemon session is reached exactly as a pod's is, with
  # no plane in the way.
  defp attach(_origin, sid, meta) do
    with {:ok, ws} <- Link.websocket(),
         {:ok, _journal} <-
           start_child({Journal, [session_id: sid, plane_url: @journal_key, title: meta[:title]]}),
         {:ok, _worker} <-
           start_child(
             {Worker,
              [
                session_id: sid,
                plane_url: nil,
                endpoint: "ws://127.0.0.1:#{ws.port}/v1/socket",
                token: ws.token,
                relocate: &relocate/0,
                impl: __MODULE__,
                state: :active,
                workspace: meta[:workspace],
                profile: meta[:profile],
                title: meta[:title],
                isolation: meta[:isolation] || :shared,
                as: meta[:as]
              ]}
           ) do
      {:ok, sid}
    else
      {:error, reason} -> {:error, message(reason)}
    end
  end

  # Where the daemon's loopback is now, as it publishes it: a restarted daemon's new port
  # and token, which a window or a headless run follows (`Worker`'s `:relocate`).
  defp relocate do
    case Link.websocket() do
      {:ok, ws} -> {:ok, %{endpoint: "ws://127.0.0.1:#{ws.port}/v1/socket", token: ws.token}}
      {:error, reason} -> {:error, reason}
    end
  end

  ## Branches

  # What this session's journal says its windows are: every branch opened here and not
  # dismissed, with the session it is. The journal is the record because the daemon's
  # listing knows the parent of a session but not what its parent's screen called it.
  defp branches(sid) when is_binary(sid), do: sid |> Journal.all() |> branches()

  defp branches(events) when is_list(events) do
    events
    |> Enum.reduce(%{}, fn
      %{type: :branch_spawned, agent_path: window, data: %{session_id: child} = data}, acc
      when is_binary(child) ->
        Map.put(acc, window, %{
          window: window,
          session_id: child,
          profile: data[:name],
          prompt: data[:prompt] || "",
          worktree: data[:worktree],
          git_branch: data[:git_branch],
          # A worktree the person checked out is theirs (TUI Decision 39).
          managed: data[:managed] != false
        })

      %{type: :window_dismissed, agent_path: window}, acc ->
        Map.delete(acc, window)

      _event, acc ->
        acc
    end)
    |> Map.values()
    |> Enum.sort_by(& &1.window)
  end

  # Every window name this session ever had, dismissed ones included, so a name is not
  # given twice.
  defp window_names(sid) do
    sid
    |> Journal.all()
    |> Enum.filter(&(&1.type == :branch_spawned))
    |> Enum.map(& &1.agent_path)
    |> Enum.uniq()
  end

  defp branch(sid, path) when is_binary(path) do
    window = Branch.window_of(path)
    Enum.find(branches(sid), &(&1.window == window))
  end

  defp branch(_sid, _path), do: nil

  defp route(sid, path, fun) do
    case {path, branch(sid, path)} do
      {_, %{session_id: child}} -> describe(fun.(child))
      {path, nil} when path in @own_window -> describe(fun.(sid))
      {path, nil} -> {:error, "no window #{path}"}
    end
  end

  # An approval asked by a branch was registered under this session and its call id by
  # the branch's worker, as it went by or, for a worker started again since, as that one
  # started; anything else is this session's own.
  defp call_target(sid, call_id) do
    case Registry.lookup(Troupe.Client.Registry, {:call, sid, call_id}) do
      [{_pid, child}] -> child
      [] -> sid
    end
  end

  defp branch_profile(sid, "worktree"),
    do: {:ok, config(workspace(sid)).default_agent, "always", :agent}

  # The librarian writes one file, the brief at the repository's root; it works in the
  # checkout itself rather than a worktree it would have to be merged out of.
  defp branch_profile(_sid, "librarian"), do: {:ok, "librarian", "never", :agent}

  # A workflow's subagents write, so it always gets a worktree of its own; the daemon
  # renders the plan (troupe-remote Decision 648), and `orchestrate` runs it.
  defp branch_profile(_sid, "workflow"), do: {:ok, "orchestrate", "always", :workflow}

  # A name that is no primary agent, nor a function agent a command starts for its job
  # (`/ask`, `/quick`), is an unknown command; agents the daemon did not list are not a list
  # of none, and the line says the daemon did not answer instead.
  defp branch_profile(sid, name) do
    case branch_agents(workspace(sid)) do
      {:ok, names} ->
        if name in names do
          {:ok, name, "auto", :agent}
        else
          {:error,
           "unknown command /#{name}; available: " <>
             Enum.map_join(Enum.uniq(names ++ ["worktree", "workflow"]), ", ", &("/" <> &1))}
        end

      {:error, reason} ->
        {:error,
         "the daemon did not answer with the agents here, so /#{name} was not started (#{reason})"}
    end
  end

  # Every agent a branch command may start: the primaries and the function agents, which
  # `agents.list` gives with the subagents; a daemon from before modes said only primaries.
  defp branch_agents(workspace) do
    case Link.call("agents.list", %{workspace: workspace, subagents: true}) do
      {:ok, %{"agents" => agents}} ->
        {:ok,
         for(agent <- agents, agent["mode"] in [nil, "primary", "function"], do: agent["name"])}

      {:ok, other} ->
        {:error, "unexpected agents.list answer: #{inspect(other)}"}

      {:error, reason} ->
        {:error, message(reason)}
    end
  end

  # `/workflow release: cut 1.2` names the workflow; so does a leading word that is one
  # of the workspace's (`/workflow release cut 1.2`); anything else is the default
  # pipeline with the whole line as the task.
  defp workflow_and_prompt(_sid, :agent, prompt), do: {nil, prompt}

  defp workflow_and_prompt(sid, :workflow, prompt) do
    names =
      case Link.call("workflows.list", %{workspace: workspace(sid)}) do
        {:ok, %{"workflows" => names}} when is_list(names) -> names
        _ -> ["default"]
      end

    case String.split(prompt, ~r/\s+/, parts: 2) do
      [word, rest] when word != "" ->
        cond do
          String.ends_with?(word, ":") -> {String.trim_trailing(word, ":"), String.trim(rest)}
          word in names -> {word, String.trim(rest)}
          true -> {"default", prompt}
        end

      _ ->
        {"default", prompt}
    end
  end

  # Where command mode said the branch works (TUI Decision 155): `"never"`, the checkout,
  # for a plain line and for a choice of it, `"always"` for a worktree of its own. A
  # workflow's subagents write, so it keeps its worktree whatever was chosen.
  defp chosen_mode(%{worktree: mode}, :agent, _mode) when mode in ["never", "always"], do: mode
  defp chosen_mode(_args, _kind, mode), do: mode

  defp prompt_of(args) when is_binary(args), do: String.trim(args)
  defp prompt_of(%{} = args), do: prompt_of(args[:prompt] || args["prompt"] || "")
  defp prompt_of(_args), do: ""

  # A branch in a worktree the person checked out is a session in that directory, which
  # the daemon makes no worktree for; its window still names the tree and its branch.
  defp create_branch(sid, profile, prompt, place, workflow) do
    theirs = place[:theirs]

    body =
      %{
        workspace: if(theirs, do: theirs.path, else: workspace(sid)),
        profile: profile,
        prompt: blank_to_nil(prompt),
        worktree: place.worktree,
        worktree_name: place[:name],
        parent: sid,
        workflow: workflow,
        config: %{},
        command_id: Troupe.Remote.RPC.command_id()
      }
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Map.new()

    case Link.call("session.create", body) do
      {:ok, %{"session_id" => child} = result} when theirs != nil ->
        {:ok,
         %{
           id: child,
           workspace: result["workspace"] || theirs.path,
           worktree: theirs.path,
           git_branch: theirs.branch,
           managed: false
         }}

      {:ok, %{"session_id" => child} = result} ->
        {:ok,
         %{
           id: child,
           workspace: result["workspace"] || workspace(sid),
           worktree: result["worktree"],
           git_branch: result["branch"],
           managed: true
         }}

      {:ok, other} ->
        {:error, "unexpected session.create answer: #{inspect(other)}"}

      {:error, reason} ->
        {:error, message(reason)}
    end
  end

  # The window opens in this session's journal — `branch_spawned` carrying the branch's
  # session id, then `worktree_created` when it has one — and the branch's worker starts
  # publishing under the window's name.
  defp open_branch(sid, child, window, profile, prompt) do
    isolation = if child.worktree, do: :worktree, else: :shared

    record(sid, window, :branch_spawned, %{
      name: profile,
      isolation: isolation,
      prompt: prompt,
      session_id: child.id,
      worktree: child.worktree,
      git_branch: child.git_branch,
      managed: child.managed
    })

    if child.worktree do
      record(sid, window, :worktree_created, %{
        path: child.worktree,
        git_branch: child.git_branch,
        managed: child.managed
      })
    end

    attach({:local, child.workspace}, child.id, %{
      workspace: child.workspace,
      profile: profile,
      title: prompt,
      as: {sid, window}
    })
  end

  # A session opened again brings its branches' windows back, as long as the daemon
  # still has those sessions.
  defp reopen_branches(sid) do
    for branch <- branches(sid), Worker.whereis(branch.session_id) == nil do
      case Link.call("session.get", %{session_id: branch.session_id}) do
        {:ok, %{} = row} ->
          attach({:local, row["workspace"]}, branch.session_id, %{
            workspace: row["workspace"],
            profile: branch.profile,
            title: branch.prompt,
            as: {sid, branch.window}
          })

        {:error, _reason} ->
          record(sid, branch.window, :window_dismissed, %{})
      end
    end

    :ok
  end

  defp close_branch(sid, branch, said \\ %{}) do
    Worker.detach(branch.session_id)
    record(sid, branch.window, :window_dismissed, said)
  end

  defp worktree_branch(sid, path, verb) do
    case branch(sid, path) do
      nil ->
        {:error, "no branch #{path}"}

      %{worktree: nil} ->
        {:error, "#{path} shares this checkout; there is nothing to #{verb}"}

      %{managed: false} = branch ->
        {:error,
         "#{path} works in your own worktree #{branch.worktree}; Troupe does not #{verb} it"}

      branch ->
        {:ok, branch}
    end
  end

  # A line this client writes into the session's journal, for the screen and for the
  # next time the session is opened.
  defp record(sid, window, type, data) do
    event = %Troupe.Event{
      session_id: sid,
      agent_path: window,
      type: type,
      ts: System.system_time(:millisecond),
      data: data
    }

    for kept <- Journal.append(sid, [event]), do: Events.publish(kept)
    :ok
  end

  defp first_line(text) do
    case text |> to_string() |> String.split("\n", parts: 2) do
      ["" | _] -> "branch"
      [line | _] -> String.slice(String.trim(line), 0, 72)
    end
  end

  defp start_child(spec) do
    case DynamicSupervisor.start_child(Troupe.Remote.Sessions, spec) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:already_started, pid}} -> {:ok, pid}
      {:error, reason} -> {:error, reason}
    end
  end

  defp workspace(sid) do
    case Worker.whereis(sid) && Worker.attachment(sid) do
      %{workspace: workspace} when is_binary(workspace) -> workspace
      _ -> File.cwd!()
    end
  end

  defp summary(row, origin, branches) do
    %{
      id: row["id"],
      title: row["title"] || row["workspace"] || row["id"],
      owner: row["owner"],
      team: nil,
      profile: row["profile"],
      state: Worker.session_state(row["state"]) || :dormant,
      status: row["status"],
      tokens: row["tokens"],
      cost: row["cost"],
      updated_at: to_ms(row["last_active_at"] || row["created_at"]),
      origin: origin,
      branches: branches,
      parent: row["parent"],
      workspace: row["workspace"],
      # A daemon from before 0.8.4 says no kind, and every session it had was local.
      kind: row["kind"] || "local",
      sync: row["sync"],
      device: row["device"],
      # How long it lasts, and when a throwaway one goes (root #1209); normal from a daemon
      # from before lifespans.
      lifespan: Troupe.Client.Lifespan.of(row),
      erases_at: row["erases_at"],
      # Sensitive since when and by what (root #1239); nil from a daemon from before.
      sensitive: Troupe.Client.Sensitive.of(row["sensitive"]),
      # A daemon from before archiving says nothing, and archived nothing.
      archived: row["archived"] == true,
      # The schedule on this computer that started it (root #1282), or nil.
      schedule: scheduled_by(row["origin"])
    }
  end

  defp scheduled_by(%{"kind" => "schedule", "schedule" => name}) when is_binary(name), do: name
  defp scheduled_by(_origin), do: nil

  # A branch as its parent's row counts it, with what the daemon's listing says of it:
  # `waiting` while it asks something of a person, and its log's last word once it sleeps
  # (`done`, `interrupted`). Anything else says nothing about it: a live session is `idle`
  # there whatever its agent is doing.
  defp branch_entry(row) do
    %{
      id: row["id"],
      profile: row["profile"],
      state: branch_state(row["status"]),
      git_branch: row["branch"]
    }
  end

  defp branch_state("waiting"), do: :needs_input
  defp branch_state("done"), do: :done
  defp branch_state("interrupted"), do: :interrupted
  defp branch_state(_status), do: nil

  defp entry(%{} = e) do
    %{
      name: e["name"],
      path: e["path"],
      dir?: e["kind"] == "directory",
      size: e["size"] || 0,
      workspace: nil
    }
  end

  defp to_ms(nil), do: nil

  defp to_ms(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _} -> DateTime.to_unix(dt, :millisecond)
      _ -> nil
    end
  end

  defp to_ms(n) when is_integer(n), do: n

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value

  defp describe(:ok), do: :ok
  defp describe({:ok, _}), do: :ok
  # Kept marked: the caller offers the wake past what the agent cannot read.
  defp describe({:error, {:repairable, sentence}}), do: {:error, {:repairable, sentence}}
  defp describe({:error, reason}), do: {:error, message(reason)}

  defp message(reason) when is_binary(reason), do: reason
  defp message(%{message: text}) when is_binary(text), do: text
  defp message(:not_attached), do: "this session is not open"
  defp message(:disconnected), do: "the daemon is not reachable"
  defp message(reason), do: inspect(reason)
end
