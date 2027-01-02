defmodule Troupe.UI.TUI.Server do
  @moduledoc """
  The terminal UI: an `ExRatatui.App` subscribed to one session through
  `Troupe.Client`, which is the only module it is allowed to call. It never
  slows an agent down: deltas are coalesced and the screen redraws at most
  30 times per second; when the mailbox grows past a threshold the queued
  deltas are collapsed in one pass. After a restart it rebuilds every window
  from the session log.
  """

  use ExRatatui.App

  alias ExRatatui.Event.{Key, Mouse, Paste, Resize}
  alias Troupe.Client
  alias Troupe.Protocol.{Glob, Words}
  alias Troupe.Settings
  alias Troupe.UI.HQ

  alias Troupe.UI.TUI.{
    AgentChooser,
    Agents,
    ArtifactsPage,
    Input,
    MemoryPage,
    Model,
    NewSessionPage,
    ConnectionsPage,
    NotificationsPage,
    ProfilesPage,
    QuestionDraft,
    SchedulesPage,
    Theme,
    View
  }

  @tick_ms 33
  @mailbox_threshold 50

  # What `a` says on a laptop's session steered through the plane, which takes an answer
  # once and keeps allowing for the session to the person at the laptop.
  @once_only "From another device a call is allowed or denied once: y allows it, n denies it. " <>
               "Allowing it for the rest of the session is done at the laptop."

  # Where an Always allow's rule goes, by the key that answers the box's question.
  @always_scopes %{"w" => "workspace", "g" => "everywhere"}

  @type state :: %{
          session_id: String.t(),
          workspace: String.t(),
          home: String.t(),
          back: String.t() | nil,
          model: Model.t(),
          focus:
            :command
            | {:window, String.t()}
            | :settings
            | :observer
            | :sessions
            | :files
            | :scratch
            | :mcp
            | :memory
            | :artifacts
            | :own_memory
            | :profiles
            | :notifications
            | :connections
            | :schedules
            | :hq
            | :palette
            | :agents
            | :switcher,
          default_agent: String.t(),
          branches?: boolean(),
          facts: %{model: String.t() | nil},
          choice: %{agent: String.t(), where: :worktree | :checkout} | nil,
          worktrees: [map()],
          worktrees_loading: boolean(),
          worktrees_stale: boolean(),
          cmd_text: String.t(),
          cmd_pos: non_neg_integer(),
          win_text: String.t(),
          win_pos: non_neg_integer(),
          agents: [String.t()],
          agent_rows: %{optional(String.t()) => map()},
          plane_linked: boolean() | nil,
          plane_linked_at: integer() | nil,
          agents_page: Agents.page() | nil,
          switcher: AgentChooser.t() | nil,
          commands: [Client.command()],
          palette: palette() | nil,
          tick: non_neg_integer(),
          now: integer(),
          dirty: boolean(),
          tick_scheduled: boolean(),
          quit_armed: boolean(),
          win_armed: win_armed() | nil,
          detail: :quiet | :tools | :everything,
          detail_own: :quiet | :tools | :everything | nil,
          pane: pane(),
          selection: selection() | nil,
          size: {non_neg_integer(), non_neg_integer()},
          answer: answer() | nil,
          gate: map() | nil,
          always: String.t() | nil,
          repair: {String.t(), String.t()} | nil,
          attached: %{optional(String.t()) => map()},
          audience: map() | nil,
          settings: settings() | nil,
          observer: %{cursor: non_neg_integer()} | nil,
          sessions: sessions() | nil,
          files: files() | nil,
          scratch: scratch() | nil,
          mcp_cursor: non_neg_integer(),
          mcp_secret: map() | nil,
          memory: memory() | nil,
          artifacts_page: ArtifactsPage.t() | nil,
          memory_page: MemoryPage.t() | nil,
          profiles_page: ProfilesPage.t() | nil,
          notifications_page: NotificationsPage.t() | nil,
          connections_page: ConnectionsPage.t() | nil,
          schedules_page: SchedulesPage.t() | nil,
          new_page: NewSessionPage.t() | nil,
          new_task: reference() | nil,
          new_start: map() | nil,
          hq: HQ.t() | nil,
          shell: shell() | nil,
          theme: Theme.t(),
          theme_warned: String.t() | nil,
          slow_render_ms: non_neg_integer(),
          on_quit: (-> any())
        }

  @typedoc """
  A window key that is armed but not yet acted on: `{agent_path, "x" | "d"}`.
  Both keys take a branch away, and a window is also where the user types, so
  neither acts on one press (Decision 83): the first press types the letter and
  arms, and only an immediate second press of the same key acts. Anything else
  typed clears it, which is why it lives here and not in the log — it is a
  keystroke, not a decision.
  """
  @type win_armed :: {String.t(), String.t()}

  @typedoc """
  Activated-pane state: which of the branch's agents is shown (nil = the root),
  where the transcript is scrolled (`:follow` sticks to the bottom; a row offset
  stays put while new content arrives), how many transcript entries there
  were when the user last scrolled, so the title can say how much arrived since, and the
  turns `e` turned the other way from the screen's level (TUI Decision 161), by number.
  """
  @type pane :: %{
          agent: String.t() | nil,
          scroll: :follow | non_neg_integer(),
          seen_entries: non_neg_integer(),
          open: MapSet.t(non_neg_integer())
        }

  @typedoc """
  A mouse selection in the activated pane. Both ends are *transcript*
  coordinates — `{visual_row, cell_col}`, the row absolute in the wrapped
  transcript — so new output and scrolling leave them where the user put them.
  It is view state like `pane`, never a fold over the log: a TUI restart comes
  back with nothing selected, and a reflow (resize) drops it.
  """
  @type point :: {non_neg_integer(), non_neg_integer()}
  @type selection :: %{anchor: point(), cursor: point(), dragging?: boolean()}

  @typedoc """
  Settings-page state: what the daemon says the settings are (`view`, every key with its
  value and the layer that set it), the config as loaded, for the models it detects, the
  scope picked with `s` (nil: the file each value came from), the cursor, the value being
  typed, and the open menu — a setting with choices (the models) shows them instead of
  asking you to type an identifier from memory.
  """
  @type settings :: %{
          view: Settings.view(),
          config: Troupe.Config.t(),
          scope: String.t() | nil,
          cursor: non_neg_integer(),
          editing: String.t() | nil,
          scroll: non_neg_integer(),
          status: String.t() | nil,
          picker: picker() | nil
        }

  @typedoc """
  An open menu: the choices offered, where the cursor sits, and whether one may be typed
  instead (past the end, for a model; a theme is one of the choices).
  """
  @type picker :: %{choices: [Settings.choice()], cursor: non_neg_integer(), typed?: boolean()}

  @typedoc """
  `/memory`'s page (root Decision 839): the facts as the daemon answered them, the
  brief's status, and the cursor over the facts, kind by kind as the page lists them.
  """
  @type memory :: %{
          facts: [map()],
          status: String.t(),
          path: String.t() | nil,
          cursor: non_neg_integer()
        }

  @typedoc """
  Command-palette state (Decision 119): the filter typed so far, the cursor over the
  rows it leaves, and where the palette was opened from — a command picked from a
  window acts on that window, and Esc goes back there. The rows themselves are a view
  over `commands`, the harness's table, computed when drawn (`View.palette_view/1`).
  """
  @type palette :: %{
          query: String.t(),
          cursor: non_neg_integer(),
          return_to: :command | {:window, String.t()}
        }

  @typedoc """
  A multiple-choice answer being assembled: which question it belongs to and the
  labels ticked so far. Held in the UI rather than the log because it is a
  cursor, not a decision — nothing outside this process may depend on it, and
  it is dropped the moment the question leaves `pending`.
  """
  @type answer :: %{call_id: String.t(), selected: [String.t()]} | QuestionDraft.t()

  @typedoc """
  Session-picker state: the sessions found on disk for the directory the TUI was
  opened in, and where the cursor sits. Read once when the page opens (`r`
  refreshes it), never while a frame is drawn. `archived` is the list of the
  archived ones instead (`/sessions archived`).
  """
  @type sessions :: %{
          entries: [Troupe.Client.summary()],
          cursor: non_neg_integer(),
          archived: boolean()
        }

  @typedoc """
  Files-panel state: the mount and directory being listed, what `fs.list`
  answered, where the cursor sits, and the file being previewed. `version` is
  the model's `files_version` as of the last listing, so an `fs_changed` that
  arrives while the panel is open reloads it.
  """
  @type files :: %{
          path: String.t(),
          entries: [map()],
          cursor: non_neg_integer(),
          preview: {String.t(), [String.t()]} | nil,
          error: String.t() | nil,
          version: non_neg_integer()
        }

  @typedoc """
  `/scratch`'s state (TUI Decision 159): where the cursor sits in the documents the
  model's cards list (`Model.scratch_documents/1`), and the one open in the pane, its
  window and name, the version read, its lines and how far it is scrolled. `version` is
  the model's `scratch_version` as last looked at: a newer card for the open document
  reads it again. `lost` holds the `{window, name}` of each document `scratch.list` marks
  lost, which no event says.
  """
  @type scratch :: %{
          cursor: non_neg_integer(),
          lost: MapSet.t({String.t(), String.t()}),
          version: non_neg_integer(),
          open:
            %{
              window: String.t(),
              name: String.t(),
              title: String.t(),
              version: pos_integer(),
              lines: [Model.line()],
              scroll: non_neg_integer()
            }
            | nil,
          error: String.t() | nil
        }

  @typedoc """
  The command this screen ran with `!` and that has not ended (Decision 152): what
  Esc and Ctrl-C kill. Its block is the model's, from the session's events; this is only
  which run is this screen's to kill, so a command another client ran is left alone.
  """
  @type shell :: %{run_id: String.t(), command: String.t()}

  def via(sid), do: {:via, Registry, {Troupe.Client.Registry, {:tui, sid}}}

  ## ExRatatui.App

  @impl true
  def mount(opts) do
    sid = Keyword.fetch!(opts, :session_id)
    :ok = Client.subscribe(sid)
    :ok = Client.subscribe_settings()
    model = rebuild(sid)
    ask_plane_link()
    # `troupe --prompt TEXT`: the command line opens holding it, the cursor after it, and
    # nothing is sent until Enter (Decision 150).
    prompt = Keyword.get(opts, :prompt) || ""

    state = %{
      session_id: sid,
      workspace: model.workspace,
      # The directory this window was opened in, where `/new` starts a session while a
      # plane's is on screen, and the session `/back` returns to (TUI Decision 151).
      home: model.workspace,
      back: nil,
      model: model,
      focus: :command,
      choice: nil,
      worktrees: [],
      worktrees_loading: false,
      worktrees_stale: false,
      cmd_text: prompt,
      cmd_pos: String.length(prompt),
      win_text: "",
      win_pos: 0,
      agents: Client.commands(sid),
      # `agents.list`'s rows by name, for the palette's agent rows (TUI Decision 156): read
      # when the palette first opens, not before the first frame.
      agent_rows: %{},
      # Whether this computer's daemon is signed in to a plane, as it last said, for the
      # palette's commands that need one: asked as the screen opens, and again as the palette
      # opens once the answer is a minute old; `nil` until it has answered.
      plane_linked: nil,
      plane_linked_at: nil,
      agents_page: nil,
      # The one agent picker: Ctrl-N's and Tab's.
      switcher: nil,
      commands: Client.command_table(sid),
      palette: nil,
      tick: 0,
      now: System.system_time(:millisecond),
      dirty: false,
      tick_scheduled: false,
      quit_armed: false,
      win_armed: nil,
      # How much of a transcript is open (TUI Decision 161): `transcript.detail`, read with
      # the theme, and the level `/detail` set for this session, which outranks it.
      detail: :quiet,
      detail_own: nil,
      pane: fresh_pane(),
      selection: nil,
      settings: nil,
      answer: nil,
      # The draft of an answer to a delegation at the gate (TUI Decision 157), or to an
      # agent's publication: who reads a new one, ticked from `audience`, the person's
      # teams as the daemon last said them when an agent asked.
      gate: nil,
      # The call whose Always allow is asking where its rule goes (`w`): this workspace
      # or everywhere, one more key on the box.
      always: nil,
      # The window whose message could not wake its session, its agent unable to start from
      # the log, and the message: `w` on an empty line wakes it past what it cannot read
      # (`session.repair`) and sends the message then.
      repair: nil,
      # An artifact attached to a window's message before it is sent, by window path:
      # `%{id, title, version}`, picked on `/artifacts` with `a`.
      attached: %{},
      audience: nil,
      observer: nil,
      sessions: nil,
      files: nil,
      scratch: nil,
      mcp_cursor: 0,
      mcp_page: nil,
      # The sign-in URL the daemon last answered, `%{name, url}`, shown on the page in
      # full for a person whose browser did not open (troupe-remote Decision 741).
      mcp_sign_in: nil,
      # A value a server needs, while it is typed: `%{name, key, field, scope, text}`. Its
      # text is drawn as dots and goes nowhere but `mcp.secret`.
      mcp_secret: nil,
      memory: nil,
      # `/artifacts` and `/memory`, the person's own things on the plane.
      artifacts_page: nil,
      memory_page: nil,
      # `/profiles` and `/profile <name>`: what a profile the person may use gives a session.
      profiles_page: nil,
      # `/notifications`: what the person chose to be told of and where, read-only.
      notifications_page: nil,
      # `/connections`: the servers that act as the person, and removing one.
      connections_page: nil,
      # `/schedules`: the schedules on this computer, from this machine's daemon.
      schedules_page: nil,
      # `/new`'s screen, and the start it is waiting on with its casting: one start at a
      # time, which goes on when the screen goes back to the form or closes.
      new_page: nil,
      new_task: nil,
      new_start: nil,
      hq: nil,
      shell: nil,
      # The person's theme, from `ui.theme` (`read_appearance/1`), and the value last said
      # to be one this Troupe does not know, so that is said once.
      theme: Theme.current(),
      theme_warned: nil,
      quitting: false,
      # Whether the screen reports the mouse, given back to it after a terminal editor; and
      # a frame drawn blank once an editor has had the terminal, so the next is drawn whole.
      mouse: Keyword.get(opts, :mouse_capture, false),
      repaint: false,
      size: initial_size(opts),
      slow_render_ms: Keyword.get(opts, :slow_render_ms, 0),
      on_quit: Keyword.get(opts, :on_quit, fn -> :ok end)
    }

    # `troupe resume` with no id opens on the picker: the newest session is live
    # behind it, and the list says what else this directory holds.
    state =
      case Keyword.get(opts, :page) do
        :sessions -> open_sessions(state)
        :hq -> open_hq(state, Keyword.get(opts, :plane))
        _ -> state
      end

    {:ok,
     state
     |> Map.merge(command_mode(sid))
     |> read_appearance()
     |> recheck_loop()
     |> refresh_worktrees()
     |> schedule_tick()}
  end

  # What command mode needs to know of a session (TUI Decision 155): whether it starts
  # branches (a pod runs one agent and starts none), the agent a plain line starts, and
  # the model its configuration names. A pod's configuration is its plane's, which this
  # machine does not read: its model is the one its agent says it called.
  defp command_mode(sid) do
    {_workspace, config} = Client.context(sid)
    branches? = not Client.remote?(sid)

    %{
      branches?: branches?,
      default_agent: config.default_agent || "build",
      facts: %{model: if(branches?, do: config.model)}
    }
  end

  # After an editor has had the terminal, the screen it gives back is blank while the
  # renderer remembers the last frame, and draws only what differs from it: one blank
  # frame first makes the two agree, and the next is drawn whole (TUI Decision 156).
  @impl true
  def render(%{repaint: true}, frame) do
    send(self(), :repainted)

    [
      {%ExRatatui.Widgets.Clear{},
       %ExRatatui.Layout.Rect{x: 0, y: 0, width: frame.width, height: frame.height}}
    ]
  end

  def render(state, frame) do
    if state.slow_render_ms > 0, do: Process.sleep(state.slow_render_ms)
    trace_first_frame()
    View.render(state, frame)
  end

  # TROUPE_TRACE_STARTUP=1 prints the wall-clock time from VM start to the first frame.
  defp trace_first_frame do
    if System.get_env("TROUPE_TRACE_STARTUP") &&
         not :persistent_term.get({__MODULE__, :first_frame}, false) do
      :persistent_term.put({__MODULE__, :first_frame}, true)
      {ms, _} = :erlang.statistics(:wall_clock)
      IO.puts(:stderr, "troupe: first TUI frame #{ms} ms after VM start")
    end
  end

  # After switching sessions the old session's actors may still be publishing:
  # anything from a session this window no longer shows is not ours to fold in.
  @impl true
  def handle_info({:troupe_event, %{session_id: other}}, %{session_id: sid} = state)
      when other != sid,
      do: {:noreply, state, render?: false}

  def handle_info({:troupe_event, %{type: :llm_delta} = event}, state) do
    state = state |> apply_event(event) |> drain_mailbox()
    {:noreply, schedule_tick(%{state | dirty: true}), render?: false}
  end

  def handle_info({:troupe_event, event}, state) do
    state =
      if event.type in [:memory_changed, "memory_changed"], do: memory_heard(state), else: state

    {:noreply, state |> apply_event(event) |> Map.put(:dirty, true) |> schedule_tick(),
     render?: false}
  end

  def handle_info(:tick, state) do
    state = %{
      state
      | tick: state.tick + 1,
        now: System.system_time(:millisecond),
        tick_scheduled: false
    }

    state = state |> resume_follow() |> refresh_files() |> refresh_scratch()
    needs_blink = Enum.any?(Model.windows(state.model), &(&1.state in [:running, :needs_input]))

    if state.dirty or needs_blink do
      {:noreply, schedule_tick(%{state | dirty: false}, if(state.dirty, do: @tick_ms, else: 120)),
       render?: true}
    else
      {:noreply, state, render?: false}
    end
  end

  # Test seam: render synchronously regardless of dirtiness.
  # A fleet `summary` updates the HQ list in place; with HQ closed there is
  # nothing to update and the message is dropped. It asks for a frame itself: with
  # every window at rest nothing else is ticking.
  def handle_info({:troupe_fleet, _plane, session_id, diff}, %{hq: hq} = state) when hq != nil do
    state = %{state | hq: HQ.summary(hq, session_id, diff), dirty: true}
    {:noreply, schedule_tick(state), render?: false}
  end

  def handle_info({:troupe_fleet, _plane, _session_id, _diff}, state),
    do: {:noreply, state, render?: false}

  # A settings file changed, here or in another client (#57): an open settings page reads
  # them again, so a model picked in the desktop app is on it without a key pressed, and a
  # changed `ui` key is read again, so a theme picked there is the one drawn here (#228),
  # as is `transcript.detail` (TUI Decision 161).
  def handle_info({:troupe_settings_changed, %{"scope" => "memory"}}, %{memory_page: %{}} = state),
    do: {:noreply, schedule_tick(memory_heard(state)), render?: false}

  def handle_info({:troupe_settings_changed, changed}, state) do
    ui? =
      changed
      |> Map.get("keys")
      |> List.wrap()
      |> Enum.any?(&(String.starts_with?(&1, "ui.") or String.starts_with?(&1, "transcript.")))

    if ui? or state.settings != nil do
      state = if ui?, do: read_appearance(state), else: state
      state = if state.settings, do: refresh_settings(state), else: state
      {:noreply, schedule_tick(%{state | dirty: true}), render?: false}
    else
      {:noreply, state, render?: false}
    end
  end

  # An agent was saved or deleted, here or in the desktop app (root Decision 841): the
  # palette's rows, and the `/agents` page when it is open, are read again, and an edit
  # open on that agent is told (root Decision 852).
  def handle_info({:troupe_agents_changed, changed}, state) do
    state =
      case state.agents_page do
        %{} = page -> %{state | agents_page: Agents.heard(page, changed)}
        nil -> state
      end

    {:noreply, schedule_tick(%{agents_changed(state) | dirty: true}), render?: false}
  end

  # The palette's agent rows, asked for when it first opened (`ask_agent_rows/1`); an
  # answer for a session no longer on screen is not this screen's.
  def handle_info({:agent_rows, sid, rows}, %{session_id: sid} = state),
    do: {:noreply, schedule_tick(%{state | agent_rows: rows, dirty: true}), render?: false}

  def handle_info({:agent_rows, _sid, _rows}, state), do: {:noreply, state, render?: false}

  # Whether the daemon is signed in to a plane, asked as the screen or the palette opened.
  def handle_info({:plane_linked, linked?}, state) do
    state = %{
      state
      | plane_linked: linked?,
        plane_linked_at: System.monotonic_time(:millisecond),
        dirty: true
    }

    {:noreply, schedule_tick(state), render?: false}
  end

  def handle_info(:repainted, state), do: {:noreply, %{state | repaint: false}, render?: true}

  # The editor runs once the frame that says so is drawn (TUI Decision 156): it holds the
  # terminal, or a window of its own, until the person closes it.
  def handle_info({:run_editor, request}, %{agents_page: %{} = page} = state) do
    # A name typed for a new agent is not yet checked, so it never makes the path; and the
    # file is new and unguessable, never one somebody left in the shared temp directory.
    slug = String.replace(request.name, ~r/[^A-Za-z0-9_-]/, "_")
    nonce = 9 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
    path = Path.join(System.tmp_dir!(), "troupe-agent-#{slug}-#{nonce}.md")

    {terminal?, outcome} =
      case write_temp(path, request.text) do
        :ok ->
          edited = edit_temp(path, state.mouse)
          File.rm(path)
          edited

        {:error, _reason} = failed ->
          {false, failed}
      end

    page = Agents.edited(%{page | status: nil}, state.session_id, request, outcome)
    state = %{state | agents_page: page, repaint: terminal?, dirty: true}
    {:noreply, schedule_tick(state), render?: false}
  end

  def handle_info({:run_editor, _request}, state), do: {:noreply, state, render?: false}

  def handle_info({:run_memory_editor, request}, %{memory_page: %{} = page} = state) do
    nonce = 9 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
    path = Path.join(System.tmp_dir!(), "troupe-memory-#{nonce}.md")

    {terminal?, outcome} =
      case write_temp(path, request.text <> "\n") do
        :ok ->
          edited = edit_temp(path, state.mouse)
          File.rm(path)
          edited

        {:error, _reason} = failed ->
          {false, failed}
      end

    state = %{
      state
      | memory_page: MemoryPage.edited(page, request, outcome),
        repaint: terminal?,
        dirty: true
    }

    {:noreply, schedule_tick(state), render?: false}
  end

  def handle_info({:run_memory_editor, _request}, state), do: {:noreply, state, render?: false}

  # A trigger of the person's own in their editor (root #1281): the file is new and
  # unguessable, gone once read back, and what it says is put at the plane.
  def handle_info({:run_trigger_editor, form}, state) do
    nonce = 9 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
    path = Path.join(System.tmp_dir!(), "troupe-trigger-#{nonce}.txt")

    {terminal?, outcome} =
      case write_temp(path, form.text) do
        :ok ->
          edited = edit_temp(path, state.mouse)
          File.rm(path)
          edited

        {:error, _reason} = failed ->
          {false, failed}
      end

    said =
      case outcome do
        {:ok, text} -> Client.own_trigger_put(state.session_id, form, text)
        {:error, reason} -> {:error, "the trigger was not put: #{reason}"}
      end

    {_ok_or_error, sentence} = said
    state = notice(%{state | repaint: terminal?, dirty: true}, sentence)
    {:noreply, schedule_tick(state), render?: false}
  end

  def handle_info(:force_render, state),
    do: {:noreply, %{state | now: System.system_time(:millisecond), dirty: false}, render?: true}

  # What the session said about the loop the status line shows (`recheck_loop/1`). Kept
  # only while it runs; an error says nothing either way, and the next check asks again.
  def handle_info({:loop_checked, sid, id, answer}, %{session_id: sid} = state) do
    case answer do
      {:ok, %{"state" => "running"}} ->
        {:noreply, state, render?: false}

      {:ok, _stopped_or_none} ->
        state = %{state | model: Model.loop_ended(state.model, id), dirty: true}
        {:noreply, schedule_tick(state), render?: false}

      {:error, _reason} ->
        {:noreply, state, render?: false}
    end
  end

  # A page of history asked for at the top of the pane (`earlier_at_top/1`), drawn above
  # what is there; one asked before the screen changed what it holds is dropped.
  def handle_info({:earlier, sid, path, before, answer}, %{session_id: sid} = state) do
    case {Model.earlier(state.model, path), answer} do
      {%{before: ^before, loading: true}, {:ok, page}} ->
        state = keep_place(state, &Model.prepend(&1, path, page.events, page.more, page.first))
        {:noreply, schedule_tick(%{state | dirty: true}), render?: false}

      {%{before: ^before, loading: true}, {:error, reason}} ->
        state = %{state | model: Model.earlier_failed(state.model, path)}
        state = notice(state, "the earlier events did not load: " <> to_message(reason))
        {:noreply, schedule_tick(%{state | dirty: true}), render?: false}

      _stale ->
        {:noreply, state, render?: false}
    end
  end

  # A branch command mode said it was starting (TUI Decision 155), started once that line
  # has been drawn: the session it creates takes a moment, and the person has been told.
  def handle_info({:start_command, sid, agent, name, args}, %{session_id: sid} = state) do
    state =
      case Client.start_command(sid, agent, name, args, "never") do
        {:ok, _window} -> state
        {:error, reason} -> notice(state, "/#{name} did not start: " <> to_message(reason))
      end

    {:noreply, schedule_tick(%{state | dirty: true}), render?: false}
  end

  def handle_info({:start_branch, sid, agent, where, prompt}, %{session_id: sid} = state) do
    mode = if where == :worktree, do: "always", else: "never"

    state =
      case Client.dispatch(sid, agent, %{prompt: prompt, worktree: mode}) do
        {:ok, _window} -> state
        {:error, reason} -> notice(state, "#{agent} did not start: " <> to_message(reason))
      end

    {:noreply, schedule_tick(%{state | dirty: true}), render?: false}
  end

  # The worktrees command mode lists, as the daemon last said them; a refresh asked for
  # while one was out is made now.
  def handle_info({:worktrees, sid, answer}, %{session_id: sid} = state) do
    state = %{state | worktrees_loading: false}

    state =
      case answer do
        {:ok, trees} -> %{state | worktrees: trees}
        {:error, _reason} -> state
      end

    state = if state.worktrees_stale, do: refresh_worktrees(state), else: state
    {:noreply, schedule_tick(%{state | dirty: true}), render?: false}
  end

  # The start `/new`'s screen is waiting on: the plane's wait for a place, then the session,
  # or why not. One start at a time: going back to the form, or closing the screen, leaves
  # it running, and its answer is still this screen's.
  def handle_info({:new_session_wait, ref, step}, %{new_task: ref, new_page: %{} = page} = state) do
    start = state.new_start && %{state.new_start | done: 1, queued: true, waiting: true}
    state = %{state | new_page: NewSessionPage.waiting(page, step), new_start: start}
    {:noreply, notice(state, waiting_line(start, step)), render?: true}
  end

  # The plane asked which team: the form comes back, on the casting steps or on the form
  # alike, with the question open on the names it gave. A team this machine remembers for
  # the profile, and one of those named, sends the create again at once.
  def handle_info(
        {:new_session_done, ref, {:error, {:choose_team, teams}}},
        %{new_task: ref, new_page: %{} = page} = state
      ) do
    state = %{state | new_task: nil, new_start: nil}

    case NewSessionPage.choose_team(page, teams) do
      {:ok, page} ->
        {:noreply, %{state | new_page: page}, render?: true}

      {:start, page, origin, params} ->
        {:noreply, start_new(%{state | new_page: page}, origin, params), render?: true}
    end
  end

  # The screen closed while the start ran: the curtain line says how it ended, and the
  # session is in /sessions; nothing is taken from what is on screen now.
  def handle_info({:new_session_done, ref, result}, %{new_task: ref, new_page: nil} = state) do
    title = (state.new_start && state.new_start.title) || "The new session"
    state = %{state | new_task: nil, new_start: nil}

    said =
      case result do
        {:ok, sid} -> "#{title} started (#{sid}); /sessions shows it"
        {:error, reason} -> "#{title} did not start: #{to_message(reason)}"
      end

    {:noreply, notice(state, said), render?: true}
  end

  # Back on the form when it failed: the form is offered as it is, and the curtain line
  # says why.
  def handle_info(
        {:new_session_done, ref, {:error, reason}},
        %{new_task: ref, new_page: %{casting: nil} = page} = state
      ) do
    title = (state.new_start && state.new_start.title) || "The new session"

    state = %{
      state
      | new_task: nil,
        new_start: nil,
        new_page: NewSessionPage.settled(page)
    }

    {:noreply, notice(state, "#{title} did not start: #{to_message(reason)}"), render?: true}
  end

  # A session here on an agent the screen named: a line typed on its command line starts
  # that agent, as a session the agent picker started always did.
  def handle_info({:new_session_done, ref, {:ok, sid}}, %{new_task: ref} = state) do
    casting = state.new_start
    agent = casting && casting.where == :local && casting.named_agent

    state = %{
      state
      | new_task: nil,
        new_start: nil,
        new_page: nil,
        focus: :command,
        switcher: nil
    }

    said =
      if agent,
        do: "new session #{sid} on #{agent}: a line typed here starts #{agent}; ",
        else: "new session #{sid}; "

    state = adopt(state, sid, said <> "/back returns to #{state.session_id}")
    state = if agent, do: %{state | choice: %{agent: agent, where: :checkout}}, else: state
    {:noreply, state, render?: true}
  end

  def handle_info(
        {:new_session_done, ref, {:error, reason}},
        %{new_task: ref, new_page: %{} = page} = state
      ),
      do:
        {:noreply,
         %{
           state
           | new_task: nil,
             new_start: nil,
             new_page: NewSessionPage.failed(page, to_message(reason))
         }, render?: true}

  # What the start screen's files and instruction came to (#1595), once the session is
  # on screen: only what did not go is said, on the curtain line.
  def handle_info({:new_session_handed, _sid, nil}, state), do: {:noreply, state}

  def handle_info({:new_session_handed, sid, said}, state) do
    said = if state.session_id == sid, do: said, else: "#{sid}: #{said}"
    {:noreply, notice(state, said), render?: true}
  end

  def handle_info(
        {:new_session_wait, ref, _step},
        %{new_task: ref, new_start: %{} = start} = state
      ),
      do:
        {:noreply, %{state | new_start: %{start | done: 1, queued: true, waiting: true}},
         render?: false}

  def handle_info({:new_session_wait, _ref, _step}, state), do: {:noreply, state, render?: false}
  def handle_info({:new_session_done, _ref, _result}, state), do: {:noreply, state, render?: false}

  # This computer's daemon link came up or went down: `/new`'s "On this computer" follows
  # it. Coming up, the agents are read again off this process before the page switches on;
  # going down, the page greys and asks after the daemon until it is back.
  def handle_info({:troupe_daemon_link, true}, %{new_page: %{} = page} = state) do
    check_daemon(page)
    {:noreply, state, render?: false}
  end

  def handle_info({:troupe_daemon_link, false}, %{new_page: %{} = page} = state) do
    if page.daemon_up, do: check_daemon_later()
    state = %{state | new_page: NewSessionPage.daemon(page, false), dirty: true}
    {:noreply, schedule_tick(state), render?: false}
  end

  def handle_info(:new_page_daemon_check, %{new_page: %{daemon_up: false} = page} = state) do
    check_daemon(page)
    {:noreply, state, render?: false}
  end

  def handle_info({:new_page_daemon, up?, agents}, %{new_page: %{} = page} = state) do
    unless up?, do: check_daemon_later()
    state = %{state | new_page: NewSessionPage.daemon(page, up?, agents), dirty: true}
    {:noreply, schedule_tick(state), render?: false}
  end

  def handle_info(_msg, state), do: {:noreply, state, render?: false}

  # A scrolled-up pane that ends up at the bottom (because the transcript shrank) follows
  # the tail again, the same way scrolling down to the bottom does.
  defp resume_follow(%{pane: %{scroll: n}} = state) when is_integer(n) do
    case View.pane_geometry(state) do
      %{follow?: true} -> follow(state)
      _ -> state
    end
  end

  defp resume_follow(state), do: state

  @impl true
  def handle_event(%Key{kind: "release"}, state), do: {:noreply, state, render?: false}

  # While a command this screen ran with `!` runs, Ctrl-C kills it and arms nothing, as it
  # would in a terminal (Decision 152).
  def handle_event(%Key{code: "c", modifiers: ["ctrl"]}, %{shell: %{} = run} = state),
    do: {:noreply, kill_shell(%{state | quit_armed: false}, run)}

  def handle_event(%Key{code: "c", modifiers: ["ctrl"]}, %{quit_armed: true} = state) do
    state.on_quit.()
    {:stop, state}
  end

  def handle_event(%Key{code: "c", modifiers: ["ctrl"]}, state),
    do: {:noreply, %{state | quit_armed: true}}

  def handle_event(%Key{code: code, modifiers: ["ctrl"]}, state) when code in ["d", "q"] do
    state.on_quit.()
    {:stop, state}
  end

  # Ctrl-K opens the palette wherever nothing is typed yet; with text on the line it is
  # still the editor's kill-to-end (Decision 88).
  def handle_event(%Key{code: "k", modifiers: ["ctrl"]}, %{focus: :command, cmd_text: ""} = state),
    do: {:noreply, open_palette(%{state | quit_armed: false})}

  def handle_event(
        %Key{code: "k", modifiers: ["ctrl"]},
        %{focus: {:window, _}, win_text: ""} = state
      ),
      do: {:noreply, open_palette(%{state | quit_armed: false})}

  # Ctrl-N opens the agent picker to start what is typed on, and where.
  def handle_event(%Key{code: "n", modifiers: ["ctrl"]}, %{focus: :command} = state),
    do: {:noreply, open_chooser(%{state | quit_armed: false})}

  def handle_event(%Key{} = key, %{focus: :command} = state) do
    state = %{state | quit_armed: false}

    case local_answer(key, state, nil) do
      {:answered, state} -> finish(state)
      :pass -> finish(command_key(key, state))
    end
  end

  def handle_event(%Key{} = key, %{focus: :palette} = state),
    do: finish(palette_key(key, %{state | quit_armed: false}))

  def handle_event(%Key{} = key, %{focus: :settings} = state),
    do: {:noreply, settings_key(key, %{state | quit_armed: false})}

  def handle_event(%Key{} = key, %{focus: :observer} = state),
    do: {:noreply, observer_key(key, %{state | quit_armed: false})}

  def handle_event(%Key{} = key, %{focus: :sessions} = state),
    do: {:noreply, sessions_key(key, %{state | quit_armed: false})}

  def handle_event(%Key{} = key, %{focus: :files} = state),
    do: {:noreply, files_key(key, %{state | quit_armed: false})}

  def handle_event(%Key{} = key, %{focus: :scratch} = state),
    do: {:noreply, scratch_key(key, %{state | quit_armed: false})}

  def handle_event(%Key{} = key, %{focus: :mcp, mcp_secret: %{}} = state),
    do: {:noreply, secret_key(key, %{state | quit_armed: false})}

  def handle_event(%Key{} = key, %{focus: :mcp} = state),
    do: {:noreply, mcp_key(key, %{state | quit_armed: false})}

  def handle_event(%Key{} = key, %{focus: :memory} = state),
    do: {:noreply, memory_key(key, %{state | quit_armed: false})}

  def handle_event(%Key{} = key, %{focus: :artifacts} = state),
    do: {:noreply, artifacts_key(key, %{state | quit_armed: false})}

  def handle_event(%Key{} = key, %{focus: :own_memory} = state),
    do: {:noreply, own_memory_key(key, %{state | quit_armed: false})}

  def handle_event(%Key{} = key, %{focus: :profiles} = state),
    do: {:noreply, profiles_key(key, %{state | quit_armed: false})}

  def handle_event(%Key{} = key, %{focus: :notifications} = state),
    do: {:noreply, notifications_key(key, %{state | quit_armed: false})}

  def handle_event(%Key{} = key, %{focus: :connections} = state),
    do: {:noreply, connections_key(key, %{state | quit_armed: false})}

  def handle_event(%Key{} = key, %{focus: :schedules} = state),
    do: {:noreply, schedules_key(key, %{state | quit_armed: false})}

  def handle_event(%Key{} = key, %{focus: :hq} = state),
    do: {:noreply, hq_key(key, %{state | quit_armed: false})}

  def handle_event(%Key{} = key, %{focus: :new_session} = state),
    do: {:noreply, new_page_key(key, %{state | quit_armed: false})}

  def handle_event(%Key{} = key, %{focus: :agents} = state),
    do: {:noreply, agents_key(key, %{state | quit_armed: false})}

  def handle_event(%Key{} = key, %{focus: :switcher} = state),
    do: {:noreply, switcher_key(key, %{state | quit_armed: false})}

  def handle_event(%Key{} = key, %{focus: {:window, path}} = state) do
    if Map.has_key?(state.model.windows, path) do
      state = disarm(%{state | quit_armed: false}, key)

      case local_answer(key, state, path) do
        {:answered, state} -> {:noreply, state}
        :pass -> {:noreply, window_key(key, path, state)}
      end
    else
      handle_event(key, to_command_line(state))
    end
  end

  # A reflow moves every wrapped row, so transcript coordinates no longer point at
  # the text the user selected: drop the selection rather than highlight the wrong cells.
  def handle_event(%Resize{width: w, height: h}, state),
    do: {:noreply, %{state | size: {w, h}, selection: nil}}

  # Bracketed paste arrives as one %Paste{} event, not a stream of keys. Insert the
  # raw text where the user is focused: the command line, an active window's input box,
  # or a settings field.
  def handle_event(%Paste{content: content}, state) do
    state = %{state | quit_armed: false}

    case state.focus do
      :command ->
        {:noreply, put_cmd(state, Input.insert(cmd_input(state), content))}

      {:window, _} ->
        {:noreply, %{put_win(state, Input.insert(win_input(state), content)) | win_armed: nil}}

      :observer ->
        {:noreply, state, render?: false}

      :sessions ->
        {:noreply, state, render?: false}

      :files ->
        {:noreply, state, render?: false}

      :scratch ->
        {:noreply, state, render?: false}

      :mcp ->
        case state.mcp_secret do
          %{text: text} = asking ->
            {:noreply, %{state | mcp_secret: %{asking | text: text <> String.trim(content)}}}

          nil ->
            {:noreply, state, render?: false}
        end

      :memory ->
        {:noreply, state, render?: false}

      :artifacts ->
        {:noreply, state, render?: false}

      :own_memory ->
        {:noreply, %{state | memory_page: MemoryPage.paste(state.memory_page, content)}}

      :profiles ->
        {:noreply, state, render?: false}

      :notifications ->
        {:noreply, state, render?: false}

      :connections ->
        {:noreply, state, render?: false}

      :schedules ->
        {:noreply, state, render?: false}

      :hq ->
        {:noreply, state, render?: false}

      :new_session ->
        {:noreply, %{state | new_page: NewSessionPage.paste(state.new_page, content)}}

      :palette ->
        {:noreply, state, render?: false}

      :switcher ->
        {:noreply, state, render?: false}

      :agents ->
        {:noreply, %{state | agents_page: Agents.paste(state.agents_page, content)}}

      :settings ->
        {:noreply, paste_into_settings(state, content)}
    end
  end

  def handle_event(%Mouse{kind: "down"}, %{focus: focus} = state)
      when focus in [
             :settings,
             :observer,
             :sessions,
             :files,
             :scratch,
             :mcp,
             :memory,
             :artifacts,
             :own_memory,
             :profiles,
             :notifications,
             :connections,
             :schedules,
             :hq,
             :palette,
             :agents,
             :switcher
           ],
      do: {:noreply, state, render?: false}

  # Click-drag inside the transcript selects text: with mouse reporting on the
  # terminal's own selection is gone, so Troupe owns one (Decision 82). A press
  # that lands anywhere but the transcript's interior is a tile click and falls
  # through to the clause below.
  def handle_event(
        %Mouse{kind: "down", button: "left", x: x, y: y},
        %{focus: {:window, _}} = state
      ) do
    case pane_point(state, x, y) do
      nil ->
        clicked_tile(state, x, y)

      point ->
        {:noreply, %{state | selection: %{anchor: point, cursor: point, dragging?: true}},
         render?: false}
    end
  end

  def handle_event(%Mouse{kind: "down", button: "left", x: x, y: y}, state),
    do: clicked_tile(state, x, y)

  # Dragging past the top or bottom row scrolls, so a selection can grow beyond
  # the viewport; the cursor is clamped into the interior, and because both ends
  # are absolute transcript rows the scroll leaves the far end where it was.
  def handle_event(
        %Mouse{kind: "drag", button: "left", x: x, y: y},
        %{selection: %{dragging?: true} = sel, focus: {:window, _}} = state
      ) do
    case View.pane_geometry(state) do
      nil ->
        {:noreply, state, render?: false}

      g ->
        state =
          case View.pane_edge(g, y) do
            :above -> scroll_by(state, -1)
            :below -> scroll_by(state, 1)
            nil -> state
          end

        cursor = clamped_point(View.pane_geometry(state), x, y) || sel.cursor
        {:noreply, %{state | selection: %{sel | cursor: cursor}}}
    end
  end

  # Release ends the drag and copies: click-drag-release putting text on the
  # clipboard is the muscle memory mouse reporting took away. A press with no
  # drag selected nothing, so it clears rather than copying one cell.
  def handle_event(%Mouse{kind: "up", button: "left"}, %{selection: %{} = sel} = state) do
    if sel.anchor == sel.cursor,
      do: {:noreply, %{state | selection: nil}, render?: false},
      else: {:noreply, copy_selection(%{state | selection: %{sel | dragging?: false}})}
  end

  # The wheel scrolls whatever is under focus: the pane's transcript, the observer's
  # cursor, or the settings help. Three rows per notch, like a terminal. A notch up with
  # the pane already at its top pages the history in as PgUp does.
  def handle_event(%Mouse{kind: kind}, state) when kind in ["scroll_up", "scroll_down"] do
    step = if kind == "scroll_up", do: -3, else: 3

    case state.focus do
      {:window, _} when step < 0 ->
        {:noreply, state |> earlier_at_top() |> scroll_by(step)}

      {:window, _} ->
        {:noreply, scroll_by(state, step)}

      :observer ->
        {rows, cursor} = View.observer_view(state)
        cursor = cursor |> Kernel.+(div(step, 3)) |> max(0) |> min(max(length(rows) - 1, 0))
        {:noreply, %{state | observer: %{state.observer | cursor: cursor}}}

      :sessions ->
        {entries, cursor} = View.sessions_view(state)
        cursor = cursor |> Kernel.+(div(step, 3)) |> max(0) |> min(max(length(entries) - 1, 0))
        {:noreply, %{state | sessions: %{state.sessions | cursor: cursor}}}

      :files ->
        {entries, cursor} = View.files_view(state)
        cursor = cursor |> Kernel.+(div(step, 3)) |> max(0) |> min(max(length(entries) - 1, 0))
        {:noreply, %{state | files: %{state.files | cursor: cursor}}}

      :scratch ->
        {:noreply, scratch_move(state, step)}

      :mcp ->
        count = length(View.mcp_entries(state))
        cursor = state.mcp_cursor |> Kernel.+(div(step, 3)) |> max(0) |> min(max(count - 1, 0))
        {:noreply, %{state | mcp_cursor: cursor}}

      :settings when state.settings.picker != nil ->
        p = state.settings.picker
        cursor = p.cursor |> Kernel.+(div(step, 3)) |> max(0) |> min(picker_last(p))
        {:noreply, put_settings(state, picker: %{p | cursor: cursor})}

      :settings ->
        {:noreply, put_settings(state, scroll: max(state.settings.scroll + step, 0))}

      :palette ->
        {:noreply, move_cursor(state, div(step, 3))}

      :agents ->
        {:noreply, agents_key(%Key{code: if(step < 0, do: "up", else: "down")}, state)}

      :switcher ->
        {:noreply, switcher_key(%Key{code: if(step < 0, do: "up", else: "down")}, state)}

      :profiles ->
        {:noreply, profiles_wheel(state, step)}

      :notifications ->
        {:noreply,
         %{state | notifications_page: NotificationsPage.scroll(state.notifications_page, step)}}

      :schedules ->
        {:noreply, %{state | schedules_page: SchedulesPage.move(state.schedules_page, step)}}

      :connections ->
        {:noreply, %{state | connections_page: ConnectionsPage.move(state.connections_page, step)}}

      _ ->
        {:noreply, state, render?: false}
    end
  end

  def handle_event(_event, state), do: {:noreply, state, render?: false}

  # `/quit`, from the line or the palette, is the one command that ends the app.
  defp finish(%{quitting: true} = state) do
    state.on_quit.()
    {:stop, state}
  end

  defp finish(state), do: {:noreply, state}

  # An armed `x`/`d` (Decision 83) must be confirmed by the very next keystroke:
  # any other key — including more typing — takes the arming away, so the letter
  # stays in the input box as text and nothing is cancelled or dismissed.
  defp disarm(%{win_armed: {_path, code}} = state, %Key{code: pressed}) when pressed != code,
    do: %{state | win_armed: nil}

  defp disarm(state, _key), do: state

  # A press outside the transcript: the tiles are the only other thing a click means.
  defp clicked_tile(state, x, y) do
    case clicked_window(state, x, y) do
      nil -> {:noreply, state, render?: false}
      path when state.focus == {:window, path} -> {:noreply, follow(state)}
      path -> {:noreply, activate(%{state | quit_armed: false}, path)}
    end
  end

  # The transcript coordinate under a screen cell, or nil when there is no pane
  # or the cell is not inside it.
  defp pane_point(state, x, y) do
    case View.pane_geometry(state) do
      nil -> nil
      g -> View.pane_point(g, x, y)
    end
  end

  # While dragging, a pointer outside the interior still has to move the cursor:
  # clamp it to the nearest cell inside instead of dropping the event.
  defp clamped_point(nil, _x, _y), do: nil

  defp clamped_point(g, x, y) do
    x = x |> max(g.left.x + 1) |> min(g.left.x + g.inner_w)
    y = y |> max(g.left.y + 1) |> min(g.left.y + g.inner_h)
    View.pane_point(g, x, y)
  end

  # Command mode has rows, not tiles: a click on a branch's opens it (TUI Decision 155).
  defp clicked_window(%{focus: :command} = state, x, y), do: View.branch_at(state, x, y)

  # Hit-test a click against the tiles using the same layout the view draws.
  defp clicked_window(%{size: {w, h}} = state, x, y) do
    windows = Model.windows(state.model)
    {strip, _pane, _status, _cmd} = View.layout(w, h, match?({:window, _}, state.focus))

    strip
    |> View.tile_rects(length(windows))
    |> Enum.zip(windows)
    |> Enum.find_value(fn {r, win} ->
      if x >= r.x and x < r.x + r.width and y >= r.y and y < r.y + r.height, do: win.path
    end)
  end

  defp clicked_window(_state, _x, _y), do: nil

  defp initial_size(opts) do
    case {Keyword.get(opts, :width), Keyword.get(opts, :height)} do
      {w, h} when is_integer(w) and is_integer(h) -> {w, h}
      _ -> terminal_size()
    end
  end

  defp terminal_size do
    case ExRatatui.terminal_size() do
      {w, h} when is_integer(w) and is_integer(h) -> {w, h}
      _ -> {80, 24}
    end
  rescue
    _ -> {80, 24}
  end

  ## Command line keys

  # Esc kills the command this screen ran while it runs, and leaves what is typed.
  defp command_key(%Key{code: "esc"}, %{shell: %{} = run} = state), do: kill_shell(state, run)
  # An agent chosen for the next line is forgotten before what is typed is.
  defp command_key(%Key{code: "esc"}, %{choice: %{}} = state), do: %{state | choice: nil}
  defp command_key(%Key{code: "esc"}, state), do: put_cmd(state, "")

  defp command_key(%Key{code: "tab"}, state),
    do: put_cmd(state, complete_command(state.cmd_text, state))

  # A newline in the box rather than running the command: any modifier on Enter,
  # and Ctrl-J. The box holds multiline (typed or pasted) input, folded to a
  # `<pasted N lines>` marker in the title. Shift-Enter alone is not enough:
  # most terminals send a bare `\r` for it, indistinguishable from Enter.
  defp command_key(%Key{code: "enter", modifiers: mods}, state) when mods != [],
    do: put_cmd(state, Input.insert(cmd_input(state), "\n"))

  defp command_key(%Key{code: "j", modifiers: ["ctrl"]}, state),
    do: put_cmd(state, Input.insert(cmd_input(state), "\n"))

  defp command_key(%Key{code: "enter"}, %{cmd_text: ""} = state) do
    case Model.windows(state.model) do
      [] -> state
      ws -> activate(state, (Enum.find(ws, &(&1.state == :needs_input)) || hd(ws)).path)
    end
  end

  defp command_key(%Key{code: "enter"}, state), do: run_command(state, String.trim(state.cmd_text))

  defp command_key(%Key{code: <<d>>}, %{cmd_text: ""} = state) when d in ?1..?9 do
    case Enum.at(Model.windows(state.model), d - ?1) do
      nil -> state
      w -> activate(state, w.path)
    end
  end

  # `/` on an empty line opens the palette rather than typing a slash the box already
  # shows (Decision 119); the rest of the command is typed into the palette's filter.
  defp command_key(%Key{code: "/", modifiers: mods}, %{cmd_text: ""} = state)
       when mods in [[], ["shift"]],
       do: open_palette(state)

  defp command_key(%Key{code: code, modifiers: mods} = key, state)
       when byte_size(code) >= 1 and mods in [[], ["shift"]] do
    if String.length(code) == 1,
      do: put_cmd(state, Input.insert(cmd_input(state), code)),
      else: editing_key(key, state)
  end

  defp command_key(key, state), do: editing_key(key, state)

  # Motions and deletions the editor owns (Decision 88): they come last, so
  # every binding above — Esc, Tab, Enter, a digit that picks a window — wins.
  defp editing_key(key, %{focus: :command} = state) do
    case Input.key(key, cmd_input(state)) do
      {:ok, input} -> put_cmd(state, input)
      :pass -> state
    end
  end

  defp editing_key(key, state) do
    case Input.key(key, win_input(state)) do
      {:ok, input} -> put_win(state, input)
      :pass -> state
    end
  end

  # The command line and a window's input box as `{text, cursor}` pairs, and the
  # two ways back: a bare string puts the cursor at its end (a completion, a
  # clear), a pair keeps the cursor the editor chose.
  defp cmd_input(%{cmd_text: text, cmd_pos: pos}), do: {text, pos}
  defp win_input(%{win_text: text, win_pos: pos}), do: {text, pos}

  defp put_cmd(state, text) when is_binary(text), do: put_cmd(state, {text, String.length(text)})

  defp put_cmd(state, {text, pos}),
    do: %{state | cmd_text: text, cmd_pos: Input.clamp(text, pos)}

  defp put_win(state, text) when is_binary(text), do: put_win(state, {text, String.length(text)})

  defp put_win(state, {text, pos}),
    do: %{state | win_text: text, win_pos: Input.clamp(text, pos)}

  # The built-ins this client runs itself, one clause of `builtin/4` each. How each is
  # typed, described and aliased is the harness's table (`state.commands`, Decision
  # 698); this is only which of them the TUI implements, and the suite holds the two
  # equal, so a command added to the table without a clause here fails a test rather
  # than being dispatched as an agent.
  @builtins ~w(new cancel dismiss merge discard compact effort temperature goal loop steer invite uninvite share lifespan sensitive proposal triggers trigger schedules bundle repo sessions archive
               unarchive rename keep agent back hq observer files retry
               scratch upload save publish artifacts profiles profile notifications connections copy memory context watch settings
               models mcp
               skills help
               agents worktree workflow detail unlink quit)

  @doc false
  @spec builtins() :: [String.t()]
  def builtins, do: @builtins

  # `!cmd` is the person's own command, run where the session runs, in its workspace, and
  # never sent to the agent as text; `!!cmd` keeps it from the agent (Decision 152,
  # root Decision 813).
  defp run_command(state, "!" <> command), do: state |> put_cmd("") |> run_shell(command)

  defp run_command(state, text) do
    sid = state.session_id
    slash? = String.starts_with?(text, "/")
    typed = String.trim(text)
    text = String.trim_leading(text, "/")
    {name, args} = split_first(text)
    name = canonical(state, name)

    active =
      case state.focus do
        {:window, p} -> p
        _ -> nil
      end

    target = fn -> if args == "", do: active, else: resolve_window(state, args) end

    result =
      cond do
        name == "" ->
          :palette

        # A line with no slash is work to start, whatever its first word (Decision 101):
        # "help me fix the test" is a request, not `/help`. Command mode is no chat with
        # the session's own agent (TUI Decision 155): the line starts a branch, on the agent
        # Ctrl-N chose or the default one in the checkout. A slash names a command, and one
        # this table does not know is asked of the client (a profile to dispatch, where the
        # client supports that).
        not slash? ->
          plain_line(state, typed)

        name in @builtins ->
          builtin(name, args, state, target)

        # A command a markdown file defines is the harness's to run (Decision 763): it
        # sends the file's prompt. In command mode that is work like a plain line, so it
        # starts a branch on the agent its file names, never the session's own agent (TUI
        # Decision 155); from a window, and on a pod, it goes to the session's agent.
        defined?(state, name) and state.focus == :command and state.branches? ->
          command_line_command(state, name, args)

        defined?(state, name) ->
          Client.run_command(sid, name, args)

        true ->
          Client.dispatch(sid, name, args)
      end

    kept = state
    state = put_cmd(state, "")

    case result do
      {:keep, text} -> notice(kept, text)
      {:start, agent, where, prompt} -> start_branch(state, agent, where, prompt)
      {:start_command, agent, name, args} -> start_command(state, agent, name, args)
      :quit -> %{state | quitting: true}
      :palette -> open_palette(state)
      :files -> toggle_files(state)
      {:scratch, arg} -> open_scratch(state, arg)
      {:detail, arg} -> set_detail(state, arg)
      :mcp -> open_mcp(state)
      :agents -> open_agents(state)
      :memory -> open_memory(state)
      :own_memory -> open_own_memory(state)
      :artifacts -> open_artifacts(state)
      {:profiles, name} -> open_profiles(state, name)
      :notifications -> open_notifications(state)
      :connections -> open_connections(state)
      :schedules -> open_schedules(state)
      {:mcp, text} -> state |> notice(text) |> open_mcp(state.mcp_cursor)
      {:mcp_secret, asking} -> %{open_mcp(state, state.mcp_cursor) | mcp_secret: asking}
      {:mcp_sign_in, _name, _url, _text} = signing -> signing_in(state, signing)
      {:hq, arg} -> open_hq(state, plane_arg(arg))
      :settings -> open_settings(state)
      :models -> open_models(state)
      :observer -> %{put_cmd(state, "") | focus: :observer, observer: %{cursor: 0}}
      {:sessions, ""} -> open_sessions(state)
      {:sessions, "archived"} -> open_sessions(state, true)
      {:sessions, arg} -> resume_by_arg(state, arg)
      {:open_session, sid} -> open_by_id(state, sid)
      {:new, arg} -> new_session(state, arg)
      :back -> go_back(state)
      {:watch, said} -> watch_toggled(state, said)
      {:ok, _} -> state
      :ok -> state
      {:notice, text} -> notice(state, text)
      {:error, msg} when is_binary(msg) -> notice(state, msg)
      {:error, other} -> notice(state, inspect(other))
    end
  end

  # How much of a transcript this session's screen draws open: the
  # client's own view of it, so nothing is written to the log or a config file, and history
  # is drawn again at the new level. With no word it says where it stands.
  defp set_detail(state, "") do
    notice(
      state,
      "transcripts are drawn #{View.detail(state)}: /detail quiet, tools or everything " <>
        "(or Ctrl-T in a window) changes it for this session; transcript.detail in /settings " <>
        "is the default"
    )
  end

  defp set_detail(state, word) do
    case Model.detail(word) do
      nil ->
        notice(state, "/detail takes quiet, tools or everything, not #{inspect(word)}")

      level ->
        draw_at(state, level)
    end
  end

  # A level for the whole screen shuts the turns `e` opened and keeps the reader's place.
  defp draw_at(state, level) do
    state
    |> stay_put(%{state | detail_own: level, pane: %{state.pane | open: MapSet.new()}})
    |> notice("transcripts drawn #{level} in this session")
  end

  # `changed` is `state` drawn another way: the entry at the top of the view stays there,
  # and a view following the end goes on following it. Every level draws one block per
  # entry, so the block is the same entry before and after.
  defp stay_put(%{pane: %{scroll: :follow}}, changed), do: changed

  defp stay_put(state, changed) do
    with %{} = before <- View.pane_geometry(state),
         %{} = after_g <- View.pane_geometry(changed) do
      {idx, row} = View.block_at(before.heights, state.pane.scroll)
      start = after_g.heights |> Enum.take(idx) |> Enum.sum()
      height = Enum.at(after_g.heights, idx, 1)
      set_scroll(changed, after_g, start + min(row, max(height - 1, 0)))
    else
      nil -> changed
    end
  end

  # An alias is the table's business (`/q`, `/resume`, `/?`); a name the table does not
  # know, or a table the harness never sent, is taken as typed.
  defp canonical(state, name) do
    case Enum.find(state.commands, &(name == &1["name"] or name in &1["aliases"])) do
      nil -> name
      entry -> entry["name"]
    end
  end

  defp defined?(state, name),
    do: Enum.any?(state.commands, &(&1["name"] == name and &1["source"] in ["user", "project"]))

  ## Command mode (TUI Decision 155)

  # A plain line starts work, never a chat with the session's own agent: on the agent
  # Ctrl-N chose, or the default one in the checkout. The start's questions come first
  # (TUI Decision 154), so the line waits, as typed, until they are answered. A session
  # that starts no branches, a pod's, runs one agent, and the line is said to it.
  defp plain_line(state, text) do
    cond do
      Model.asking(state.model) ->
        {:keep, "answer the start's question first; then Enter starts what you typed"}

      not state.branches? ->
        Client.send_input(state.session_id, "root", text)

      choice = state.choice ->
        {:start, choice.agent, choice.where, text}

      true ->
        {:start, state.default_agent, :checkout, text}
    end
  end

  # A command a file defines, typed in command mode: a branch in the checkout on the agent
  # the file names, or the default one, once the start's questions are answered.
  defp command_line_command(state, name, args) do
    if Model.asking(state.model) do
      {:keep, "answer the start's question first; then Enter starts what you typed"}
    else
      entry = Enum.find(state.commands, &(&1["name"] == name)) || %{}
      {:start_command, entry["agent"] || state.default_agent, name, args}
    end
  end

  defp start_command(state, agent, name, args) do
    send(self(), {:start_command, state.session_id, agent, name, args})
    notice(state, "starting /#{name} on #{agent} in the checkout")
  end

  # Said first, on the notice line, then started once that line is on screen.
  defp start_branch(state, agent, where, prompt) do
    send(self(), {:start_branch, state.session_id, agent, where, prompt})

    said =
      if state.choice,
        do: "starting #{agent} in #{View.where_words(where)}",
        else:
          "starting #{agent} in #{View.where_words(where)}: a line without / starts it there; " <>
            "Ctrl-N chooses the agent and a worktree"

    notice(%{state | choice: nil}, said)
  end

  # Ctrl-N opens the one agent picker to start what was typed on: the
  # session's own agents as `agents.list` answers for it, the default one selected, with
  # what was typed kept as the task. On a pod, which starts no branches, it opens all the
  # same, a start refused with why and `s` switching the session's own agent.
  defp open_chooser(state) do
    prompt =
      if String.starts_with?(state.cmd_text, ["/", "!"]), do: "", else: String.trim(state.cmd_text)

    {current, window, start} = picker_context(state)

    case AgentChooser.open(state.session_id, current,
           title: " start an agent ",
           for: {:start, prompt},
           window: window,
           start: start
         ) do
      {:ok, picker} -> %{state | focus: :switcher, switcher: picker}
      {:error, reason} -> notice(state, "the agents could not be listed: " <> to_message(reason))
    end
  end

  # The agent command mode's picker starts from, the window its `s` switches and why a
  # start is refused: on this computer the default agent, no window and none; on a pod,
  # which starts no branches, the session's own agent in its one window.
  defp picker_context(state) do
    if state.branches? do
      {state.default_agent, nil, nil}
    else
      # A pod session's one window, however the translation named it.
      own = Model.session_window(state.model) || List.first(Model.windows(state.model))

      {own && own.profile, (own && own.path) || "root",
       "a remote session runs one profile; create another session from HQ"}
    end
  end

  # Both chosen: with a task typed it starts now; without one the command line asks for it,
  # and Enter starts it there.
  defp chosen(state, agent, where, prompt) do
    state = %{state | focus: :command, switcher: nil, choice: %{agent: agent, where: where}}

    case prompt do
      "" -> put_cmd(state, "")
      prompt -> state |> put_cmd("") |> start_branch(agent, where, prompt)
    end
  end

  # The worktrees command mode lists, asked of the daemon away from the screen's process;
  # one asked for while another is out is asked once that one is back.
  defp refresh_worktrees(%{worktrees_loading: true} = state), do: %{state | worktrees_stale: true}

  defp refresh_worktrees(state) do
    server = self()
    sid = state.session_id

    _ =
      Task.start(fn ->
        answer =
          try do
            Client.worktree_status(sid)
          catch
            :exit, reason -> {:error, reason}
          end

        send(server, {:worktrees, sid, answer})
      end)

    %{state | worktrees_loading: true, worktrees_stale: false}
  end

  # What may have moved a worktree: a branch opening, ending a turn or going, a worktree
  # made, merged or thrown away, and a command the person ran.
  @moves_trees ~w(branch_spawned window_dismissed worktree_created worktree_merged
                  worktree_discarded user_shell)a

  defp trees_moved?(%{type: type}) when type in @moves_trees, do: true

  defp trees_moved?(%{type: :agent_state, transient?: false, data: %{to: to}}),
    do: to in [:idle, :done]

  defp trees_moved?(_event), do: false

  ## Shell mode (Decision 152)

  defp run_shell(state, "!" <> command), do: start_shell(state, String.trim(command), false)
  defp run_shell(state, command), do: start_shell(state, String.trim(command), true)

  @shell_usage "type a command after ! to run it in the session's workspace; !! keeps it from the agent"

  defp start_shell(state, "", _agent?), do: notice(state, @shell_usage)

  defp start_shell(%{shell: %{command: running}} = state, _command, _agent?),
    do: notice(state, "`#{running}` is still running: Esc kills it")

  # The harness's refusal is the sentence: a collaborator is not the session's owner, a
  # platform that allows only its own rules turns it off.
  defp start_shell(state, command, agent?) do
    case Client.shell_run(state.session_id, command, agent?) do
      {:ok, run_id} -> %{state | shell: %{run_id: run_id, command: command}}
      {:error, reason} -> notice(state, "! " <> to_message(reason))
    end
  end

  # A command that ended as the kill went out is not news.
  defp kill_shell(state, %{run_id: run_id}) do
    case Client.shell_cancel(state.session_id, run_id) do
      :ok -> state
      {:error, "not found" <> _} -> %{state | shell: nil}
      {:error, reason} -> notice(state, to_message(reason))
    end
  end

  # The run this screen started has ended: Esc and Ctrl-C are theirs again.
  defp shell_ended(%{shell: %{run_id: id}} = state, %{type: :user_shell, data: %{run_id: id}}),
    do: %{state | shell: nil}

  defp shell_ended(state, _event), do: state

  defp builtin("quit", _args, _state, _target), do: :quit
  defp builtin("settings", _args, _state, _target), do: :settings
  defp builtin("help", _args, _state, _target), do: :palette
  defp builtin("models", _args, _state, _target), do: :models
  defp builtin("observer", _args, _state, _target), do: :observer
  defp builtin("files", _args, _state, _target), do: :files
  defp builtin("scratch", args, _state, _target), do: {:scratch, String.trim(args)}
  defp builtin("detail", args, _state, _target), do: {:detail, String.trim(args)}
  defp builtin("mcp", args, state, _target), do: sources_command(state, "mcp", String.trim(args))

  defp builtin("skills", args, state, _target),
    do: sources_command(state, "skills", String.trim(args))

  defp builtin("sessions", args, _state, _target), do: {:sessions, String.trim(args)}

  # The session on screen, archived by its owner or brought back; it stays on screen either
  # way, and the notice says where it is listed now.
  defp builtin("archive", _args, state, _target),
    do: notice_of(Client.archive(state.session_id, true))

  defp builtin("unarchive", _args, state, _target),
    do: notice_of(Client.archive(state.session_id, false))

  # Its name and its place at the top of the list, the owner's for everyone who sees it.
  defp builtin("rename", args, state, _target) do
    case String.trim(args) do
      "" -> notice_of({:error, "usage: /rename <name>"})
      title -> notice_of(Client.rename(state.session_id, title))
    end
  end

  defp builtin("keep", args, state, _target) do
    case Client.keep_args(args) do
      {:ok, kept?} -> notice_of(Client.keep(state.session_id, kept?))
      {:error, _said} = refused -> notice_of(refused)
    end
  end

  # A session parked because its agent is gone: alone it says which agent
  # and the ones to move it to, with a name it moves it there and wakes it as that agent.
  defp builtin("agent", args, state, _target),
    do: notice_of(Client.parked_agent(state.session_id, String.trim(args)))

  # A session its pods could not wake, which the status area says: tried now at the plane.
  defp builtin("retry", _args, state, _target),
    do: notice_of(Client.retry_wake(state.session_id))

  defp builtin("new", args, _state, _target), do: {:new, args}
  defp builtin("back", _args, _state, _target), do: :back
  defp builtin("hq", args, _state, _target), do: {:hq, args}

  # Toggled from what the daemon says now, not from what this screen last set: a
  # watch the desktop app turned on is turned off here.
  defp builtin("watch", _args, state, _target),
    do: {:watch, toggle_watch(state.session_id, Client.watch_status(state.session_id).enabled)}

  defp builtin("cancel", _args, state, target),
    do: with_target(target.(), &Client.cancel_branch(state.session_id, &1))

  defp builtin("dismiss", _args, state, target),
    do: with_target(target.(), &Client.dismiss(state.session_id, &1))

  # The window goes either way, so what landed or went is said on the notice line.
  defp builtin("merge", _args, state, target),
    do: with_target(target.(), &notice_of(Client.merge(state.session_id, &1)))

  defp builtin("discard", _args, state, target),
    do: with_target(target.(), &notice_of(Client.discard(state.session_id, &1)))

  # The manager (TUI Decision 156): the agents `agents.list` answers, never `/worktree`,
  # which is a command that starts one.
  defp builtin("agents", _args, _state, _target), do: :agents

  # `/memory` alone opens what the troupe remembers for the person, level by level; `/memory
  # facts` the repository brief's facts; `refresh` and `forget` are the brief's, answered on
  # the notice line.
  defp builtin("memory", args, state, _target) do
    case String.trim(args) do
      "" -> :own_memory
      "facts" -> :memory
      args -> notice_of(Client.memory(state.session_id, args))
    end
  end

  # The person's artifacts on the plane, by who can see them.
  defp builtin("artifacts", _args, _state, _target), do: :artifacts

  # What the profiles the person may use give a session: the list, or one profile's page.
  defp builtin("profiles", _args, _state, _target), do: {:profiles, nil}
  defp builtin("notifications", _args, _state, _target), do: :notifications
  defp builtin("connections", _args, _state, _target), do: :connections
  defp builtin("profile", args, _state, _target), do: {:profiles, String.trim(args)}

  defp builtin("context", _args, state, _target),
    do: notice_of(Client.instructions(state.session_id))

  # The session offered to the plane, to steer it from another device (root #58): alone it
  # says how the offer stands, `on` offers it to the people named, `off` withdraws it.
  defp builtin("steer", args, state, _target) do
    sid = state.session_id

    case split_first(String.trim(args)) do
      {"", _} -> notice_of(Client.remote_steering(sid, :status))
      {"off", _} -> notice_of(Client.remote_steering(sid, :withdraw))
      {"on", people} -> remote_on(sid, people)
      {other, _} -> {:error, "/steer on, /steer off, or /steer alone: not #{other}"}
    end
  end

  # A person invited into the session by name (root #765): alone it says whom it is shared
  # with, `/invite <email> [observe|control]` invites them, `/uninvite <email>` takes it back.
  defp builtin("invite", args, state, _target) do
    case String.trim(args) do
      "" ->
        notice_of(Client.invites(state.session_id, :list))

      text ->
        case Client.invite_args(text) do
          {:ok, person, role} ->
            notice_of(Client.invites(state.session_id, {:invite, person, role}))

          {:error, sentence} ->
            {:error, sentence}
        end
    end
  end

  # Whose a session on the platform is (root #1169): alone it says, `team` gives it to its
  # team, `me` takes it back; the status line's mark follows.
  defp builtin("share", args, state, _target) do
    case Client.share_args(args) do
      {:ok, verb} -> notice_of(Client.share(state.session_id, verb))
      {:error, sentence} -> {:error, sentence}
    end
  end

  # A sensitive session (root #1239): alone it says whether it is, and for one that is not
  # asks first, since nothing clears the mark; `y` marks it, at the plane, its owner's alone.
  defp builtin("sensitive", args, state, _target) do
    case Client.sensitive_args(args) do
      {:ok, verb} -> notice_of(Client.sensitive(state.session_id, verb))
      {:error, sentence} -> {:error, sentence}
    end
  end

  # How long a session lasts (root #1209): alone it says, a word makes it throwaway, normal
  # or persistent; on the daemon for one here, at the plane for one there.
  defp builtin("lifespan", args, state, _target) do
    case Client.lifespan_args(args) do
      {:ok, verb} -> notice_of(Client.lifespan(state.session_id, verb))
      {:error, sentence} -> {:error, sentence}
    end
  end

  # What the harness proposed in a session on the platform (root #1208): alone it says what
  # is open, `yes` turns it on, `later` and `never` say no; the log's line follows.
  defp builtin("proposal", args, state, _target) do
    case Client.proposal_args(args) do
      {:ok, verb} -> notice_of(Client.proposal(state.session_id, verb))
      {:error, sentence} -> {:error, sentence}
    end
  end

  # The person's own triggers, the ones a yes of theirs turned on and the prompts they put
  # (root #1235, #1281): listed, one switched off, on again or removed, at the plane as them;
  # a new one or one they put opened in their editor as a document, and put when it closes.
  defp builtin("triggers", _args, state, _target),
    do: notice_of(Client.own_triggers(state.session_id, :list))

  # The schedules on this computer (root #1282), this machine's daemon's whichever session is
  # on screen: listed, each with how its last run ended; with a name, the session of its last
  # run opened here.
  # `/schedules` opens the page of the schedules on this computer; `/schedules NAME` opens
  # the session of NAME's last run.
  defp builtin("schedules", args, _state, _target) do
    case String.trim(args) do
      "" ->
        :schedules

      name ->
        case Client.schedules() do
          {:ok, listed} ->
            with {:ok, sid} <- Client.schedule_session(listed, name), do: {:open_session, sid}

          {:error, reason} ->
            {:error, "could not list the schedules: " <> reason}
        end
    end
  end

  defp builtin("trigger", args, state, _target) do
    case Client.own_trigger_args(args) do
      {:ok, which} when which == :new or elem(which, 0) == :edit ->
        case Client.own_trigger_form(state.session_id, which) do
          # The frame that says the editor is open is drawn before it opens.
          {:ok, form} ->
            send(self(), {:run_trigger_editor, form})
            {:notice, "editing the trigger: save and close the editor to put it"}

          {:error, sentence} ->
            {:error, sentence}
        end

      {:ok, verb} ->
        notice_of(Client.own_triggers(state.session_id, verb))

      {:error, sentence} ->
        {:error, sentence}
    end
  end

  # Which configuration a session on the platform runs on (root #1177): alone it says,
  # `update` raises it to its channel's current version; the log's note follows.
  defp builtin("bundle", args, state, _target) do
    case Client.bundle_args(args) do
      {:ok, verb} -> notice_of(Client.bundle(state.session_id, verb))
      {:error, sentence} -> {:error, sentence}
    end
  end

  # The GitHub repositories a session on the platform holds (root #1207): alone it lists
  # them, `add owner/name[@ref]` attaches one, `remove owner/name` takes one off; the log's
  # note and the status line follow.
  defp builtin("repo", args, state, _target) do
    case Client.repo_args(args) do
      {:ok, verb} -> notice_of(Client.repositories(state.session_id, verb))
      {:error, sentence} -> {:error, sentence}
    end
  end

  defp builtin("uninvite", args, state, _target) do
    case String.trim(args) do
      "" -> {:error, "/uninvite <email> takes back one person's invitation"}
      person -> notice_of(Client.invites(state.session_id, {:uninvite, person}))
    end
  end

  defp builtin("goal", args, state, _target), do: goal_command(state.session_id, String.trim(args))

  defp builtin("effort", args, state, _target),
    do: effort_command(state.session_id, String.trim(args))

  defp builtin("temperature", args, state, _target),
    do: temperature_command(state.session_id, String.trim(args))

  # The conversation compacted now, to make room before a heavy turn. The transcript says
  # so when the session's `compacted` arrives; this answers on the notice line.
  defp builtin("compact", _args, state, _target) do
    case Client.compact(state.session_id) do
      :ok -> {:notice, "compacting the conversation"}
      {:error, reason} -> {:error, to_message(reason)}
    end
  end

  defp builtin("loop", args, state, _target), do: loop_command(state.session_id, String.trim(args))

  defp builtin("upload", args, state, _target),
    do: notice_of(upload(state.session_id, String.trim(args)))

  defp builtin("save", args, state, _target),
    do: notice_of(save(state.session_id, String.trim(args)))

  defp builtin("publish", args, state, _target),
    do: notice_of(publish(state.session_id, String.trim(args)))

  defp builtin("copy", args, state, _target), do: copy_command(state, String.trim(args))

  # The default agent in a worktree of its own: a branch like any agent's, which the
  # client starts (`/worktree <name>: …` and `/worktree <existing> …` are its business).
  defp builtin("worktree", args, state, _target),
    do: Client.dispatch(state.session_id, "worktree", args)

  # A workflow is `orchestrate` on a step list the daemon renders, in a worktree of its
  # own: a branch the client starts, as `/worktree`'s is.
  defp builtin("workflow", args, state, _target),
    do: Client.dispatch(state.session_id, "workflow", args)

  defp builtin("unlink", args, _state, _target), do: unlink_command(String.trim(args))

  ## Unlinking this computer's daemon

  # Asked once, in the desktop app's words ("Stop using my account here"): `/unlink` says
  # who the daemon records sessions as and what unlinking drops and keeps, and `/unlink
  # yes` does it. Whoever this terminal is signed in as, if somebody else, is linked next.
  defp unlink_command(""), do: unlink_question(Client.identity())

  defp unlink_command("yes") do
    case Client.unlink() do
      {:ok, %{"linked" => true} = was} ->
        {:notice,
         "unlinked from #{who(was)}: this computer's daemon has no sign-in, no platform token " <>
           "and no copy of your organisation's memory now; its sessions stay. The person " <>
           "this terminal is signed in as (troupe login), if somebody else, is linked instead"}

      {:ok, _nobody} ->
        {:notice, "this computer's daemon was linked to nobody; nothing changed"}

      {:error, reason} ->
        {:error, "the daemon could not be unlinked: " <> to_message(reason)}
    end
  end

  defp unlink_command(_other), do: {:notice, "/unlink says what it does; /unlink yes does it"}

  defp unlink_question({:ok, %{"linked" => true} = identity}) do
    {:notice,
     "sessions started here are recorded as #{who(identity)}. /unlink yes stops using that " <>
       "account here: it drops the link, the platform's token and the daemon's own sign-in, " <>
       "and its copy of your organisation's memory, and private sessions are not sealed " <>
       "until their owner links again; the sessions stay"}
  end

  defp unlink_question({:ok, _nobody}) do
    {:notice,
     "this computer's daemon is linked to nobody: sessions started here are recorded under " <>
       "this computer's login"}
  end

  defp unlink_question({:error, reason}),
    do: {:error, "the daemon could not say who it records: " <> to_message(reason)}

  defp who(identity) do
    name = identity["display_name"] || identity["subject"]
    if identity["plane_url"], do: "#{name} at #{identity["plane_url"]}", else: name
  end

  ## Command palette

  # The palette is a popup over the session (Decision 119): `/` on an empty command line,
  # Ctrl-K with nothing typed, or `/help` opens it, and what is typed while it is open
  # filters the harness's table. It remembers where it was opened from, because a
  # command picked from a window acts on that window.
  defp open_palette(state) do
    return_to =
      case state.focus do
        {:window, _} = window -> window
        _ -> :command
      end

    # The table is read when the session is opened; one that was not attached then is
    # read now, so a palette is never empty for want of asking.
    commands =
      case state.commands do
        [] -> Client.command_table(state.session_id)
        commands -> commands
      end

    # The agent rows' badges are asked for the first time the palette opens, off the
    # screen's process: a daemon slow to answer never holds the palette (TUI Decision 156).
    if state.agent_rows == %{}, do: ask_agent_rows(state.session_id)
    # And whether the daemon has a plane, asked again where the answer is a minute old: a
    # sign-in or a sign-out elsewhere changes it.
    if stale_plane_link?(state), do: ask_plane_link()

    %{
      state
      | focus: :palette,
        commands: commands,
        palette: %{query: "", cursor: 0, return_to: return_to},
        cmd_text: "",
        cmd_pos: 0
    }
  end

  defp close_palette(state), do: %{state | focus: state.palette.return_to, palette: nil}

  defp palette_key(%Key{code: "esc"}, state), do: close_palette(state)
  defp palette_key(%Key{code: "enter"}, state), do: pick_command(state)
  # Tab and Space put the command on the line, as completion does, so `/merge 2⏎` types
  # exactly as it did before there was a palette.
  defp palette_key(%Key{code: "tab"}, state), do: take_command(state, :tab)
  defp palette_key(%Key{code: " "}, state), do: take_command(state, :space)

  defp palette_key(%Key{code: "backspace"}, %{palette: %{query: ""}} = state),
    do: close_palette(state)

  defp palette_key(%Key{code: "backspace"}, %{palette: %{query: query}} = state),
    do: put_query(state, String.slice(query, 0..-2//1))

  defp palette_key(%Key{code: "up"}, state), do: move_cursor(state, -1)
  defp palette_key(%Key{code: "down"}, state), do: move_cursor(state, 1)
  defp palette_key(%Key{code: "page_up"}, state), do: move_cursor(state, -10)
  defp palette_key(%Key{code: "page_down"}, state), do: move_cursor(state, 10)
  defp palette_key(%Key{code: "home"}, state), do: put_palette(state, cursor: 0)
  defp palette_key(%Key{code: "end"}, state), do: move_cursor(state, 1_000_000)

  defp palette_key(%Key{code: code, modifiers: mods}, %{palette: %{query: query}} = state)
       when mods in [[], ["shift"]] do
    if String.length(code) == 1, do: put_query(state, query <> code), else: state
  end

  defp palette_key(_key, state), do: state

  defp move_cursor(state, by) do
    {rows, cursor} = View.palette_view(state)
    put_palette(state, cursor: cursor |> Kernel.+(by) |> max(0) |> min(max(length(rows) - 1, 0)))
  end

  # A new query starts on the row that matches it exactly, so `/q` + Enter quits as it
  # always did; else on the first whose name or alias it begins, so `wor` and Tab give
  # `/worktree`, not `/merge` for the word in its description; else on the first row.
  defp put_query(state, query) do
    state = put_palette(state, query: query, cursor: 0)
    {rows, _cursor} = View.palette_view(state)
    exact = Enum.find_index(rows, fn %{entry: e} -> query == e["name"] or query in e["aliases"] end)

    begun =
      Enum.find_index(rows, fn %{entry: e} ->
        Enum.any?([e["name"] | e["aliases"]], &String.starts_with?(&1, query))
      end)

    put_palette(state, cursor: exact || begun || 0)
  end

  defp put_palette(state, changes),
    do: %{state | palette: Map.merge(state.palette, Map.new(changes))}

  # Enter runs the selected command, or puts it on the line when it wants an argument or
  # a window the person has to name; a query nothing matches runs as typed, which is
  # what `/x` did before there was a palette.
  defp pick_command(%{palette: %{query: query}} = state) do
    {rows, cursor} = View.palette_view(state)

    case Enum.at(rows, cursor) do
      nil when query == "" -> state
      nil -> run_command(close_palette(state), "/" <> query)
      %{status: {:window, _reason}, entry: entry} -> to_line(state, "/" <> entry["name"] <> " ")
      %{status: {:no, reason}} -> notice(close_palette(state), reason)
      %{entry: entry} -> run_or_take(state, entry)
    end
  end

  # A row that wants words after its name is put where they are typed: one that insists on
  # them, and a command a file defines whose file asks for them (its `argument-hint`, the
  # usage the table writes from it), whose `$ARGUMENTS` would otherwise go out empty.
  # One that only may take them (`[arguments]`) runs, as it did.
  defp run_or_take(state, entry) do
    name = entry["name"]

    takes_text? =
      Enum.any?(entry["args"], & &1["required"]) or
        (entry["source"] in ["user", "project"] and
           entry["usage"] not in ["/" <> name, "/" <> name <> " [arguments]"])

    if takes_text?,
      do: to_line(state, "/" <> entry["name"] <> " "),
      else: run_command(close_palette(state), "/" <> entry["name"])
  end

  # Space carries the selected command to the line only when what was typed is the start
  # of its name or an alias — a row found through its description is not what the
  # fingers meant — and otherwise carries the text itself. Either way the person is on
  # the command line to finish typing, whatever the palette was opened over.
  defp take_command(%{palette: %{query: query}} = state, how) do
    {rows, cursor} = View.palette_view(state)

    case Enum.at(rows, cursor) do
      %{entry: entry} when how == :tab or query == "" ->
        to_line(state, "/" <> entry["name"] <> " ")

      %{entry: entry} ->
        if Enum.any?([entry["name"] | entry["aliases"]], &String.starts_with?(&1, query)),
          do: to_line(state, "/" <> entry["name"] <> " "),
          else: to_line(state, "/" <> query <> " ")

      nil when how == :space ->
        to_line(state, "/" <> query <> " ")

      nil ->
        state
    end
  end

  # Opened over a window, the palette leaves what it takes in that window's box, where Enter
  # runs it on that window as a command typed there is;
  # else on the command line.
  defp to_line(%{palette: %{return_to: {:window, path}}} = state, text) do
    if Map.has_key?(state.model.windows, path),
      do: put_win(%{state | focus: {:window, path}, palette: nil}, text),
      else: state |> close_palette() |> to_command_line() |> put_cmd(text)
  end

  defp to_line(state, text), do: state |> close_palette() |> to_command_line() |> put_cmd(text)

  ## Copying a transcript

  # `/copy` takes the activated window, `/copy 2` (or `/copy code-2`) any of them,
  # so a transcript can be copied from the command line without activating it.
  defp copy_command(state, "") do
    case state.focus do
      {:window, _} -> {:notice, copy_result(state)}
      _ -> {:error, "no window given; activate one or pass its number"}
    end
  end

  defp copy_command(state, arg) do
    path = resolve_window(state, arg)

    if Map.has_key?(state.model.windows, path) do
      # A named window has no selection context: `/copy 2` is the whole transcript.
      state = %{state | focus: {:window, path}, pane: fresh_pane(), selection: nil}
      {:notice, copy_result(state)}
    else
      {:error, "no window #{arg}"}
    end
  end

  ## Uploads and messages

  # `/upload <path>` sends a local file to `session:/`, where the session works: a pod
  # session's own directory, or a local session's checkout, as `/upload`'s help says. The
  # path is read here rather than on the worker: the worker has no access to this machine.
  # Its size is asked first, so a file larger than the daemon takes in a message is
  # refused without being read.
  # `/publish <path> [private | organisation] [--team <name>]... [--owner me | team]`
  # publishes one file from this machine as an artifact on the plane (root #62), as the
  # person this computer's daemon is signed in as: a page (`.html`), a document (`.md`) or a
  # file, titled by its own heading or title, else its name, and named as coming from this
  # session; read by them alone where it says nothing else, by each team named, and by the
  # whole organisation with `organisation` (#1238). It is theirs unless `--owner team` makes
  # it the one team's named. Read here, as `/upload` reads it. A team they may not give it
  # to is the plane's to refuse, naming those they may.
  defp publish(sid, args) do
    case Client.publish_args(String.split(args, ~r/\s+/, trim: true)) do
      {:ok, path, visibility, opts} -> publish(sid, path, visibility, opts)
      {:error, usage} -> {:error, usage}
    end
  end

  # Read, titled and kinded as `troupe artifacts` and the gallery's `p` do it
  # (`Client.publish_file/3`), named as coming from this session; the answer says who reads
  # it and, where a team was made its owner, whose it became.
  defp publish(sid, path, visibility, opts) do
    case Client.publish_file(path, visibility, [session_id: sid] ++ opts) do
      {:ok, artifact} ->
        {:ok,
         "published #{path} as #{artifact["id"]} version #{artifact["version"]}" <>
           ", read by " <>
           (Client.artifact_readers(artifact) || "you alone") <>
           if(artifact["owner_team"], do: " (team #{artifact["owner_team"]}'s)", else: "") <>
           if(artifact["url"], do: ": #{artifact["url"]}", else: "")}

      # A file that could not be read says so as it is; a refusal, the daemon's or the plane's.
      {:error, reason} ->
        if String.starts_with?(reason, path <> ": "),
          do: {:error, reason},
          else: {:error, "#{path} not published: #{reason}"}
    end
  end

  defp upload(_sid, ""), do: {:error, "usage: /upload <path>"}

  defp upload(sid, path) do
    local = Path.expand(path)
    target = "session:/" <> Path.basename(path)

    with {:ok, %File.Stat{size: size}} <- File.stat(local),
         :ok <- Client.upload_fits(sid, size),
         {:ok, content} <- File.read(local),
         :ok <- Client.fs_upload(sid, target, content) do
      # A file that is not text went as its bytes, and the line says its size.
      if String.valid?(content),
        do: {:ok, "uploaded #{path} to #{target}"},
        else: {:ok, "uploaded #{path} (#{Words.size(size)}) to #{target}"}
    else
      {:error, reason} when is_atom(reason) -> {:error, "#{path}: #{:file.format_error(reason)}"}
      {:error, reason} -> {:error, "#{path} not uploaded: #{to_message(reason)}"}
    end
  end

  # `/save <path> [to]` is `/upload` the other way: a file of the session's workspace, read
  # with `fs.read` wherever the session runs, written on this machine at `to` (a directory
  # takes the file's name), or under its own name in the directory the TUI started in.
  # What a pod session's `file_ready` offers.
  defp save(_sid, ""), do: {:error, "usage: /save <path> [to]"}

  defp save(sid, args) do
    {path, to} = split_first(args)
    name = Path.basename(path)

    local =
      case String.trim(to) do
        "" -> Path.expand(name)
        to -> to |> Path.expand() |> then(&if(File.dir?(&1), do: Path.join(&1, name), else: &1))
      end

    with {:ok, content} <- Client.fs_read(sid, path),
         :ok <- File.mkdir_p(Path.dirname(local)),
         :ok <- File.write(local, content) do
      {:ok, "saved #{path} to #{local}"}
    else
      {:error, reason} when is_atom(reason) ->
        {:error, "#{path} not saved: #{:file.format_error(reason)}"}

      {:error, reason} ->
        {:error, "#{path} not saved: #{to_message(reason)}"}
    end
  end

  # `/todo cancel 2` and `/todo complete 2` are the second task as the side panel numbers
  # the window's list; the item's id, which the screen never shows, is what the daemon is
  # sent. Anything that is not a place on the list is taken to be an id already.
  defp todo_id(w, "/todo " <> command) do
    [_action, ref] = String.split(command, " ", parts: 2)
    ref = String.trim(ref)
    todos = w.agents |> Map.get(w.path, %{todos: []}) |> Map.get(:todos, [])

    case Integer.parse(ref) do
      {n, ""} when n >= 1 and n <= length(todos) -> Enum.at(todos, n - 1).id || ref
      _ -> ref
    end
  end

  # Errors cross the client as strings or as reasons; the notice line takes text.
  defp to_message({:repairable, sentence}), do: sentence
  defp to_message(reason) when is_binary(reason), do: reason

  defp to_message({:choose_team, teams}),
    do: "#{Words.and_list(teams)} may each pay for it; /new asks which team it is for"

  defp to_message(reason), do: inspect(reason)

  defp approval_error(:unknown_call), do: "that request is no longer outstanding"
  defp approval_error(reason), do: to_message(reason)

  # `w` on a call's approval: asks where the rule goes, or, where the server names no
  # places, writes it for this workspace.
  defp allow_always(state, item) do
    cond do
      Model.relayed?(state.model) -> notice(state, @once_only)
      Model.always_allow?(state.model) -> %{state | always: item.call_id}
      true -> always_allow(state, item, "workspace")
    end
  end

  # Always allow: the person's rule for the whole tool, written by the
  # server where `scope` says, and the call allowed. A refusal (managed rules only, a
  # workspace not trusted, a pod) is the server's sentence; the request keeps waiting.
  defp always_allow(state, item, scope) do
    case Client.approve(state.session_id, item.call_id, :allow_always, %{"scope" => scope}) do
      :ok -> notice(follow(state), "always allowed #{item.name} #{always_where(scope)}")
      {:error, reason} -> notice(follow(state), "not always allowed: " <> approval_error(reason))
    end
  end

  defp always_where("workspace"), do: "in this workspace (.troupe/config.local.yaml)"
  defp always_where(_everywhere), do: "everywhere (your config.yaml)"

  ## Project brief

  # `/memory` is the client's answer, shown on the notice line either way.
  defp notice_of({:ok, text}), do: {:notice, text}
  defp notice_of({:error, reason}) when is_binary(reason), do: {:error, reason}
  defp notice_of({:error, reason}), do: {:error, inspect(reason)}

  ## Steering from another device

  # `/steer on` with nobody named offers the session for its person alone, from their
  # other devices; each email named may steer it, `email:observe` only follow it.
  defp remote_on(sid, people), do: notice_of(Client.remote_steering(sid, {:offer, people}))

  ## The session's goal

  # `/goal` says what it is, `/goal clear` clears it, and anything else sets it. The status
  # line follows the session's own `goal_set` and `goal_cleared`, so these only answer on
  # the notice line.
  defp goal_command(sid, "") do
    case Client.goal(sid) do
      {:ok, nil} -> {:notice, "no goal set; /goal <text> sets one"}
      {:ok, goal} -> {:notice, "goal: " <> goal}
      {:error, reason} -> {:error, to_message(reason)}
    end
  end

  defp goal_command(sid, "clear") do
    case Client.clear_goal(sid) do
      :ok -> {:notice, "goal cleared"}
      {:error, reason} -> {:error, to_message(reason)}
    end
  end

  defp goal_command(sid, text) do
    case Client.set_goal(sid, text) do
      :ok -> {:notice, "goal set"}
      {:error, reason} -> {:error, to_message(reason)}
    end
  end

  ## The session's reasoning effort and temperature

  # `/effort` alone says what the next call sends; a word sets it and `default` drops it,
  # and the transcript says so when the session's `session_effort_changed` arrives.
  defp effort_command(sid, "") do
    case Client.effort(sid) do
      {:ok, view} -> {:notice, effort_said(view)}
      {:error, reason} -> {:error, to_message(reason)}
    end
  end

  defp effort_command(sid, "default"), do: set_effort(sid, %{effort: nil}, "reasoning effort set")
  defp effort_command(sid, word), do: set_effort(sid, %{effort: word}, "reasoning effort set")

  defp temperature_command(sid, "") do
    case Client.effort(sid) do
      {:ok, view} -> {:notice, temperature_said(view)}
      {:error, reason} -> {:error, to_message(reason)}
    end
  end

  defp temperature_command(sid, "off"), do: set_effort(sid, %{temperature: nil}, "temperature set")

  defp temperature_command(sid, text) do
    case Float.parse(text) do
      {value, ""} -> set_effort(sid, %{temperature: value}, "temperature set")
      _ -> {:error, "/temperature [0..1|off]"}
    end
  end

  defp set_effort(sid, change, said) do
    case Client.set_effort(sid, change) do
      :ok -> {:notice, said}
      {:error, reason} -> {:error, to_message(reason)}
    end
  end

  defp effort_said(%{"effort" => %{"takes" => false}, "model" => model}),
    do: "#{model || "This model"} does not reason, so it takes no reasoning effort."

  defp effort_said(%{"effort" => effort}) do
    held =
      case effort do
        %{"chosen" => chosen, "value" => value}
        when chosen != nil and value != chosen and value != nil ->
          "#{value}, held from #{chosen}, "

        %{"value" => nil} ->
          "the model's own default"

        %{"value" => value} ->
          "#{value}, "
      end

    source =
      case effort do
        %{"value" => nil} -> ""
        %{"source" => "session"} -> "set in this session"
        %{"source" => "model"} -> "the model's setting"
        _ -> "the model's own default"
      end

    limit = if effort["limit"], do: " The limit is #{effort["limit"]}.", else: ""
    "Reasoning effort is #{held}#{source}.#{limit}"
  end

  defp temperature_said(%{"temperature" => %{"takes" => false, "why" => why}}), do: why

  defp temperature_said(%{"temperature" => %{"value" => nil}}),
    do: "Temperature is the model's default."

  defp temperature_said(%{"temperature" => %{"value" => value}}),
    do: "Temperature is #{value}, set in this session."

  ## A loop towards the goal

  # `/loop` and `/loop <n>` start one and `/loop stop` stops it. The status line and the
  # transcript follow the session's own `loop_*` events, so these answer on the notice line
  # only, and the input box is free while the loop runs. Whether a loop runs is asked of
  # the session, which knows one that a restart interrupted is not running, and what it
  # would refuse is said here first, in terms of what to type instead.
  defp loop_command(sid, "stop") do
    with {:ok, %{"state" => "running"}} <- Client.loop(sid),
         :ok <- Client.stop_loop(sid) do
      {:notice, "loop stopping"}
    else
      {:ok, _none_running} -> {:notice, "no loop is running"}
      {:error, reason} -> {:error, to_message(reason)}
    end
  end

  defp loop_command(sid, args) do
    with {:ok, n} <- loop_count(args),
         :ok <- no_loop_running(sid),
         :ok <- has_goal(sid),
         :ok <- Client.start_loop(sid, n) do
      {:notice, "loop started"}
    else
      {:error, reason} -> {:error, to_message(reason)}
    end
  end

  defp loop_count(""), do: {:ok, nil}

  defp loop_count(text) do
    case Integer.parse(text) do
      {n, ""} when n > 0 -> {:ok, n}
      _ -> {:error, "/loop [n] runs up to n iterations towards the goal; /loop stop stops it"}
    end
  end

  defp no_loop_running(sid) do
    case Client.loop(sid) do
      {:ok, %{"state" => "running", "iteration" => n}} ->
        {:error, "a loop is already running (iteration #{n}); /loop stop stops it"}

      {:ok, _none_running} ->
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp has_goal(sid) do
    case Client.goal(sid) do
      {:ok, nil} -> {:error, "no goal to loop towards; /goal <text> sets one"}
      {:ok, _goal} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  ## Observer page

  defp observer_key(%Key{code: "esc"}, state), do: %{state | focus: :command, observer: nil}

  defp observer_key(%Key{code: code}, %{observer: o} = state) when code in ["up", "k"],
    do: %{state | observer: %{o | cursor: max(o.cursor - 1, 0)}}

  defp observer_key(%Key{code: code}, %{observer: o} = state) when code in ["down", "j"] do
    {rows, cursor} = View.observer_view(state)
    %{state | observer: %{o | cursor: min(cursor + 1, max(length(rows) - 1, 0))}}
  end

  # Enter opens the selected agent's transcript in its branch's pane.
  defp observer_key(%Key{code: "enter"}, state) do
    {rows, cursor} = View.observer_view(state)

    case Enum.at(rows, cursor) do
      nil -> state
      row -> activate(%{state | observer: nil}, row.window.path, row.path)
    end
  end

  defp observer_key(_key, state), do: state

  ## Session picker

  # Sessions this window offers to switch to: the ones the daemon has for the directory
  # the TUI was opened in that did something, spoke to a model or started a branch, plus
  # the session on screen (which may still be empty) so the list always says where you
  # are, and the one `/back` returns to, which `/new` left. A branch is not one of them
  # while it is a window of its parent's, counted on its row; one whose window was
  # dismissed is, after them, named for the window it was (the row of `/dismiss`).
  defp pickable_sessions(state, archived? \\ false)

  # The archived ones are listed whatever they did, the one on screen among them only when
  # it is archived: the list is of what was put away.
  defp pickable_sessions(state, true) do
    case Client.sessions({:local, here(state)}, %{archived: true}) do
      {:ok, sessions} -> sessions
      {:error, _reason} -> []
    end
  end

  defp pickable_sessions(state, false) do
    case Client.sessions({:local, here(state)}) do
      {:ok, sessions} ->
        listed =
          Enum.filter(
            sessions,
            &(&1.id in [state.session_id, state.back] or (&1.parent == nil and worked?(&1)))
          )

        listed ++ dismissed_branches(state, MapSet.new(listed, & &1.id))

      {:error, _reason} ->
        []
    end
  end

  # Titled by what the branch was first asked, as the window was: the daemon's own title for
  # it is the worktree it worked in.
  defp dismissed_branches(state, listed) do
    for %{window: window, session_id: id} = branch <- Client.dismissed_branches(state.session_id),
        not MapSet.member?(listed, id),
        {:ok, row} <- [Client.get_session({:local, here(state)}, id)],
        do: %{row | title: "#{window}, dismissed: #{asked(branch.prompt) || row.title}"}
  end

  defp asked(prompt) do
    case prompt |> to_string() |> String.trim() |> String.split("\n", parts: 2) do
      [""] -> nil
      [line | _] -> String.trim(line)
    end
  end

  defp worked?(entry), do: entry.branches != [] or (entry.tokens || 0) > 0

  defp open_sessions(state, archived? \\ false) do
    entries = pickable_sessions(state, archived?)
    cursor = Enum.find_index(entries, &(&1.id == state.session_id)) || 0

    %{
      put_cmd(state, "")
      | focus: :sessions,
        sessions: %{entries: entries, cursor: cursor, archived: archived?}
    }
  end

  # The picker taken again in the list it shows, the cursor kept where it was.
  defp reopen_sessions(%{sessions: s} = state) do
    state = open_sessions(state, archived?(s))
    entries = state.sessions.entries
    %{state | sessions: %{state.sessions | cursor: min(s.cursor, max(length(entries) - 1, 0))}}
  end

  defp archived?(sessions), do: Map.get(sessions, :archived, false)

  defp sessions_key(%Key{code: "esc"}, state), do: %{state | focus: :command, sessions: nil}

  defp sessions_key(%Key{code: code}, %{sessions: s} = state) when code in ["up", "k"],
    do: %{state | sessions: %{s | cursor: max(s.cursor - 1, 0)}}

  defp sessions_key(%Key{code: code}, %{sessions: s} = state) when code in ["down", "j"] do
    {entries, cursor} = View.sessions_view(state)
    %{state | sessions: %{s | cursor: min(cursor + 1, max(length(entries) - 1, 0))}}
  end

  # The list is a snapshot of the state dir; `r` takes another one without losing your place.
  defp sessions_key(%Key{code: "r"}, state), do: reopen_sessions(state)

  # `u` in the archived list brings the session back to the list, which only its owner may.
  defp sessions_key(%Key{code: "u"}, %{sessions: s} = state) do
    {entries, cursor} = View.sessions_view(state)

    case archived?(s) && Enum.at(entries, cursor) do
      %{id: id} ->
        case Client.archive(id, false) do
          {:ok, _said} -> state |> reopen_sessions() |> notice("#{id} is back in the session list")
          {:error, reason} -> notice(state, "#{id}: #{reason}")
        end

      _ ->
        state
    end
  end

  defp sessions_key(%Key{code: "enter"}, state) do
    {entries, cursor} = View.sessions_view(state)

    case Enum.at(entries, cursor) do
      nil -> %{state | focus: :command, sessions: nil}
      entry -> switch_to(state, entry)
    end
  end

  # `c` takes a private session another device sealed last over on this machine, and the
  # list is taken again so its row says how it stands now. Where the claim was refused as
  # diverged, the picker remembers the offer, and `c` on the same row again has the plane's
  # copy restored over this computer's (kept aside) and the session claimed: the person's
  # choice, never made for them.
  defp sessions_key(%Key{code: "c"}, state) do
    {entries, cursor} = View.sessions_view(state)

    case Enum.at(entries, cursor) do
      nil ->
        state

      entry ->
        cond do
          View.restore_offered?(state, entry) -> restore_and_claim(state, entry)
          View.claimable?(entry) -> claim(state, entry)
          true -> notice(state, "#{entry.id} is not held by another device; nothing to claim")
        end
    end
  end

  defp sessions_key(_key, state), do: state

  defp claim(state, entry) do
    case Client.claim_session(entry.origin, entry.id) do
      {:ok, _claimed} ->
        state
        |> reopen_sessions()
        |> notice("claimed #{entry.id}: this computer holds it now")

      {:error, {:diverged, sentence}} ->
        state
        |> put_in([:sessions, :restore], entry.id)
        |> notice("could not claim #{entry.id}: #{sentence}")

      {:error, reason} ->
        notice(state, "could not claim #{entry.id}: #{claim_reason(reason)}")
    end
  end

  defp restore_and_claim(state, entry) do
    state = %{state | sessions: Map.delete(state.sessions, :restore)}

    case Client.claim_session(entry.origin, entry.id, restore: true) do
      {:ok, claimed} ->
        state
        |> reopen_sessions()
        |> notice("claimed #{entry.id}: this computer holds it now" <> kept_aside(claimed))

      {:error, reason} ->
        notice(state, "could not restore #{entry.id}: #{claim_reason(reason)}")
    end
  end

  defp kept_aside(%{"aside" => path}) when is_binary(path),
    do: "; its earlier copy here is kept at #{path}"

  defp kept_aside(_claimed), do: ""

  defp claim_reason({:diverged, sentence}), do: sentence
  defp claim_reason(reason) when is_binary(reason), do: reason
  defp claim_reason(reason), do: inspect(reason)

  # `/resume 2` (the row's number) or `/resume MU0W4A78` (an id or the start of one).
  defp resume_by_arg(state, arg) do
    entries = pickable_sessions(state)

    # An archived session is not in the list, but opens by its id as any other does.
    found =
      case Integer.parse(arg) do
        {n, ""} ->
          Enum.at(entries, n - 1)

        _ ->
          Enum.find(entries, &String.starts_with?(&1.id, arg)) ||
            Enum.find(pickable_sessions(state, true), &String.starts_with?(&1.id, arg))
      end

    case found do
      nil -> notice(state, "no session here matching #{arg}; /resume lists them")
      entry -> switch_to(state, entry)
    end
  end

  # A session named by its id, wherever its workspace is: a schedule's run works in its own.
  defp open_by_id(state, sid) do
    case Client.get_session({:local, here(state)}, sid) do
      {:ok, row} -> switch_to(state, row)
      {:error, reason} -> notice(state, Client.open_refusal(sid, reason))
    end
  end

  defp switch_to(%{session_id: sid} = state, %{id: sid}),
    do: notice(%{state | focus: :command, sessions: nil}, "already in this session")

  # One another device holds, or one being erased, is not carried on here (root Decision
  # 812): the sentence says why and what to do instead.
  defp switch_to(state, entry) do
    with nil <- Client.resume_refusal(entry),
         {:ok, sid} <- ensure_running(state, entry) do
      adopt(state, sid)
    else
      refusal when is_binary(refusal) -> notice(state, refusal)
      {:error, reason} -> notice(state, Client.open_refusal(entry.id, reason))
    end
  end

  # The session you switch to starts with the settings you have on screen — the
  # provider it resolved, the models, and any toggle you flipped this run — rather
  # than a fresh read of the config files, which would surprise you mid-run.
  defp ensure_running(state, entry) do
    Client.open_session(entry.origin, entry.id, :activate, like: state.session_id)
  end

  # Swaps the session this window shows: unsubscribe, subscribe, and rebuild every
  # window by folding the other log — the same function a restart uses, so there is
  # nothing session-specific left in the process but the name it is registered
  # under, which follows (Decision 65). The session left is the one `/back` returns to.
  defp adopt(state, sid, said \\ nil) do
    previous = state.session_id
    :ok = Client.unsubscribe(previous)
    :ok = Client.subscribe(sid)
    rename(previous, sid)

    state = %{
      state
      | session_id: sid,
        back: previous,
        model: rebuild(sid),
        workspace: workspace_of(sid),
        agents: Client.commands(sid),
        agent_rows: %{},
        agents_page: nil,
        switcher: nil,
        commands: Client.command_table(sid),
        palette: nil,
        focus: :command,
        cmd_text: "",
        cmd_pos: 0,
        win_text: "",
        win_pos: 0,
        win_armed: nil,
        detail_own: nil,
        pane: fresh_pane(),
        settings: nil,
        observer: nil,
        sessions: nil,
        choice: nil,
        # The answer to a listing asked for the session left is dropped when it comes.
        worktrees: [],
        worktrees_loading: false,
        worktrees_stale: false,
        dirty: true
    }

    retire(previous)

    state
    |> Map.merge(command_mode(sid))
    |> recheck_loop()
    |> refresh_worktrees()
    |> notice(said || "resumed #{sid}")
  end

  ## New sessions and the way back

  # `/new` (root Decision 812, TUI Decision 151): a fresh session takes the screen, and the
  # one that was on it carries on in the daemon, in the picker, and behind `/back`. Its
  # command line is where its first line is typed.
  #
  # A session here takes its agent from the one picker first (#594), so starting a session
  # and choosing who runs it are one action. Not with a pod's session on screen, whose
  # listing is the pod's, not what a session here could run; nor for a fork, which keeps
  # the agent of what it forks, or a plane's profile, which names its own.
  #
  # The screen is prompt-first: the message box, then the settings as
  # one sentence of chips. `--private` and `--remote PROFILE` pre-set the chips, and
  # `--only-me` puts it on the platform as its owner's until they invite people; `--branch`
  # forks what is on screen at once, as it always did. `--throwaway` and `--persistent` say
  # how long it lasts (root #1209), with any of the others but `--branch`. `--repo` names a
  # GitHub repository the session on the platform starts on, as often as it is given.
  @new_usage "/new [--private | --remote PROFILE | --only-me | --branch] [--throwaway | --persistent] [--sensitive] [--repo OWNER/NAME[@REF]]..."

  defp new_session(state, args) do
    case new_repositories(String.split(args)) do
      {:ok, [], words} ->
        new_session(state, new_kind(words), [])

      {:ok, repos, words} ->
        new_session(state, new_kind(words), where: :platform, repositories: repos)

      {:error, why} ->
        notice(state, why)
    end
  end

  defp new_session(state, kind, repos) do
    case kind do
      {:ok, :branch, nil} when repos == [] ->
        open_kind(state, :branch, nil)

      {:ok, :local, lifespan} ->
        open_new_page(state, lasting(repos, lifespan))

      {:ok, :private, lifespan} when repos == [] ->
        open_new_page(state, lasting([private: true], lifespan))

      {:ok, {:remote, profile}, lifespan} ->
        open_new_page(
          state,
          lasting(Keyword.merge(repos, where: :platform, profile: profile), lifespan)
        )

      {:ok, :only_me, lifespan} ->
        open_new_page(
          state,
          lasting(Keyword.merge(repos, where: :platform, only_me: true), lifespan)
        )

      {:ok, {:only_me, profile}, lifespan} ->
        open_new_page(
          state,
          lasting(
            Keyword.merge(repos, where: :platform, profile: profile, only_me: true),
            lifespan
          )
        )

      _usage ->
        notice(state, "usage: " <> @new_usage)
    end
  end

  # How long it lasts, and whether it is sensitive from its start (root #1239), which only a
  # session on the platform is from here: `--sensitive` puts it there.
  defp lasting(opts, extras) do
    opts = if extras[:lifespan], do: Keyword.put(opts, :lifespan, extras[:lifespan]), else: opts

    if extras[:sensitive],
      do: Keyword.merge(opts, where: :platform, sensitive: true),
      else: opts
  end

  # `--repo owner/name[@ref]`, as often as it is given (root #1207): the GitHub
  # repositories a session on the platform starts on, taken out before the rest is read.
  defp new_repositories(words, repos \\ [], rest \\ [])

  defp new_repositories(["--repo", given | words], repos, rest) do
    case Client.read_repository(given) do
      {:ok, repository} -> new_repositories(words, repos ++ [repository], rest)
      :error -> {:error, Client.not_a_repository(given)}
    end
  end

  defp new_repositories(["--repo"], _repos, _rest), do: {:error, "usage: " <> @new_usage}

  defp new_repositories([word | words], repos, rest),
    do: new_repositories(words, repos, rest ++ [word])

  defp new_repositories([], repos, rest), do: {:ok, repos, rest}

  # The agent on screen is this computer's: the page starts a session here as it, and never
  # sends it to the plane, whose profile has a default of its own.
  defp open_new_page(state, opts, origin \\ :default) do
    {origin, why} = if origin == :default, do: new_page_plane(), else: {origin, nil}
    agent = if Client.remote?(state.session_id), do: nil, else: state.default_agent

    # A start still running from the last time the screen was open is said on it, and
    # Enter does not start a second.
    pending = if state.new_task, do: state.new_start

    opts =
      Keyword.merge(
        [
          origin: origin,
          plane_why: why,
          workspace: here(state),
          local_agent: agent,
          pending: pending
        ],
        opts
      )

    page = NewSessionPage.open(opts)
    unless page.daemon_up, do: check_daemon_later()
    %{put_cmd(state, "") | focus: :new_session, new_page: page}
  end

  # The plane this machine is signed in to, unless Local only: the screen offers it, and
  # says why where there is none.
  defp new_page_plane do
    case Client.signed_in_plane() do
      {:ok, origin} -> {origin, nil}
      {:error, why} -> {nil, why}
    end
  end

  # While the page has "On this computer" greyed, the daemon is asked after again, so it
  # switches on by itself once `troupe daemon` runs; off the screen's process, as every
  # daemon call is.
  @daemon_check_ms 3_000

  defp check_daemon_later, do: Process.send_after(self(), :new_page_daemon_check, @daemon_check_ms)

  defp check_daemon(%{folder: folder}) do
    server = self()

    Task.start(fn ->
      agents =
        case Client.profiles({:local, folder}) do
          {:ok, rows} -> Enum.map(rows, & &1.name)
          {:error, _} -> nil
        end

      send(server, {:new_page_daemon, Client.daemon_up?(), agents})
    end)
  end

  defp new_page_key(key, %{new_page: page} = state) do
    case NewSessionPage.key(page, key) do
      # Back to the form from the casting steps, or the screen closed: the start goes on,
      # and its answer is said when it comes.
      {:ok, page} ->
        %{state | new_page: page}

      :close ->
        %{state | focus: :command, new_page: nil}

      {:choose_agent, page} ->
        case AgentChooser.open(state.session_id, page.agent || state.default_agent,
               title: " the agent it starts as ",
               for: {:new, :screen}
             ) do
          {:ok, picker} -> %{state | new_page: page, focus: :switcher, switcher: picker}
          {:error, reason} -> notice(%{state | new_page: page}, to_message(reason))
        end

      {:start, page, origin, params} ->
        start_new(%{state | new_page: page}, origin, params)
    end
  end

  # Made in a task, so the screen draws the wait while the plane holds the session for a
  # place, and asks again as `retry_after_ms` says; going back to the form stops the wait.
  defp start_new(state, origin, params) do
    server = self()
    ref = make_ref()

    on_wait = fn answer ->
      send(server, {:new_session_wait, ref, answer["step"]})
      if Process.alive?(server), do: :go_on, else: :stop
    end

    # Whose it is, the team's or (`--only-me`) its owner's, is the page's to say.
    params =
      if match?({:remote, _}, origin),
        do: Map.put(params, :on_wait, on_wait),
        else: params

    # The files the box's `/upload` lines named (#1595) go into the session once it is
    # made, each as `/upload` sends it, and the instruction follows as the first input
    # with the lines saying where each landed: the create carried no prompt, since the
    # first turn would start inside it before the files were there.
    {uploads, params} = Map.pop(params, :uploads, [])
    {instruction, params} = Map.pop(params, :instruction, "")

    {:ok, _task} =
      Task.start(fn ->
        result = Client.create_session(origin, params)
        send(server, {:new_session_done, ref, result})

        with {:ok, sid} <- result, [_ | _] <- uploads do
          send(server, {:new_session_handed, sid, hand_over(sid, uploads, instruction)})
        end
      end)

    casting = state.new_page.casting
    {_word, first} = casting |> NewSessionPage.steps() |> hd()
    notice(%{state | new_task: ref, new_start: casting}, "casting: " <> first)
  end

  # The files into the session, then the instruction with `/upload`'s lines, as the chat's
  # attach sends a message: what did not go, in a sentence for the curtain line, or nil.
  # A file refused does not hold the rest back; the session opened all the same.
  defp hand_over(sid, uploads, instruction) do
    {landed, refused} =
      uploads |> Enum.map(&upload(sid, &1)) |> Enum.split_with(&match?({:ok, _}, &1))

    lines = Enum.map(landed, fn {:ok, line} -> line end)

    sent =
      if lines == [] and String.trim(instruction) == "",
        do: :ok,
        else: Client.send_input(sid, "root", attached_message(instruction, lines))

    cond do
      refused != [] ->
        said = Enum.map_join(refused, "; ", fn {:error, said} -> said end)
        "#{said}; the session opened without #{if length(refused) == 1, do: "it", else: "them"}"

      match?({:error, _}, sent) ->
        {:error, reason} = sent
        "the instruction was not sent: #{to_message(reason)}"

      true ->
        nil
    end
  end

  # Which half of the wait the plane says it is in: a place, then the pod it was given
  # making the session, which on a cold pod is a quarter of a minute.
  defp waiting_line(%{profile: profile}, "pod_starting") when is_binary(profile),
    do: "the pod is starting the session in #{profile}"

  defp waiting_line(_start, "pod_starting"), do: "the pod is starting the session"

  defp waiting_line(%{profile: profile}, _step) when is_binary(profile),
    do: "waiting for a free place in #{profile}"

  defp waiting_line(_start, _step), do: "waiting for a free place"

  # The session made and on screen; on an agent chosen, the first line typed starts it.
  defp open_kind(state, kind, agent) do
    case open_new(state, kind, agent) do
      {:ok, sid} ->
        said =
          if agent,
            do: "new session #{sid} on #{agent}: a line typed here starts #{agent}; ",
            else: "new session #{sid}; "

        state = adopt(state, sid, said <> "/back returns to #{state.session_id}")
        if agent, do: %{state | choice: %{agent: agent, where: :checkout}}, else: state

      {:error, reason} ->
        notice(%{state | focus: :command, switcher: nil}, "no new session: " <> to_message(reason))
    end
  end

  # `/new`'s flags, in any order, each at most once: `{:ok, kind, lifespan}`, or `:usage` for
  # a word it does not take, one said twice, or two that cannot go together (a sealed
  # session on the platform, a fork with anything else).
  defp new_kind(words), do: new_flags(words, %{})

  defp new_flags([], flags), do: new_shape(flags)

  defp new_flags(["--remote", profile | rest], flags) when not is_map_key(flags, :remote) do
    if String.starts_with?(profile, "--"),
      do: :usage,
      else: new_flags(rest, Map.put(flags, :remote, profile))
  end

  defp new_flags([word | rest], flags) do
    case new_flag(word) do
      {key, value} when not is_map_key(flags, key) -> new_flags(rest, Map.put(flags, key, value))
      _twice_or_unknown -> :usage
    end
  end

  defp new_flag("--private"), do: {:private, true}
  defp new_flag("--branch"), do: {:branch, true}
  defp new_flag("--only-me"), do: {:only_me, true}
  defp new_flag("--throwaway"), do: {:lifespan, "throwaway"}
  defp new_flag("--persistent"), do: {:lifespan, "persistent"}
  defp new_flag("--sensitive"), do: {:sensitive, true}
  defp new_flag(_word), do: nil

  defp new_shape(%{branch: true} = flags) when map_size(flags) == 1, do: {:ok, :branch, nil}
  defp new_shape(%{branch: true}), do: :usage
  defp new_shape(%{private: true} = flags) when is_map_key(flags, :remote), do: :usage
  defp new_shape(%{private: true, only_me: true}), do: :usage
  # A sealed session is this computer's, which is not marked sensitive from here yet.
  defp new_shape(%{private: true, sensitive: true}), do: :usage
  defp new_shape(%{private: true} = flags), do: {:ok, :private, extras(flags)}

  defp new_shape(%{only_me: true, remote: profile} = flags),
    do: {:ok, {:only_me, profile}, extras(flags)}

  defp new_shape(%{only_me: true} = flags), do: {:ok, :only_me, extras(flags)}
  defp new_shape(%{remote: profile} = flags), do: {:ok, {:remote, profile}, extras(flags)}
  defp new_shape(flags), do: {:ok, :local, extras(flags)}

  defp extras(flags), do: Map.take(flags, [:lifespan, :sensitive])

  # Here: the session on screen's directory, or with a plane's on screen the one this
  # window was opened in, which is also the directory the picker lists. A branch is a fork
  # of the work on screen, wherever it is.
  defp open_new(state, :local, agent), do: create_here(state, false, agent)
  defp open_new(state, :private, agent), do: create_here(state, true, agent)

  defp open_new(state, :branch, _agent) do
    with {:ok, sid} <- fork_of(state), do: Client.fork_session(sid)
  end

  # What `--branch` forks (root Decision 812): the branch whose window is activated, its own
  # session; the session itself from its own window, or when its agent has work of its own
  # (a pod's, a `troupe run`'s). In command mode the session's own log holds no
  # conversation, the work being in its branches, so with no window activated it says which
  # one it needs rather than fork an empty log.
  @own_log "this session's own log holds no conversation"

  defp fork_of(%{focus: {:window, path}} = state) do
    case state.model.windows[path] do
      %{session_id: child} when is_binary(child) -> {:ok, child}
      _own -> {:ok, state.session_id}
    end
  end

  defp fork_of(state) do
    windows = Model.windows(state.model)

    cond do
      not state.branches? ->
        {:ok, state.session_id}

      Enum.any?(windows, &(&1.path == "root")) ->
        {:ok, state.session_id}

      windows == [] ->
        {:error, "nothing to fork: no branch has started, and " <> @own_log}

      true ->
        {:error,
         "/new --branch forks a branch: open #{which(windows)} and type it there; #{@own_log}"}
    end
  end

  defp which([w]), do: "its window (1 #{w.path})"

  defp which(windows) do
    named = windows |> Enum.with_index(1) |> Enum.map_join(", ", fn {w, n} -> "#{n} #{w.path}" end)
    "the window of the one to fork (#{named})"
  end

  defp create_here(state, private?, agent),
    do:
      Client.create_session({:local, here(state)}, %{
        worktree: "never",
        private: private?,
        profile: agent
      })

  defp here(state), do: if(Client.remote?(state.session_id), do: state.home, else: state.workspace)

  # `/back` goes to the session focused before this one, and this one becomes the way
  # back, as `cd -` does: one step, not a stack. One the daemon let go of is opened again,
  # unless it can no longer be carried on here.
  defp go_back(%{back: nil} = state),
    do: notice(state, "no session to go back to; /sessions lists this directory's")

  defp go_back(%{back: sid} = state) do
    if Client.remote?(sid), do: adopt(state, sid), else: reopen(state, sid)
  end

  defp reopen(state, sid) do
    with {:ok, row} <- Client.get_session({:local, here(state)}, sid),
         nil <- Client.resume_refusal(row),
         {:ok, sid} <- ensure_running(state, row) do
      adopt(state, sid)
    else
      refusal when is_binary(refusal) -> notice(state, refusal)
      {:error, reason} -> notice(state, Client.open_refusal(sid, reason))
    end
  end

  defp rename(previous, sid) do
    if {:tui, previous} in Registry.keys(Troupe.Client.Registry, self()) do
      Registry.unregister(Troupe.Client.Registry, {:tui, previous})
      _ = Registry.register(Troupe.Client.Registry, {:tui, sid}, nil)
    end

    :ok
  end

  # A session nobody has typed into is the scratch session `troupe` opens before you have
  # said anything: nothing in its log will be read again, and leaving it running
  # would keep a watcher and a memory refresher alive behind the session you switched to.
  # One that did something keeps running, so its agents finish and you can switch back.
  defp retire(sid) do
    if Client.has_session?(sid) and Client.idle?(sid) do
      _ = Client.stop_session(sid)
      :ok
    else
      :ok
    end
  end

  ## HQ

  # `/hq` opens the remote page against the plane this machine last logged in
  # to; `/hq <url>` picks another one. With no plane at all it still opens, on
  # the local sessions, which is what makes "local sessions stay visible
  # alongside" true rather than aspirational.
  defp open_hq(state, plane) do
    origin =
      case plane do
        {:remote, _url} = origin -> ensure_plane(origin)
        nil -> ensure_plane(Client.default_plane())
        url when is_binary(url) -> ensure_plane({:remote, url})
      end

    state = %{put_cmd(state, "") | focus: :hq, hq: HQ.open(origin, state.workspace)}
    _ = origin && Client.subscribe_fleet(origin)
    state
  end

  defp ensure_plane(nil), do: nil

  defp ensure_plane({:remote, url}) do
    case Client.connect_plane(url) do
      {:ok, origin} -> origin
      {:error, _reason} -> {:remote, url}
    end
  end

  defp plane_arg(""), do: nil
  defp plane_arg(url), do: url

  defp hq_key(key, state) do
    case HQ.key(state.hq, key) do
      :close ->
        %{state | focus: :command, hq: nil}

      {:ok, hq} ->
        %{state | hq: hq}

      {:open, _hq, session_id} ->
        %{state | hq: nil} |> adopt(session_id)

      # HQ's `n` is `/new`'s screen, on the platform, on the profile HQ has selected.
      {:new_session, hq, profile} ->
        opts =
          [where: :platform, team: HQ.selected_team(hq)] ++
            if(profile, do: [profile: profile], else: [])

        open_new_page(%{state | hq: nil}, opts, hq.origin)

      # HQ's line for what is shared with the person opens the artifacts there.
      {:artifacts, _hq} ->
        open_artifacts(%{state | hq: nil}, tab: :shared)
    end
  end

  ## Files panel

  # `/files` opens the panel on the session's own mount. It is backed by
  # `fs.list`/`fs.read` through the client, so a local session shows its
  # workspace and a remote one its worker's checkout with the same keys.
  defp toggle_files(%{files: nil} = state),
    do: load_files(%{put_cmd(state, "") | focus: :files}, "session:/")

  defp toggle_files(state), do: %{state | focus: :command, files: nil}

  ## MCP servers and skills (troupe-remote Decision 700)

  # `/mcp` opens the page on a live query — every server the layers give this
  # workspace with its state in this session, and every skill — and folds the running
  # servers into the model for the status line, like `/files` listing. `r` reads it
  # again, keeping the cursor.
  defp open_mcp(state, cursor \\ 0) do
    page =
      case Client.sources(state.session_id) do
        {:ok, sources} -> sources
        {:error, reason} -> %{servers: [], skills: [], skipped: [], warnings: [to_message(reason)]}
      end

    model =
      Enum.reduce(page.servers, state.model, fn
        %{state: nil}, m ->
          m

        server, m ->
          %{
            m
            | mcp:
                Map.put(m.mcp, server.name, %{
                  state: server.state,
                  tools: length(server.tools),
                  error: server.error
                })
          }
      end)

    state = %{put_cmd(state, "") | focus: :mcp, mcp_page: page, model: model}
    %{state | mcp_cursor: min(cursor, max(length(View.mcp_entries(state)) - 1, 0))}
  end

  # `/mcp import <path>`, `link <path>`, `unlink <path>`, `remove <name>`,
  # `check <name>`, `sign-in <name>` and `sign-out <name>` manage the servers,
  # `--workspace` on any of them writing the workspace's `.troupe/` file instead of the
  # user's; `/skills` has the same verbs for skills, and either word alone opens the page.
  # `/mcp add <name> …` writes one server from the command line, as the desktop app's form
  # does, and `/mcp try <name> …` runs the same entry once without keeping it.
  defp sources_command(_state, _kind, ""), do: :mcp

  defp sources_command(state, kind, args) do
    {scope, rest} = scope_flag(args)

    case String.split(rest, " ", parts: 2) do
      [verb, target] when verb in ["add", "try"] and kind == "mcp" and target != "" ->
        write_server(state, verb, String.trim(target), scope)

      ["secret", target] when kind == "mcp" ->
        secret_command(state, String.trim(target), scope)

      [verb, target]
      when verb in ["import", "link", "unlink", "remove", "check", "sign-in", "sign-out"] and
             target != "" ->
        manage_source(state, kind, verb, String.trim(target), scope)

      _ ->
        {:error,
         "usage: /#{kind} [import|link|unlink <path> | remove <name>" <>
           check_usage(kind) <> "] [--workspace]"}
    end
  end

  defp check_usage("mcp"),
    do: " | check|sign-in|sign-out <name> | add|try <name> … | secret <name> <KEY> [--header]"

  defp check_usage(_kind), do: ""

  @add_usage "usage: /mcp add|try <name> [--env K=V] [--header K=V] [--oauth] " <>
               "[--client-id ID] [--scope S] [--auto|--ask] [--cd DIR] [--stores-files] " <>
               "[--outside-text|--no-outside-text] " <>
               "[<url> | <command> [args…]] [--workspace]"

  # `/mcp secret <name> <KEY> [--header]` opens the page with the value asked for there,
  # typed as dots: a command line is drawn as typed and kept in the line's history.
  defp secret_command(_state, target, scope) do
    {field, rest} =
      if String.contains?(target, "--header"),
        do: {"headers", target |> String.replace("--header", "") |> String.trim()},
        else: {"env", target}

    case String.split(rest, ~r/\s+/, trim: true) do
      [name, key] -> {:mcp_secret, %{name: name, key: key, field: field, scope: scope, text: ""}}
      _ -> {:error, "usage: /mcp secret <name> <KEY> [--header] [--workspace]"}
    end
  end

  # One server written, merged onto what the layer has under that name: a command or a
  # URL sets the transport and clears the other's keys; with neither, the flags edit the
  # entry there is. Once written it is checked in this session, so it joins it now.
  defp write_server(state, verb, target, scope) do
    with {:ok, name, server} <- parse_server(target) do
      case verb do
        "add" -> add_server(state, name, server, scope)
        "try" -> try_server(state, name, server)
      end
    end
  end

  defp add_server(state, name, server, scope) do
    params = %{scope: scope, name: name, server: server}

    with {:ok, answer} <- Client.manage_sources(state.session_id, "mcp.add", params) |> or_message(),
         {:mcp, checked} <- check_server(state, name) do
      warned = answer["warnings"] |> List.wrap() |> Enum.map_join(&(" · " <> &1))
      {:mcp, "wrote #{name} into #{answer["path"]} · #{checked}#{warned}"}
    end
  end

  # Run once and stopped, never written: what the server offers, or why it did not start.
  defp try_server(state, name, server) do
    case Client.manage_sources(state.session_id, "mcp.check", %{name: name, server: compact(server)}) do
      {:ok, %{"server" => checked}} ->
        {:mcp, "#{name}: #{checked["state"]}#{server_note(checked)} (tried, not kept)"}

      {:error, reason} ->
        {:error, to_message(reason)}
    end
  end

  defp or_message({:ok, answer}), do: {:ok, answer}
  defp or_message({:error, reason}), do: {:error, to_message(reason)}

  # A try is a whole entry, so the `null`s that clear a key in a write mean nothing there.
  defp compact(server), do: Map.reject(server, fn {_key, value} -> is_nil(value) end)

  @doc false
  # The flags come first; the first word that is not one is the URL or the command, and
  # every word after the command is its arguments, flags and all. `K=` with nothing after
  # it takes `K` out of the entry's env or headers.
  def parse_server(target) do
    case OptionParser.split(target) do
      [name | words] -> parse_words(words, name, %{})
      [] -> {:error, @add_usage}
    end
  end

  defp parse_words([], name, server), do: {:ok, name, server}

  defp parse_words(["--env", pair | rest], name, server),
    do: with({:ok, server} <- put_pair(server, "env", pair), do: parse_words(rest, name, server))

  defp parse_words(["--header", pair | rest], name, server),
    do:
      with({:ok, server} <- put_pair(server, "headers", pair), do: parse_words(rest, name, server))

  defp parse_words(["--oauth" | rest], name, server),
    do: parse_words(rest, name, Map.update(server, "oauth", %{}, & &1))

  defp parse_words(["--client-id", id | rest], name, server),
    do: parse_words(rest, name, put_oauth(server, "client_id", id))

  defp parse_words(["--scope", scope | rest], name, server) do
    scopes = (get_in(server, ["oauth", "scopes"]) || []) ++ [scope]
    parse_words(rest, name, put_oauth(server, "scopes", scopes))
  end

  defp parse_words(["--auto" | rest], name, server),
    do: parse_words(rest, name, Map.put(server, "permission", "auto"))

  defp parse_words(["--ask" | rest], name, server),
    do: parse_words(rest, name, Map.put(server, "permission", "ask"))

  defp parse_words(["--cd", dir | rest], name, server),
    do: parse_words(rest, name, Map.put(server, "cd", dir))

  defp parse_words(["--stores-files" | rest], name, server),
    do: parse_words(rest, name, Map.put(server, "stores", "files"))

  defp parse_words(["--outside-text" | rest], name, server),
    do: parse_words(rest, name, Map.put(server, "returns", "outside_text"))

  defp parse_words(["--no-outside-text" | rest], name, server),
    do: parse_words(rest, name, Map.merge(server, %{"returns" => nil, "outside_text" => nil}))

  defp parse_words(["--" <> _flag | _rest], _name, _server), do: {:error, @add_usage}

  defp parse_words([word | rest], name, server) do
    if String.starts_with?(word, ["http://", "https://"]) and rest == [] do
      {:ok, name,
       Map.merge(server, %{"url" => word, "command" => nil, "args" => nil, "env" => nil})}
    else
      {:ok, name,
       Map.merge(server, %{
         "command" => word,
         "args" => rest,
         "url" => nil,
         "headers" => nil,
         "oauth" => nil
       })}
    end
  end

  defp put_pair(server, key, pair) do
    case String.split(pair, "=", parts: 2) do
      [k, v] when k != "" ->
        {:ok, Map.update(server, key, %{k => blank(v)}, &Map.put(&1, k, blank(v)))}

      _ ->
        {:error, "#{key} takes K=V, not #{pair}"}
    end
  end

  defp blank(""), do: nil
  defp blank(value), do: value

  defp put_oauth(server, key, value),
    do: Map.update(server, "oauth", %{key => value}, &Map.put(&1 || %{}, key, value))

  defp scope_flag(args) do
    if String.contains?(args, "--workspace"),
      do: {"workspace", args |> String.replace("--workspace", "") |> String.trim()},
      else: {"user", args}
  end

  defp manage_source(state, kind, "import", path, scope),
    do: add_source(state, kind, path, scope, false)

  defp manage_source(state, kind, "link", path, scope),
    do: add_source(state, kind, path, scope, true)

  defp manage_source(state, kind, "unlink", path, scope),
    do: remove_source(state, kind, %{include: Path.expand(path)}, scope)

  defp manage_source(state, kind, "remove", name, scope),
    do: remove_source(state, kind, %{name: name}, scope)

  defp manage_source(state, "mcp", "check", name, _scope), do: check_server(state, name)
  defp manage_source(state, "mcp", "sign-in", name, _scope), do: sign_in_server(state, name)
  defp manage_source(state, "mcp", "sign-out", name, _scope), do: sign_out_server(state, name)

  defp manage_source(_state, "skills", "check", _name, _scope),
    do: {:error, "a skill has nothing to check; the page shows where it is"}

  defp manage_source(_state, "skills", verb, _name, _scope) when verb in ["sign-in", "sign-out"],
    do: {:error, "a skill has no sign-in; a server that wants you has one"}

  defp add_source(state, kind, path, scope, link?) do
    params = %{scope: scope, from: Path.expand(path), link: link?}

    case Client.manage_sources(state.session_id, kind <> ".add", params) do
      {:ok, answer} -> {:mcp, added_notice(kind, answer)}
      {:error, reason} -> {:error, to_message(reason)}
    end
  end

  defp added_notice(kind, answer) do
    what = if kind == "mcp", do: "servers", else: "skills"
    verb = if answer["linked"], do: "linked", else: "imported"
    added = answer["added"] |> List.wrap() |> Enum.join(", ")
    skipped = answer["skipped"] |> List.wrap() |> Enum.map(&"#{&1["name"]} (#{&1["reason"]})")

    ["#{verb} #{what} #{if added == "", do: "(none)", else: added} into #{answer["path"]}"]
    |> Kernel.++(if skipped == [], do: [], else: ["skipped " <> Enum.join(skipped, "; ")])
    |> Kernel.++(List.wrap(answer["warnings"]))
    |> Enum.join(" · ")
  end

  # A server taken out of its file is checked afterwards, which is what stops the one
  # this session still runs under that name; a check that finds no server is the point.
  defp remove_source(state, kind, what, scope) do
    case Client.manage_sources(state.session_id, kind <> ".remove", Map.put(what, :scope, scope)) do
      {:ok, %{"removed" => removed}} ->
        if kind == "mcp", do: Enum.each(removed, &stop_removed(state, &1))
        {:mcp, "removed #{Enum.join(removed, ", ")} from the #{scope} #{kind}"}

      {:ok, _answer} ->
        {:mcp, "removed"}

      {:error, reason} ->
        {:error, to_message(reason)}
    end
  end

  defp stop_removed(state, name),
    do:
      Client.manage_sources(state.session_id, "mcp.check", %{
        session_id: state.session_id,
        name: name
      })

  # A check on this session's server reads its file again and starts what it says now,
  # which is also how one that died is brought back.
  defp check_server(state, name) do
    case Client.manage_sources(state.session_id, "mcp.check", %{
           session_id: state.session_id,
           name: name
         }) do
      {:ok, %{"server" => server}} -> {:mcp, "#{name}: #{server["state"]}#{server_note(server)}"}
      {:ok, _answer} -> {:mcp, "#{name}: checked"}
      {:error, reason} -> {:error, to_message(reason)}
    end
  end

  # A server that wants the person signed in (troupe-remote Decision 741): the daemon
  # starts the sign-in and listens for the browser on this machine; the TUI opens the
  # URL it answers, and keeps it on the page for a person whose browser did not open.
  # The page shows how it stands after `r`, and a session waiting for it carries on by
  # itself once it lands.
  defp sign_in_server(state, name) do
    case Client.manage_sources(state.session_id, "mcp.sign_in", %{name: name}) do
      {:ok, %{"url" => url} = answer} ->
        text =
          case open_url(url) do
            :ok ->
              "#{name}: finish signing in in your browser"

            {:error, _why} ->
              "#{name}: open the sign-in URL on the page in a browser on this machine"
          end

        {:mcp_sign_in, name, url, text <> asking(answer) <> ", then r"}

      {:ok, _answer} ->
        {:error, "#{name}: the daemon answered no sign-in URL"}

      {:error, reason} ->
        {:error, to_message(reason)}
    end
  end

  # What the person is asked to grant, so a sign-in for a wider scope says what it is for
  # (troupe-remote Decision 872).
  defp asking(%{"scopes" => [_ | _] = scopes}), do: " (asking for #{Enum.join(scopes, " ")})"
  defp asking(_answer), do: ""

  # And the provider is told, where it can be (troupe-remote Decision 872).
  defp sign_out_server(state, name) do
    case Client.manage_sources(state.session_id, "mcp.sign_out", %{name: name}) do
      {:ok, answer} ->
        told = Client.revocation_text(answer["revocation"])
        {:mcp, "#{name}: signed out on this machine; #{told}"}

      {:error, reason} ->
        {:error, to_message(reason)}
    end
  end

  # The opener is configurable so the suite opens no browser: `:troupe, :open_url`.
  defp open_url(url) do
    opener = Application.get_env(:troupe, :open_url, &Client.open_url/1)
    opener.(url)
  end

  defp signing_in(state, {:mcp_sign_in, name, url, text}) do
    %{state | mcp_sign_in: %{name: name, url: url}}
    |> notice(text)
    |> open_mcp(state.mcp_cursor)
  end

  defp server_note(%{"error" => error}) when is_binary(error) and error != "", do: " — " <> error
  defp server_note(%{"tools" => [_ | _] = tools}), do: ", #{length(tools)} tools"
  defp server_note(_server), do: ""

  # What the page's keys do to the selected entry. A server from `config.yaml` is
  # edited by hand, as it always was.
  defp mcp_selected(state), do: Enum.at(View.mcp_entries(state), state.mcp_cursor)

  defp mcp_act(state, nil), do: state

  defp mcp_act(state, result) do
    case result do
      {:mcp, text} -> state |> notice(text) |> open_mcp(state.mcp_cursor)
      {:mcp_sign_in, _name, _url, _text} = signing -> signing_in(state, signing)
      {:error, text} -> notice(state, text)
    end
  end

  defp mcp_check_selected(state) do
    case mcp_selected(state) do
      {:server, server} -> check_server(state, server.name)
      _other -> nil
    end
  end

  defp mcp_sign_in_selected(state) do
    case mcp_selected(state) do
      {:server, %{auth: %{}} = server} ->
        sign_in_server(state, server.name)

      {:server, server} ->
        {:error,
         "#{server.name} takes no sign-in; give its entry an oauth, {} where its " <>
           "authorization server registers clients, or with oauth.client_id"}

      _other ->
        nil
    end
  end

  defp mcp_sign_out_selected(state) do
    case mcp_selected(state) do
      {:server, %{auth: %{}} = server} -> sign_out_server(state, server.name)
      {:server, server} -> {:error, "#{server.name} takes no sign-in"}
      _other -> nil
    end
  end

  defp mcp_toggle_selected(state) do
    case mcp_selected(state) do
      {:server, %{layer: layer} = server} when layer in [:user, :workspace] ->
        params = %{
          scope: Atom.to_string(layer),
          name: server.name,
          server: %{disabled: not server.disabled?}
        }

        case Client.manage_sources(state.session_id, "mcp.add", params) do
          {:ok, _} -> check_server(state, server.name)
          {:error, reason} -> {:error, to_message(reason)}
        end

      {:server, _server} ->
        {:error, "a server from config.yaml is enabled or disabled there"}

      _other ->
        nil
    end
  end

  defp mcp_remove_selected(state) do
    case mcp_selected(state) do
      {:server, %{layer: layer} = server} when layer in [:user, :workspace] ->
        remove_source(state, "mcp", %{name: server.name}, Atom.to_string(layer))

      {:server, _server} ->
        {:error, "a server from config.yaml is removed there"}

      {kind, %{name: name, layer: layer}}
      when kind in [:skill, :skipped] and layer in [:user, :workspace] and is_binary(name) ->
        remove_source(state, "skills", %{name: name}, Atom.to_string(layer))

      {_kind, skill} ->
        {:error, not_ours(skill)}

      nil ->
        nil
    end
  end

  # A skill in an `.agents/skills` is read where it is and never written (root Decision
  # 822): nothing in Troupe's own files to remove, so the notice says whose it is.
  defp not_ours(%{name: nil, dir: dir, reason: reason}),
    do: "#{dir} is not read (#{reason}), so there is nothing of it to remove"

  defp not_ours(%{name: name, layer: :agents} = skill),
    do:
      "#{name} is the repository's, in #{skill.dir}: Troupe reads .agents/skills where it is " <>
        "and never writes there, so remove it from the repository, or give .troupe/skills " <>
        "a skill of that name to use instead"

  defp not_ours(%{name: name, layer: :user_agents} = skill),
    do:
      "#{name} is in your #{skill.dir}, which other tools read too: Troupe reads " <>
        "~/.agents/skills where it is and never writes there, so remove it there"

  defp not_ours(%{name: name, layer: layer}),
    do: "#{name} comes from the #{layer} layer, which Troupe does not write"

  defp load_files(state, path) do
    case Client.fs_list(state.session_id, path) do
      {:ok, entries} ->
        %{
          state
          | files: %{
              path: path,
              entries: entries,
              cursor: 0,
              preview: nil,
              error: nil,
              version: state.model.files_version
            }
        }

      {:error, reason} ->
        files =
          state.files || %{path: path, entries: [], cursor: 0, preview: nil, error: nil, version: 0}

        %{state | files: %{files | error: to_message(reason), version: state.model.files_version}}
    end
  end

  # `fs_changed` bumps the model's version; an open panel reloads from it, which
  # is the whole of "live-updated" and costs nothing while the panel is closed.
  defp refresh_files(%{files: nil} = state), do: state

  defp refresh_files(%{files: %{version: version}} = state) do
    if version == state.model.files_version, do: state, else: load_files(state, state.files.path)
  end

  defp files_key(%Key{code: "esc"}, %{files: %{preview: preview}} = state) when preview != nil,
    do: %{state | files: %{state.files | preview: nil}}

  defp files_key(%Key{code: "esc"}, state), do: %{state | focus: :command, files: nil}

  defp files_key(%Key{code: code}, %{files: f} = state) when code in ["up", "k"],
    do: %{state | files: %{f | cursor: max(f.cursor - 1, 0)}}

  defp files_key(%Key{code: code}, %{files: f} = state) when code in ["down", "j"] do
    {entries, cursor} = View.files_view(state)
    %{state | files: %{f | cursor: min(cursor + 1, max(length(entries) - 1, 0))}}
  end

  defp files_key(%Key{code: "r"}, state), do: load_files(state, state.files.path)

  defp files_key(%Key{code: code}, state) when code in ["backspace", "left"],
    do: load_files(state, parent(state.files.path))

  defp files_key(%Key{code: "enter"}, state) do
    {entries, cursor} = View.files_view(state)

    case Enum.at(entries, cursor) do
      nil -> state
      %{dir?: true} = entry -> load_files(state, mount_of(state.files.path) <> entry.path)
      entry -> preview(state, entry)
    end
  end

  defp files_key(_key, state), do: state

  ## Scratchpad

  # `/scratch` lists the documents the cards name (TUI Decision 159), every window's;
  # `/scratch <name>` opens the latest of that name at once. The words are read when a
  # document is opened, and again when a newer card for it comes in.
  defp open_scratch(state, "") do
    scratch = %{
      cursor: 0,
      open: nil,
      error: nil,
      version: state.model.scratch_version,
      lost: MapSet.new()
    }

    with_lost(%{put_cmd(state, "") | focus: :scratch, scratch: scratch})
  end

  defp open_scratch(state, name) do
    state = open_scratch(state, "")
    wanted = String.downcase(name)

    found =
      state.model
      |> Model.scratch_documents()
      |> Enum.with_index()
      |> Enum.filter(fn {doc, _i} -> doc.name == wanted end)
      |> List.last()

    case found do
      nil -> notice(state, "no document named #{name} on the scratchpad")
      {doc, i} -> read_document(%{state | scratch: %{state.scratch | cursor: i}}, doc)
    end
  end

  # Which documents a sleep lost is in `scratch.list` alone: asked of each window that has
  # a document, when the pad opens and after each card, and a lost one is not read.
  defp with_lost(state) do
    lost =
      state.model
      |> Model.scratch_documents()
      |> Enum.map(& &1.window)
      |> Enum.uniq()
      |> Enum.flat_map(fn window ->
        case Client.scratch_lost(state.session_id, window) do
          {:ok, names} -> Enum.map(names, &{window, &1})
          {:error, _reason} -> []
        end
      end)
      |> MapSet.new()

    %{state | scratch: %{state.scratch | lost: lost}}
  end

  defp read_document(%{scratch: %{lost: lost}} = state, doc) do
    if MapSet.member?(lost, {doc.window, doc.name}) do
      %{state | scratch: %{state.scratch | error: View.lost_sentence(doc)}}
    else
      read_document_words(state, doc)
    end
  end

  defp read_document_words(state, doc) do
    case Client.scratch_read(state.session_id, doc.window, doc.path) do
      {:ok, content} ->
        scroll =
          case state.scratch.open do
            %{window: window, name: name, scroll: scroll}
            when window == doc.window and name == doc.name ->
              scroll

            _ ->
              0
          end

        open = %{
          window: doc.window,
          name: doc.name,
          title: doc.title,
          version: doc.version,
          lines: Model.document_lines(doc.kind, content),
          scroll: scroll
        }

        %{state | scratch: %{state.scratch | open: open, error: nil}}

      {:error, reason} ->
        %{state | scratch: %{state.scratch | error: to_message(reason)}}
    end
  end

  # A card newer than the open document's version reads it again; nothing is asked while
  # no card has come in since.
  defp refresh_scratch(%{scratch: %{version: version}} = state)
       when version == state.model.scratch_version,
       do: state

  defp refresh_scratch(%{scratch: %{open: open} = scratch} = state) when is_map(open) do
    state = with_lost(%{state | scratch: %{scratch | version: state.model.scratch_version}})
    docs = Model.scratch_documents(state.model)

    case Enum.find(docs, &(&1.window == open.window and &1.name == open.name)) do
      %{version: version} = doc when version > open.version -> read_document(state, doc)
      _ -> state
    end
  end

  defp refresh_scratch(%{scratch: %{} = scratch} = state),
    do: with_lost(%{state | scratch: %{scratch | version: state.model.scratch_version}})

  defp refresh_scratch(state), do: state

  defp scratch_key(%Key{code: "esc"}, %{scratch: %{open: open}} = state) when is_map(open),
    do: %{state | scratch: %{state.scratch | open: nil}}

  defp scratch_key(%Key{code: "esc"}, state), do: %{state | focus: :command, scratch: nil}

  defp scratch_key(%Key{code: code}, state) when code in ["up", "k"], do: scratch_move(state, -1)
  defp scratch_key(%Key{code: code}, state) when code in ["down", "j"], do: scratch_move(state, 1)
  defp scratch_key(%Key{code: "page_up"}, state), do: scratch_move(state, -10)
  defp scratch_key(%Key{code: "page_down"}, state), do: scratch_move(state, 10)

  defp scratch_key(%Key{code: "enter"}, state) do
    {docs, cursor} = View.scratch_view(state)

    case Enum.at(docs, cursor) do
      nil -> state
      doc -> read_document(state, doc)
    end
  end

  defp scratch_key(_key, state), do: state

  # With a document open the rows scroll; otherwise the cursor moves, a row a notch.
  defp scratch_move(%{scratch: %{open: open} = scratch} = state, step) when is_map(open),
    do: %{state | scratch: %{scratch | open: %{open | scroll: max(open.scroll + step, 0)}}}

  defp scratch_move(%{scratch: %{} = scratch} = state, step) do
    {docs, cursor} = View.scratch_view(state)
    step = if abs(step) >= 3, do: div(step, 3), else: step

    %{
      state
      | scratch: %{
          scratch
          | cursor: cursor |> Kernel.+(step) |> max(0) |> min(max(length(docs) - 1, 0))
        }
    }
  end

  defp scratch_move(state, _step), do: state

  ## MCP page

  defp mcp_key(%Key{code: "esc"}, state), do: to_command_line(state)

  defp mcp_key(%Key{code: code}, state) when code in ["up", "k"],
    do: %{state | mcp_cursor: max(state.mcp_cursor - 1, 0)}

  defp mcp_key(%Key{code: code}, state) when code in ["down", "j"] do
    count = length(View.mcp_entries(state))
    %{state | mcp_cursor: min(state.mcp_cursor + 1, max(count - 1, 0))}
  end

  defp mcp_key(%Key{code: "r"}, state), do: open_mcp(state, state.mcp_cursor)
  defp mcp_key(%Key{code: "c"}, state), do: mcp_act(state, mcp_check_selected(state))
  defp mcp_key(%Key{code: "d"}, state), do: mcp_act(state, mcp_toggle_selected(state))
  defp mcp_key(%Key{code: "x"}, state), do: mcp_act(state, mcp_remove_selected(state))
  defp mcp_key(%Key{code: "s"}, state), do: mcp_act(state, mcp_sign_in_selected(state))
  defp mcp_key(%Key{code: "o"}, state), do: mcp_act(state, mcp_sign_out_selected(state))
  defp mcp_key(%Key{code: "p"}, state), do: mcp_secret_selected(state)
  defp mcp_key(%Key{code: "l"}, state), do: mcp_act(state, bring_skills_selected(state, true))
  defp mcp_key(%Key{code: "i"}, state), do: mcp_act(state, bring_skills_selected(state, false))

  defp mcp_key(_key, state), do: state

  # The value being typed: kept on Enter, dropped on Esc, and never drawn but as dots.
  defp secret_key(%Key{code: "esc"}, state),
    do: notice(%{state | mcp_secret: nil}, "left as it was")

  defp secret_key(%Key{code: "enter"}, %{mcp_secret: %{text: ""}} = state),
    do: notice(state, "type or paste the value first, or Esc")

  defp secret_key(%Key{code: "enter"}, %{mcp_secret: asking} = state) do
    state = %{state | mcp_secret: nil}
    mcp_act(state, keep_secret(state, asking))
  end

  defp secret_key(%Key{code: "backspace"}, %{mcp_secret: %{text: text} = asking} = state),
    do: %{state | mcp_secret: %{asking | text: String.slice(text, 0..-2//1)}}

  defp secret_key(%Key{code: code, modifiers: mods}, %{mcp_secret: %{text: text} = asking} = state)
       when is_binary(code) and mods in [[], ["shift"]] do
    if String.length(code) == 1,
      do: %{state | mcp_secret: %{asking | text: text <> code}},
      else: state
  end

  defp secret_key(_key, state), do: state

  # `p` on a server: the first value it wants, or, where it wants none, why not here.
  defp mcp_secret_selected(state) do
    case mcp_selected(state) do
      {:server, %{missing: [key | _]} = server} ->
        ask_secret(state, server.name, key, field_of(server, key), layer_scope(server.layer))

      {:server, server} ->
        notice(
          state,
          "#{server.name} wants no value now; /mcp secret #{server.name} <KEY> [--header] keeps one in your keychain"
        )

      _other ->
        state
    end
  end

  defp ask_secret(state, name, key, field, scope),
    do: %{state | mcp_secret: %{name: name, key: key, field: field, scope: scope, text: ""}}

  # A key the server's headers name is a header's; anything else a variable.
  defp field_of(server, key),
    do: if(key in Map.get(server, :headers, []), do: "headers", else: "env")

  defp layer_scope(:workspace), do: "workspace"
  defp layer_scope(_layer), do: "user"

  # Into the keychain, the reference into the entry, and the server started again here.
  defp keep_secret(state, %{name: name, key: key, field: field, scope: scope, text: text}) do
    params = %{scope: scope, name: name, key: key, field: field, value: text}

    case Client.manage_sources(state.session_id, "mcp.secret", params) do
      {:ok, _answer} ->
        case check_server(state, name) do
          {:mcp, checked} -> {:mcp, "kept #{key} in your keychain · #{checked}"}
          other -> other
        end

      {:error, reason} ->
        {:error, to_message(reason)}
    end
  end

  # Another tool's directory of skills: read where it is (`l`) or copied in (`i`).
  defp bring_skills_selected(state, link?) do
    case mcp_selected(state) do
      {:found, found} ->
        params = %{scope: found.scope, from: found.from, link: link?}

        case Client.manage_sources(state.session_id, "skills.add", params) do
          {:ok, answer} -> {:mcp, added_notice("skills", answer)}
          {:error, reason} -> {:error, to_message(reason)}
        end

      _other ->
        nil
    end
  end

  ## Agents (TUI Decision 156)

  defp ask_agent_rows(sid) do
    server = self()
    {:ok, _task} = Task.start(fn -> send(server, {:agent_rows, sid, agent_rows(sid)}) end)
    :ok
  end

  defp stale_plane_link?(%{plane_linked_at: nil}), do: true

  defp stale_plane_link?(%{plane_linked_at: at}),
    do: System.monotonic_time(:millisecond) - at > :timer.minutes(1)

  # Off the screen's process, as the agent rows are: a daemon slow to answer holds nothing.
  defp ask_plane_link do
    server = self()

    {:ok, _task} =
      Task.start(fn ->
        linked? = match?({:ok, %{"linked" => true}}, Client.identity())
        send(server, {:plane_linked, linked?})
      end)

    :ok
  end

  # `agents.list`'s rows by name, which the palette's agent rows carry their badges from.
  defp agent_rows(sid) do
    case Client.agents(sid, "agents.list") do
      {:ok, %{"agents" => rows}} when is_list(rows) -> Map.new(rows, &{&1["name"], &1})
      _none -> %{}
    end
  end

  # An agent written or taken away: the table (whose agent rows are the session's agents,
  # read from their files) and the rows are read again, and an open page with them.
  defp agents_changed(state) do
    sid = state.session_id

    state = %{
      state
      | agents: Client.commands(sid),
        commands: Client.command_table(sid),
        agent_rows: agent_rows(sid)
    }

    case state.agents_page do
      %{} = page -> %{state | agents_page: Agents.reload(page, sid)}
      nil -> state
    end
  end

  # `/agents` is the one picker at the manager's density (#594): every agent, the
  # subagents too, with the manager's keys. What they do to an agent is done on the
  # manager's page, which comes back to the picker.
  defp open_agents(state) do
    {current, window, start} = picker_context(state)

    case AgentChooser.open(state.session_id, current,
           title: " agents ",
           for: :manage,
           density: :manager,
           window: window,
           start: start
         ) do
      {:ok, picker} -> %{put_cmd(state, "") | focus: :switcher, switcher: picker}
      {:error, reason} -> notice(state, "the agents could not be listed: " <> to_message(reason))
    end
  end

  # The manager's page, opened from the picker, goes back to it: Esc with the selection
  # kept, and a save with the cursor on what was saved, so making an agent and starting on
  # it are one step.
  defp agents_key(key, %{agents_page: page} = state) do
    case Agents.key(page, key, state.session_id) do
      {:ok, page} ->
        %{state | agents_page: page}

      {:close, _page} ->
        back_to_picker(state, nil, nil)

      {:changed, page} ->
        state = agents_changed(%{state | agents_page: page})
        back_to_picker(state, Map.get(page, :saved), page.status)

      # The frame that says the editor is open is drawn before it opens.
      {:edit, page, request} ->
        send(self(), {:run_editor, request})

        %{
          state
          | agents_page: %{page | status: "editing #{request.name}: close the editor to come back"}
        }
    end
  end

  defp back_to_picker(%{switcher: %{} = picker} = state, select, status) do
    %{
      state
      | focus: :switcher,
        agents_page: nil,
        switcher: AgentChooser.reload(picker, state.session_id, select, status)
    }
  end

  defp back_to_picker(state, _select, _status), do: %{state | focus: :command, agents_page: nil}

  defp write_temp(path, text) do
    case File.write(path, text, [:exclusive]) do
      :ok -> :ok
      {:error, reason} -> {:error, "could not write #{path}: #{:file.format_error(reason)}"}
    end
  end

  defp edit_temp(path, mouse?) do
    {terminal?, outcome} =
      case Client.edit_file(path, mouse: mouse?) do
        {:terminal, outcome} -> {true, outcome}
        outcome -> {false, outcome}
      end

    case outcome do
      :ok -> {terminal?, read_temp(path)}
      {:error, _reason} = failed -> {terminal?, failed}
    end
  end

  defp read_temp(path) do
    case File.read(path) do
      {:ok, text} -> {:ok, text}
      {:error, reason} -> {:error, "could not read #{path} back: #{:file.format_error(reason)}"}
    end
  end

  # Tab in a window opens the one agent picker over it, the cursor on the
  # agent the window runs, Enter switching it.
  defp open_switcher(state, path) do
    w = Map.fetch!(state.model.windows, path)

    start =
      unless state.branches?,
        do: "a remote session runs one profile; create another session from HQ"

    case AgentChooser.open(state.session_id, w.profile,
           title: " the agent #{path} runs ",
           for: {:window, path},
           window: path,
           start: start
         ) do
      {:ok, switcher} -> %{state | focus: :switcher, switcher: switcher}
      {:error, reason} -> notice(state, reason)
    end
  end

  # What the picker was opened over, which Esc goes back to.
  defp picker_back(%{switcher: %{for: {:window, path}}} = state) do
    if Map.has_key?(state.model.windows, path),
      do: %{state | focus: {:window, path}, switcher: nil},
      else: %{state | focus: :command, switcher: nil}
  end

  defp picker_back(%{switcher: %{for: {:new, :screen}}, new_page: %{}} = state),
    do: %{state | focus: :new_session, switcher: nil}

  defp picker_back(state), do: %{state | focus: :command, switcher: nil}

  # The picker's three actions. A switch keeps the window's conversation; the agent picked
  # runs it from its next turn, and the switch is in its transcript once the daemon has
  # made it (root Decision 841). A start is command mode's branch, on the task typed before
  # Ctrl-N or the one typed next. A new session is `/new`'s, on the agent. An edit, a copy,
  # a delete and a new agent made from one are the manager's page on the agent, which
  # comes back here.
  defp switcher_key(key, %{switcher: chooser} = state) do
    case AgentChooser.key(chooser, key, state.session_id) do
      {:ok, chooser} ->
        %{state | switcher: chooser}

      :close ->
        picker_back(state)

      {:switch, name, path} when name == chooser.current ->
        notice(picker_back(state), "#{path} runs #{name} already")

      {:switch, name, path} ->
        back = picker_back(state)

        case Client.switch_profile(state.session_id, path, name) do
          :ok -> notice(back, "#{path} runs #{name} from its next turn; its conversation stays")
          {:error, reason} -> notice(back, "#{path} is not switched: " <> to_message(reason))
        end

      {:start, name, where} ->
        prompt =
          case chooser.for do
            {:start, prompt} -> prompt
            _window -> ""
          end

        chosen(state, name, where, prompt)

      {:new, name} when chooser.for == {:new, :screen} and state.new_page != nil ->
        %{
          state
          | focus: :new_session,
            switcher: nil,
            new_page: NewSessionPage.chose_agent(state.new_page, name)
        }

      {:new, name} ->
        {:new, kind} = chooser.for
        open_kind(%{state | focus: :command, switcher: nil}, kind, name)

      # The manager's page on the agent, given the key; the picker stays behind it.
      {:manage, name, code} ->
        page = Agents.open(state.session_id, name)
        agents_key(%Key{code: code}, %{put_cmd(state, "") | focus: :agents, agents_page: page})

      {:new_from, name} ->
        page = state.session_id |> Agents.open(name) |> Agents.new_from(state.session_id, name)
        %{put_cmd(state, "") | focus: :agents, agents_page: page}
    end
  end

  ## Memory page (root Decision 839)

  # `/memory` opens the page on a live `memory.get`: the facts kind by kind with their
  # status, the selected one's evidence beside them. A daemon from before facts, or a
  # brief that is off, is answered on the notice line as `/memory` always was. `r` reads
  # it again, keeping the cursor.
  defp open_memory(state, cursor \\ 0) do
    case Client.memory_facts(state.session_id) do
      {:ok, page} ->
        state = %{put_cmd(state, "") | focus: :memory, memory: Map.put(page, :cursor, 0)}
        move_memory(state, cursor)

      :no_facts ->
        notice(state, state.session_id |> Client.memory("") |> notice_text())

      {:error, reason} ->
        notice(state, to_message(reason))
    end
  end

  defp notice_text({:ok, text}), do: text
  defp notice_text({:error, reason}), do: to_message(reason)

  defp memory_key(%Key{code: "esc"}, state), do: to_command_line(state)
  defp memory_key(%Key{code: code}, state) when code in ["up", "k"], do: move_memory(state, -1)
  defp memory_key(%Key{code: code}, state) when code in ["down", "j"], do: move_memory(state, 1)
  defp memory_key(%Key{code: "r"}, state), do: open_memory(state, state.memory.cursor)
  defp memory_key(%Key{code: "x"}, state), do: forget_selected(state)
  defp memory_key(_key, state), do: state

  defp move_memory(state, step) do
    last = max(length(View.memory_facts(state)) - 1, 0)
    %{state | memory: %{state.memory | cursor: (state.memory.cursor + step) |> max(0) |> min(last)}}
  end

  # One fact, by its id; what it said goes on the notice line.
  defp forget_selected(state) do
    case Enum.at(View.memory_facts(state), state.memory.cursor) do
      nil ->
        state

      fact ->
        case Client.forget_fact(state.session_id, fact["id"]) do
          :ok -> state |> open_memory(state.memory.cursor) |> notice("forgot: #{fact["claim"]}")
          {:error, reason} -> notice(state, to_message(reason))
        end
    end
  end

  ## The person's own things: artifacts and memory

  # `/artifacts` from a window whose server fetches an artifact by name
  # is also the picker for the window's message: `a` attaches the one on the cursor, and the
  # page goes back to the window.
  defp open_artifacts(state, opts \\ []) do
    opts =
      case state.focus do
        {:window, path} ->
          if Model.attach_artifact?(state.model), do: Keyword.put(opts, :attach, path), else: opts

        _ ->
          opts
      end

    %{
      put_cmd(state, "")
      | focus: :artifacts,
        artifacts_page: ArtifactsPage.open(state.session_id, state.workspace, opts)
    }
  end

  defp artifacts_key(key, state) do
    case ArtifactsPage.key(state.artifacts_page, key) do
      :close ->
        %{state | focus: back_from_artifacts(state.artifacts_page), artifacts_page: nil}

      {:ok, page} ->
        %{state | artifacts_page: page}

      {:attach, path, artifact} ->
        %{
          state
          | focus: {:window, path},
            artifacts_page: nil,
            attached: Map.put(state.attached, path, artifact)
        }
    end
  end

  defp back_from_artifacts(%{attach: path}) when is_binary(path), do: {:window, path}
  defp back_from_artifacts(_page), do: :command

  defp open_profiles(state, name),
    do: %{put_cmd(state, "") | focus: :profiles, profiles_page: ProfilesPage.open(nil, name)}

  defp open_notifications(state),
    do: %{put_cmd(state, "") | focus: :notifications, notifications_page: NotificationsPage.open()}

  defp open_connections(state),
    do: %{put_cmd(state, "") | focus: :connections, connections_page: ConnectionsPage.open()}

  defp connections_key(key, state) do
    case ConnectionsPage.key(state.connections_page, key) do
      :close -> %{state | focus: :command, connections_page: nil}
      {:ok, page} -> %{state | connections_page: page}
    end
  end

  defp open_schedules(state),
    do: %{put_cmd(state, "") | focus: :schedules, schedules_page: SchedulesPage.open()}

  defp schedules_key(key, state) do
    case SchedulesPage.key(state.schedules_page, key) do
      :close -> %{state | focus: :command, schedules_page: nil}
      {:ok, page} -> %{state | schedules_page: page}
      {:open, sid} -> open_by_id(%{state | focus: :command, schedules_page: nil}, sid)
    end
  end

  defp notifications_key(key, state) do
    case NotificationsPage.key(state.notifications_page, key) do
      :close -> %{state | focus: :command, notifications_page: nil}
      {:ok, page} -> %{state | notifications_page: page}
    end
  end

  defp profiles_key(key, state) do
    case ProfilesPage.key(state.profiles_page, key) do
      :close -> %{state | focus: :command, profiles_page: nil}
      {:ok, page} -> %{state | profiles_page: page}
    end
  end

  # The wheel scrolls an open page three rows a notch, and moves the list's cursor one.
  defp profiles_wheel(%{profiles_page: %{name: name} = page} = state, step) when is_binary(name),
    do: %{state | profiles_page: ProfilesPage.scroll(page, step)}

  defp profiles_wheel(state, step),
    do: profiles_key(%Key{code: if(step < 0, do: "up", else: "down")}, state)

  defp open_own_memory(state),
    do: %{put_cmd(state, "") | focus: :own_memory, memory_page: MemoryPage.open()}

  # An entry's words in the person's own editor are written once the frame that says so is
  # drawn, as an agent's are: the editor holds the terminal, or a window of its own.
  defp own_memory_key(key, state) do
    case MemoryPage.key(state.memory_page, key) do
      :close ->
        %{state | focus: :command, memory_page: nil}

      {:ok, page} ->
        %{state | memory_page: page}

      {:edit, page, request} ->
        send(self(), {:run_memory_editor, request})

        %{
          state
          | memory_page: %{
              page
              | status:
                  "editing “#{request.topic}” in your editor; save and close it to save it here"
            }
        }
    end
  end

  # A save of the person's memory, here or anywhere, or an agent's entry, reaches this
  # machine's copy and every client hears it: the page open on it reads it again.
  defp memory_heard(%{memory_page: %{} = page} = state),
    do: %{state | memory_page: MemoryPage.load(page), dirty: true}

  defp memory_heard(state), do: state

  defp preview(state, entry) do
    path = mount_of(state.files.path) <> entry.path

    case Client.fs_read(state.session_id, path) do
      {:ok, content} ->
        lines = content |> Model.sanitize() |> String.split("
") |> Enum.take(2000)
        %{state | files: %{state.files | preview: {path, lines}}}

      {:error, reason} ->
        %{state | files: %{state.files | error: to_message(reason)}}
    end
  end

  # Paths in the panel are mount-relative; the mount is carried alongside so a
  # `team:` mount browses exactly like the session's own.
  defp mount_of(path) do
    case String.split(path, ":", parts: 2) do
      [mount, _rest] -> mount <> ":/"
      _ -> "session:/"
    end
  end

  defp parent(path) do
    [mount_name | rest] =
      case String.split(path, ":", parts: 2) do
        [mount, rest] -> [mount, rest]
        [only] -> ["session", only]
      end

    parent =
      rest
      |> List.first()
      |> to_string()
      |> String.trim_leading("/")
      |> String.trim_trailing("/")
      |> Path.dirname()

    case parent do
      "." -> mount_name <> ":/"
      "/" -> mount_name <> ":/"
      dir -> mount_name <> ":/" <> dir
    end
  end

  ## Settings page

  # What the settings are is the daemon's to say (#57); the config struct is read too, for
  # the models it detects, and for the values when the daemon is too old to say them.
  defp open_settings(state) do
    %{
      state
      | focus: :settings,
        cmd_text: "",
        cmd_pos: 0,
        settings:
          Map.merge(read_settings(state.session_id), %{
            scope: nil,
            cursor: 0,
            editing: nil,
            scroll: 0,
            status: nil,
            picker: nil
          })
    }
  end

  defp read_settings(sid) do
    {_workspace, config} = Client.context(sid)

    view =
      case Client.settings(sid) do
        {:ok, answer} -> Settings.view(answer)
        {:error, _reason} -> Settings.view(%{})
      end

    %{view: view, config: config}
  end

  # The cursor, a value being typed and the scope picked stay where they are.
  defp refresh_settings(%{settings: s} = state),
    do: %{state | settings: Map.merge(s, read_settings(state.session_id))}

  # The person's theme, and whether what waits on them blinks: `ui.theme` and `ui.blink`,
  # which the daemon keeps for this client and the desktop app alike (#228, root Decision
  # 761). Read as the TUI starts and whenever the daemon says a `ui` key changed. A daemon
  # that does not answer, or answers no keys, leaves them as they were.
  defp read_appearance(state) do
    case Client.settings(state.session_id) do
      {:ok, answer} -> appearance(state, Settings.view(answer))
      {:error, _reason} -> state
    end
  end

  # A pod's answer is the session's there, not this machine's: the theme stays the person's.
  defp appearance(state, %{pod?: true}), do: state

  defp appearance(state, %{served?: true} = view) do
    value = Settings.value(view, nil, "ui.theme")
    theme = Theme.blinking(state.theme, Settings.value(view, nil, "ui.blink"))

    # The level transcripts are drawn at, from the config ladder (TUI Decision 161); a
    # value this client does not know is the default. `/detail` outranks it per session.
    state = %{
      state
      | detail: Model.detail(Settings.value(view, nil, "transcript.detail")) || :quiet
    }

    case Theme.choose(theme, value) do
      {:ok, theme} -> %{state | theme: theme}
      {:unknown, theme} -> unknown_theme(%{state | theme: theme}, value)
    end
  end

  defp appearance(state, _old_daemon), do: state

  # Said once for each value, not at every frame or every change of another key.
  defp unknown_theme(%{theme_warned: value} = state, value), do: state

  defp unknown_theme(state, value) do
    known = Enum.map_join(Theme.names(), ", ", &Atom.to_string/1)

    %{state | theme_warned: value}
    |> notice("theme #{inspect(value)} is not one this troupe has (#{known}): drawing afterglow")
  end

  # `/models` is `/settings` opened on the default model, with its menu up.
  defp open_models(state) do
    state = open_settings(state)
    cursor = Enum.find_index(Settings.fields(), &(&1.key == "models.default")) || 0
    open_picker(put_settings(state, cursor: cursor))
  end

  # The cursor starts on the value in use. A model may be one no config mentions, so its
  # menu ends in "type one instead"; a theme is one of the menu's or none.
  defp open_picker(%{settings: s} = state) do
    field = Enum.at(Settings.fields(), s.cursor)
    current = Settings.value(s.view, s.config, field.key)

    case Settings.choices(field, s.config, current) do
      [] ->
        put_settings(state, editing: shown(s, field.key), status: nil)

      choices ->
        cursor = Enum.find_index(choices, &(&1.value == current)) || 0
        picker = %{choices: choices, cursor: cursor, typed?: field.type == :model}
        put_settings(state, picker: picker, status: nil)
    end
  end

  defp shown(s, key), do: Settings.format(s.view, s.config, key)

  # The last row the cursor may sit on: "type one instead", past the choices, when there is one.
  defp picker_last(%{choices: choices, typed?: true}), do: length(choices)
  defp picker_last(%{choices: choices}), do: length(choices) - 1

  defp settings_key(%Key{code: "esc"}, %{settings: %{picker: p}} = state) when p != nil,
    do: put_settings(state, picker: nil)

  defp settings_key(%Key{code: code}, %{settings: %{picker: p}} = state)
       when p != nil and code in ["up", "k"],
       do: put_settings(state, picker: %{p | cursor: max(p.cursor - 1, 0)})

  defp settings_key(%Key{code: code}, %{settings: %{picker: p}} = state)
       when p != nil and code in ["down", "j"],
       do: put_settings(state, picker: %{p | cursor: min(p.cursor + 1, picker_last(p))})

  # The entry past the last choice is "type one instead", for a model no config mentions.
  defp settings_key(%Key{code: "enter"}, %{settings: %{picker: p} = s} = state) when p != nil do
    field = Enum.at(Settings.fields(), s.cursor)

    case Enum.at(p.choices, p.cursor) do
      nil ->
        put_settings(state, picker: nil, editing: shown(s, field.key))

      choice ->
        state |> put_settings(picker: nil) |> apply_setting(field.key, choice.value)
    end
  end

  defp settings_key(%Key{code: "esc"}, %{settings: %{editing: nil}} = state),
    do: %{state | focus: :command, settings: nil}

  defp settings_key(%Key{code: "esc"}, state), do: put_settings(state, editing: nil, status: nil)

  defp settings_key(%Key{code: "enter"}, %{settings: %{editing: text}} = state)
       when is_binary(text),
       do: commit_setting(state, text)

  defp settings_key(%Key{code: "backspace"}, %{settings: %{editing: text}} = state)
       when is_binary(text),
       do: put_settings(state, editing: String.slice(text, 0..-2//1))

  defp settings_key(%Key{code: code, modifiers: mods}, %{settings: %{editing: text}} = state)
       when is_binary(text) and mods in [[], ["shift"]] do
    if String.length(code) == 1, do: put_settings(state, editing: text <> code), else: state
  end

  defp settings_key(%Key{code: code}, %{settings: s} = state) when code in ["up", "k"],
    do: put_settings(state, cursor: max(s.cursor - 1, 0), scroll: 0, status: nil, picker: nil)

  defp settings_key(%Key{code: code}, %{settings: s} = state) when code in ["down", "j"],
    do:
      put_settings(state,
        cursor: min(s.cursor + 1, length(Settings.fields()) - 1),
        scroll: 0,
        status: nil,
        picker: nil
      )

  defp settings_key(%Key{code: "page_up"}, %{settings: s} = state),
    do: put_settings(state, scroll: max(s.scroll - 5, 0))

  defp settings_key(%Key{code: "page_down"}, %{settings: s} = state),
    do: put_settings(state, scroll: s.scroll + 5)

  # A key the organisation enforces is not edited, nor moved to another file: the page says
  # whose it is instead (root Decision 869).
  # A session on a worker pod's are its profile's, the platform's, its terms' and its
  # repository's, shown and not written from here.
  defp settings_key(%Key{code: code}, %{settings: s} = state) when code in ["s", "enter", " "] do
    field = Enum.at(Settings.fields(), s.cursor)

    cond do
      s.view[:pod?] ->
        put_settings(state, status: Settings.pod_line())

      Settings.enforced(s.view, field.key) ->
        put_settings(state, status: Settings.enforced_line(s.view, field.key))

      true ->
        settings_change(code, field, state)
    end
  end

  defp settings_key(_key, state), do: state

  # `s` moves where a change goes: through the scopes the daemon says the setting may be
  # written to here, from the one it goes to now.
  defp settings_change("s", field, %{settings: s} = state) do
    scope = Settings.next_scope(s.view, field.key, s.scope)
    put_settings(state, scope: scope, status: "a change goes to #{scope_file(s.view, scope)}")
  end

  defp settings_change(_enter_or_space, field, %{settings: s} = state) do
    case field.type do
      :bool -> apply_setting(state, field.key, Settings.value(s.view, s.config, field.key) != true)
      type when type in [:model, :theme, :detail, :provider] -> open_picker(state)
      _ -> put_settings(state, editing: shown(s, field.key), status: nil)
    end
  end

  defp commit_setting(%{settings: s} = state, text) do
    field = Enum.at(Settings.fields(), s.cursor)

    case Settings.parse(field, text) do
      {:ok, value} -> apply_setting(state, field.key, value)
      {:error, msg} -> put_settings(state, status: msg)
    end
  end

  # Written into the scope `Settings.target/3` names, which the help beside the setting
  # said before Enter was pressed; the status says where it went, and what still wins
  # over it there when something does.
  defp apply_setting(%{settings: s} = state, key, value) do
    sid = state.session_id
    scope = Settings.target(s.view, key, s.scope)

    state =
      case Client.put_setting(sid, key, value, scope) do
        {:ok, answer} ->
          {_workspace, config} = Client.context(sid)
          view = Settings.view(answer)
          path = get_in(answer, ["written", "path"])

          # A theme picked here is drawn at once, before the daemon's `config.changed`.
          state
          |> appearance(view)
          |> put_settings(
            view: view,
            config: config,
            editing: nil,
            status:
              "#{key} = #{Settings.format(view, config, key)} · saved to #{path}" <>
                wins(view, key, scope)
          )

        {:error, msg} ->
          state |> refresh_settings() |> put_settings(editing: nil, status: to_message(msg))
      end

    %{state | model: %{state.model | watch: Client.watch_status(sid)}}
  end

  # A value written below one that beats it: the project's file over the user's, or a
  # `TROUPE_*` variable over both.
  defp wins(view, key, scope) do
    case Settings.layer(view, key) do
      layer when layer in [nil, "default", scope] -> ""
      layer -> " · #{layer} sets it too, and wins here"
    end
  end

  defp scope_file(view, scope), do: "#{scope} (#{Map.get(view.files, scope, "its file")})"

  defp put_settings(state, changes),
    do: %{state | settings: Enum.into(changes, state.settings)}

  # Paste into an open settings-edit field; if nothing is being edited, ignore it so
  # an accidental paste doesn't clobber the page.
  defp paste_into_settings(%{settings: %{editing: text}} = state, content) when is_binary(text),
    do: put_settings(state, editing: text <> content)

  defp paste_into_settings(state, _content), do: state

  # What the screen holds about watch is what the next `/watch` toggles and the status line
  # shows, so it is read back once the daemon has answered, either way: left as it was, a
  # second `/watch` turned watch on again rather than off.
  defp watch_toggled(state, {_said, text}) do
    watch = Client.watch_status(state.session_id)
    notice(%{state | model: %{state.model | watch: watch}}, to_message(text))
  end

  defp toggle_watch(sid, true) do
    case Client.watch(sid, false) do
      {:error, reason} -> {:error, reason}
      _ -> {:notice, "watch mode off"}
    end
  end

  defp toggle_watch(sid, false) do
    case Client.watch(sid, true) do
      {:ok, backend} -> {:notice, "watch mode on (#{backend})"}
      :ok -> {:notice, "watch mode on"}
      {:error, reason} -> {:error, reason}
    end
  end

  defp with_target(nil, _fun), do: {:error, "no window given; activate one or pass its number"}
  defp with_target(path, fun), do: fun.(path)

  @doc """
  Resolves a window argument: the number on its tile (`/cancel 3`) or its path
  (`/cancel code-3`). Numbers are what the strip and the digit keys already show,
  and no agent path is a bare number, so there is nothing to disambiguate.
  """
  @spec resolve_window(map(), String.t()) :: String.t()
  def resolve_window(state, arg) do
    with {n, ""} <- Integer.parse(arg),
         w when w != nil <- Enum.at(Model.windows(state.model), n - 1) do
      w.path
    else
      _ -> arg
    end
  end

  ## Window keys

  # A step of the delegation gate (TUI Decision 157) is left with Esc, the draft kept: the
  # parts edited and the agent switched to stay until the gate is answered.
  defp window_key(%Key{code: "esc"}, _path, %{gate: %{step: step} = draft} = state)
       when step != nil,
       do: clear_input(Map.put(state, :gate, %{draft | step: nil}))

  # Always allow's question where is left with Esc: the approval waits
  # with its answers as before.
  defp window_key(%Key{code: "esc"}, _path, %{always: call_id} = state) when is_binary(call_id),
    do: %{state | always: nil}

  # The offer to wake a session past what its agent cannot read is let go of with Esc.
  defp window_key(%Key{code: "esc"}, path, %{repair: {path, _text}} = state),
    do: %{state | repair: nil}

  # Esc clears a selection before it leaves the window, so a mis-drag can be
  # cancelled without losing the pane.
  defp window_key(%Key{code: "esc"}, _path, %{selection: %{}} = state),
    do: %{state | selection: nil}

  defp window_key(%Key{code: "esc"}, _path, state),
    do: %{put_win(state, "") | focus: :command, win_armed: nil}

  # Ctrl-Y copies: the selection when the mouse made one, and otherwise the whole
  # transcript (same as `/copy`) — with mouse reporting on the terminal's own
  # selection is gone, and the interesting rows have usually scrolled off. It has
  # to come before the `y`/`n`/`a` approval clause, which matches any modifier.
  defp window_key(%Key{code: "y", modifiers: ["ctrl"]}, _path, state), do: copy_pane(state)

  # The next level for this screen, with words in the box or without.
  defp window_key(%Key{code: "t", modifiers: ["ctrl"]}, _path, state),
    do: draw_at(state, Model.next_detail(View.detail(state)))

  # Scrolling: PgUp/PgDn, Home and End always; ↑/↓ while nothing is typed; End (or
  # reaching the bottom) follows the tail again.
  # PgUp or Home with the view already at the top asks for the history above it, where the
  # session was opened from a checkpoint.
  defp window_key(%Key{code: "page_up"}, _path, state),
    do: state |> earlier_at_top() |> page_by(-1)

  defp window_key(%Key{code: "page_down"}, _path, state), do: page_by(state, 1)

  defp window_key(%Key{code: "home"}, _path, %{win_text: ""} = state),
    do: state |> earlier_at_top() |> scroll_to(0)

  defp window_key(%Key{code: "end"}, _path, %{win_text: ""} = state), do: follow(state)
  defp window_key(%Key{code: "up"}, _path, %{win_text: ""} = state), do: scroll_by(state, -1)
  defp window_key(%Key{code: "down"}, _path, %{win_text: ""} = state), do: scroll_by(state, 1)

  # ←/→ cycle through the branch's agents (root first), so a subagent's transcript can be read.
  defp window_key(%Key{code: code}, path, %{win_text: ""} = state) when code in ["left", "right"],
    do: cycle_agent(state, path, if(code == "right", do: 1, else: -1))

  # Tab with nothing typed chooses the agent the window runs, from the primary agents with
  # what each may do, rather than stepping blind to the next name. While several questions
  # wait it moves between them, and Shift-Tab back.
  defp window_key(%Key{code: code} = key, path, %{win_text: ""} = state)
       when code in ["tab", "back_tab"] do
    case batch(state, path) do
      nil when code == "tab" -> open_switcher(state, path)
      nil -> editing_key(key, state)
      item -> move_question(state, item, if(code == "tab", do: 1, else: -1))
    end
  end

  defp window_key(%Key{code: "tab"}, _path, state),
    do: put_win(state, complete_file(state.win_text, state.model.workspace))

  # While the gate waits for words, a part of the brief or a word back, every key types:
  # the letters that answer the gate are text then (TUI Decision 157).
  defp window_key(%Key{code: code, modifiers: mods}, _path, %{gate: %{step: step}} = state)
       when (step == :deny or is_tuple(step)) and mods in [[], ["shift"]] and byte_size(code) == 1,
       do: put_win(state, Input.insert(win_input(state), code))

  # A delegation at the gate: `e` edits the brief and `s` sends it to another subagent;
  # anywhere else `e` expands output and `s` is a letter.
  defp window_key(%Key{code: code, modifiers: []}, path, %{win_text: ""} = state)
       when code in ["e", "s"] do
    w = Map.fetch!(state.model.windows, path)

    case answerable(w, state.pane.agent || path) do
      %{delegation: %{}} = item -> gate_key(state, item, code)
      _ when code == "e" -> toggle_turn(state)
      _ -> put_win(state, code)
    end
  end

  # A digit picks the part to edit, or the subagent to switch to, while the gate asks which.
  defp window_key(
         %Key{code: <<d>>, modifiers: []},
         path,
         %{win_text: "", gate: %{step: step}} = state
       )
       when d in ?1..?9 and step in [:edit, :switch],
       do: gate_pick(state, path, d - ?0)

  # Always allow: `w` on a call's approval asks where its rule goes, and
  # `w` again writes it for this workspace, `g` for every session on this computer. Where
  # the server does not name it (a pod, whose rules are its profile's) the box offers no
  # `w`, and one pressed anyway is asked of the server, whose refusal is shown in its words.
  defp window_key(%Key{code: code, modifiers: []}, path, %{win_text: "", always: call_id} = state)
       when is_binary(call_id) and code in ["w", "g"] do
    w = Map.fetch!(state.model.windows, path)

    case answerable(w, state.pane.agent || path) do
      %{call_id: ^call_id} = item ->
        always_allow(%{state | always: nil}, item, @always_scopes[code])

      _gone ->
        %{state | always: nil}
    end
  end

  # Offered when a message could not wake the session: its agent cannot start from the
  # log. `w` wakes it past each event it cannot read, which the log keeps and says it
  # skipped, and sends the message that could not wake it.
  defp window_key(
         %Key{code: "w", modifiers: []},
         path,
         %{win_text: "", repair: {path, text}} = state
       ) do
    state = %{state | repair: nil}

    case Client.repair(state.session_id) do
      {:ok, skipped} ->
        state = notice(state, woken(skipped))
        Client.send_input(state.session_id, path, text)
        follow(state)

      {:error, reason} ->
        notice(state, "Not woken: #{to_message(reason)}")
    end
  end

  defp window_key(%Key{code: "w", modifiers: []}, path, %{win_text: ""} = state) do
    w = Map.fetch!(state.model.windows, path)

    case answerable(w, state.pane.agent || path) do
      nil ->
        put_win(state, "w")

      %{delegation: %{}} ->
        put_win(state, "w")

      %{publication: %{}} ->
        put_win(state, "w")

      %{save: %{"asks" => asks}} = item ->
        if "write_file" in asks,
          do: put_win(state, "w"),
          else: allow_always(state, item)

      item ->
        allow_always(state, item)
    end
  end

  defp window_key(%Key{code: code, modifiers: []}, path, %{win_text: ""} = state)
       when code in ["y", "n", "a"] do
    w = Map.fetch!(state.model.windows, path)
    once_only? = Model.relayed?(state.model)

    case answerable(w, state.pane.agent || path) do
      nil ->
        put_win(state, code)

      # Through the plane an approval is answered once, as the laptop holds it: allowing
      # for the rest of the session is its own person's, so `a` is not sent from here.
      _item when code == "a" and once_only? ->
        notice(state, @once_only)

      %{delegation: %{}} = item ->
        gate_key(state, item, code)

      %{publication: %{}} = item ->
        publish_key(state, item, code)

      %{call_id: call_id} ->
        decision = %{"y" => :allow, "n" => :deny, "a" => :allow_session}[code]

        case Client.approve(state.session_id, call_id, decision) do
          :ok -> follow(state)
          {:error, reason} -> notice(follow(state), approval_error(reason))
        end
    end
  end

  # `x` and `d` take a branch away, and the window they act in is also where the
  # user types: a reply that begins with either letter used to cancel or dismiss
  # on the first keystroke. So the first press is typed text *and* an arming, and
  # only an immediate second press of the same key acts (Decision 83). The armed
  # clauses come first: after the first press the box holds the letter, so the
  # `win_text: ""` clauses below no longer match.
  defp window_key(%Key{code: "x", modifiers: []}, path, %{win_armed: {armed, "x"}} = state)
       when armed == path do
    case Client.cancel_branch(state.session_id, path) do
      :ok -> to_command_line(state)
      {:error, msg} -> notice(clear_input(state), to_message(msg))
    end
  end

  defp window_key(%Key{code: "d", modifiers: []}, path, %{win_armed: {armed, "d"}} = state)
       when armed == path do
    case Client.dismiss(state.session_id, path) do
      :ok -> to_command_line(state)
      {:error, msg} -> notice(clear_input(state), to_message(msg))
    end
  end

  defp window_key(%Key{code: code, modifiers: []}, path, %{win_text: ""} = state)
       when code in ["x", "d"],
       do: %{put_win(state, code) | win_armed: {path, code}}

  defp window_key(%Key{code: "e"}, _path, %{win_text: ""} = state), do: toggle_turn(state)

  # A digit picks an offered option: with a single-choice question it is the
  # answer, with `multiple` it toggles a tick that Enter later sends. Only while
  # such a question is on screen — otherwise digits are ordinary typed text. The
  # budget question is one such (Decision 120).
  defp window_key(%Key{code: <<d>>}, path, %{win_text: ""} = state) when d in ?1..?9 do
    w = Map.fetch!(state.model.windows, path)
    viewed = state.pane.agent || path

    # An agent's publication on screen takes the digit first: whom it is for.
    case {answerable(w, viewed), pending_of(w, viewed, [:question, :budget])} do
      {%{publication: %{}} = item, _question} ->
        publish_pick(state, item, d - ?1)

      {_approval, %{questions: parts} = q} ->
        case QuestionDraft.digit(QuestionDraft.for_call(state.answer, q), parts, d - ?0) do
          {:ok, draft} -> %{state | answer: draft}
          :none -> put_win(state, <<d>>)
        end

      {_approval, %{options: options} = q} when options != [] ->
        case Enum.at(options, d - ?1) do
          nil -> state
          %{label: label} -> choose(state, q, label)
        end

      _ ->
        put_win(state, <<d>>)
    end
  end

  # A newline in the input box: any modifier on Enter, and Ctrl-J. Multiline
  # (typed or pasted) input folds to a `<pasted N lines>` marker in the title.
  defp window_key(%Key{code: "enter", modifiers: mods}, _path, state) when mods != [],
    do: put_win(state, Input.insert(win_input(state), "\n"))

  defp window_key(%Key{code: "j", modifiers: ["ctrl"]}, _path, state),
    do: put_win(state, Input.insert(win_input(state), "\n"))

  # Enter keeps a part as edited, or sends the denial with its word back.
  defp window_key(%Key{code: "enter"}, path, %{gate: %{step: step}} = state)
       when step == :deny or is_tuple(step),
       do: gate_enter(state, path)

  # Enter with nothing typed: several questions waiting move on, or are sent from the Send
  # row; an agent's publication on screen comes first.
  defp window_key(%Key{code: "enter"} = key, path, %{win_text: ""} = state) do
    w = Map.fetch!(state.model.windows, path)

    case {answerable(w, state.pane.agent || path), batch(state, path)} do
      {%{publication: %{}}, _item} -> window_enter(key, path, state)
      {_approval, nil} -> window_enter(key, path, state)
      {_approval, item} -> batch_enter(state, item)
    end
  end

  # A line in a window's box that names a command runs it, on this window where it takes
  # one, as the command line would; one that does not is said to
  # the window's agent, `/usr/bin is missing` included.
  defp window_key(%Key{code: "enter"}, _path, %{win_text: "/" <> line = text} = state)
       when line != "" do
    if window_command?(state, line),
      do: run_command(clear_input(state), String.trim(text)),
      else: window_line(state, text)
  end

  defp window_key(%Key{code: "enter"}, _path, %{win_text: text} = state) when text != "",
    do: window_line(state, text)

  defp window_key(%Key{code: "backspace"}, path, %{win_text: "", attached: attached} = state)
       when is_map_key(attached, path),
       do: %{state | attached: Map.delete(attached, path)}

  defp window_key(%Key{code: code, modifiers: mods} = key, _path, state)
       when mods in [[], ["shift"]] do
    if String.length(code) == 1,
      do: put_win(state, Input.insert(win_input(state), code)),
      else: editing_key(key, state)
  end

  defp window_key(key, _path, state), do: editing_key(key, state)

  # Enter with nothing typed sends the ticked options of a multiple-choice question. With
  # none ticked there is nothing to send, so it falls through.
  defp window_enter(_key, path, %{answer: %{} = answer} = state) do
    w = Map.fetch!(state.model.windows, path)

    case pending_of(w, state.pane.agent || path, [:question]) do
      %{call_id: id} when id == answer.call_id and answer.selected != [] ->
        send_answer(state, id, Client.answer_text(answer.selected))

      _ ->
        state
    end
  end

  # An attached artifact goes with nothing typed too, and Backspace in the empty box takes
  # it off the message.
  # Enter with nothing typed publishes an agent's publication as its menu has it, as `y`
  # does; else it sends what is attached to the window's next message, or is the box's.
  defp window_enter(key, path, state) do
    w = Map.fetch!(state.model.windows, path)

    case answerable(w, state.pane.agent || path) do
      %{publication: %{}} = item -> publish_key(state, item, "y")
      _other -> empty_enter(key, path, state)
    end
  end

  # The question on screen that is several asked at once, or `nil`.
  defp batch(state, path) do
    w = Map.fetch!(state.model.windows, path)

    case pending_of(w, state.pane.agent || path, [:question, :budget]) do
      %{questions: [_ | _]} = item -> item
      _ -> nil
    end
  end

  defp move_question(state, item, step) do
    draft = QuestionDraft.for_call(state.answer, item)
    %{state | answer: QuestionDraft.move(draft, item.questions, step)}
  end

  # Enter with an empty box in several questions: on to the next, keeping what is there, and
  # from the Send row the answers go, unless a required one is still blank.
  defp batch_enter(state, %{questions: parts} = item) do
    draft = QuestionDraft.for_call(state.answer, item)

    case draft.at do
      :send ->
        case QuestionDraft.missing(draft, parts) do
          [] -> send_batch(state, item.call_id, QuestionDraft.values(draft, parts))
          [first | _] -> %{state | answer: %{draft | at: first}}
        end

      at ->
        case QuestionDraft.enter(draft, parts) do
          {:ok, draft} -> %{state | answer: draft}
          :required -> notice(state, "question #{at + 1} needs an answer")
        end
    end
  end

  # A refused batch keeps what was picked and typed.
  defp send_batch(state, call_id, answers) do
    case Client.answer(state.session_id, call_id, answers) do
      :ok -> follow(%{state | answer: nil})
      {:error, reason} -> notice(follow(state), approval_error(reason))
    end
  end

  # Typed words and Enter in several questions: kept for the one the keys are on.
  defp batch_words(state, %{questions: parts} = item, text) do
    draft = QuestionDraft.for_call(state.answer, item)

    if draft.at == :send,
      do: notice(state, "Send takes no words: pick a question's number first"),
      else: follow(%{put_win(state, "") | answer: QuestionDraft.words(draft, parts, text)})
  end

  defp empty_enter(_key, path, %{attached: attached} = state) when is_map_key(attached, path),
    do: window_line(state, "")

  defp empty_enter(key, _path, state), do: editing_key(key, state)

  # `/todo` edits this window's own task list, which no table lists: it is the window's.
  defp window_command?(state, line) do
    {name, _args} = split_first(line)
    name = canonical(state, name)
    name != "todo" and (name in @builtins or defined?(state, name) or name in state.agents)
  end

  defp window_line(%{focus: {:window, path}} = state, text) do
    sid = state.session_id
    w = Map.fetch!(state.model.windows, path)

    cond do
      String.starts_with?(text, "/todo cancel ") ->
        Client.edit_todo(sid, path, {:cancel, todo_id(w, text)})

      String.starts_with?(text, "/todo complete ") ->
        Client.edit_todo(sid, path, {:complete, todo_id(w, text)})

      String.starts_with?(text, "/todo add ") ->
        Client.edit_todo(sid, path, {:add, String.trim_leading(text, "/todo add ")})

      item = text != "" && batch(state, path) ->
        {:batch, item}

      question = text != "" && pending_of(w, state.pane.agent || path, [:question, :budget]) ->
        Client.answer(sid, question.call_id, text)

      # An agent that takes no more input would drop the message: it stays in the box, and
      # the line under the screen says why.
      stopped = Model.stopped(state.model, path) ->
        {:stopped, stopped}

      Map.has_key?(state.attached, path) ->
        :attached

      true ->
        Client.send_input(sid, path, text)
    end
    |> case do
      {:stopped, sentence} ->
        notice(state, sentence)

      # Its agent cannot start from the log, and the transcript already says what it
      # raised: the line says only that, and the offer, first, so a narrow screen keeps
      # it. The message is kept, and sent once the session is awake.
      {:error, {:repairable, _raised}} ->
        state = %{put_win(state, "") | repair: {path, text}}
        notice(state, "Wake it anyway? [w] Its agent cannot start from this session's log")

      :attached ->
        send_attached(state, path, text)

      {:batch, item} ->
        batch_words(state, item, text)

      # Any Enter that reaches here either answered the question or replaced it
      # with fresh input, so a half-built selection is stale either way. Several
      # questions still waiting (a task edited meanwhile) keep what was filled in.
      _sent ->
        follow(%{put_win(state, "") | answer: if(batch(state, path), do: state.answer)})
    end
  end

  # The message with its artifact: the session's server fetches the
  # files from the plane first, and the message says where each landed, in `/upload`'s
  # words, as the desktop app's does. A refusal keeps the text and the attachment, and
  # says why in the server's words.
  defp send_attached(state, path, text) do
    sid = state.session_id
    att = Map.fetch!(state.attached, path)

    case Client.attach_artifact(sid, att.id, att.version) do
      {:ok, answer} ->
        landed =
          for %{"path" => at} <- List.wrap(answer["files"]),
              do:
                "uploaded #{at} to #{if String.contains?(at, ":/"), do: at, else: "session:/" <> at}"

        Client.send_input(sid, path, attached_message(text, landed))
        follow(%{put_win(state, "") | answer: nil, attached: Map.delete(state.attached, path)})

      {:error, reason} ->
        notice(state, "“#{att.title}” not attached: #{to_message(reason)}")
    end
  end

  defp attached_message(text, []), do: text

  defp attached_message(text, landed) do
    case String.trim_trailing(text) do
      "" -> Enum.join(landed, "\n")
      said -> said <> "\n\n" <> Enum.join(landed, "\n")
    end
  end

  # y/n/a answers approvals — a delegated subagent raises them too, and its pending
  # item lives in the branch's window like the root's. When more than one is
  # outstanding the agent whose pane is open wins, so the keys answer the request the
  # reader is looking at rather than the oldest one. The budget question is answered
  # by digit or by typing, never by one of these letters (Decision 120): an amount typed
  # in a person's own words — `no limit` — must not stop the session on its first key.
  defp answerable(w, viewed), do: pending_of(w, viewed, [:approval])

  # The delegation gate's keys (root Decision 850, TUI Decision 157): `y` runs it and `a`
  # runs it and lets that agent run unasked for the session, either with the draft's edits
  # and switch; `n` asks for a word back; `e` asks which part to edit; `s` which agent.
  defp gate_key(state, item, code) do
    draft = Model.gate_draft(Map.get(state, :gate), item)

    case code do
      "y" -> answer_gate(state, item, draft, :allow, Model.gate_answer(draft, item))
      "a" -> answer_gate(state, item, draft, :allow_session, Model.gate_answer(draft, item))
      "n" -> state |> Map.put(:gate, %{draft | step: :deny}) |> clear_input()
      "e" -> Map.put(state, :gate, %{draft | step: :edit})
      "s" -> Map.put(state, :gate, %{draft | step: :switch})
    end
  end

  defp answer_gate(state, item, draft, decision, answer) do
    case Client.approve(state.session_id, item.call_id, decision, answer) do
      :ok ->
        state |> Map.put(:gate, nil) |> clear_input() |> follow()

      {:error, reason} ->
        state |> Map.put(:gate, %{draft | step: nil}) |> follow() |> notice(approval_error(reason))
    end
  end

  # An agent's publication: `y` (or Enter) publishes a new one read by whom the menu has
  # ticked, the teams the plane named to start, and a new version read by whoever reads it
  # now, asking nothing; `a` the same and unasked for the session, which a new one whose
  # agent named no visibility is not given, since the harness allows that once; `n` denies it.
  defp publish_key(state, item, code) do
    draft = Model.publish_draft(Map.get(state, :gate), item, Map.get(state, :audience))
    once? = item.publication["id"] == nil and item.publication["visibility"] == nil

    case code do
      "n" ->
        answer_gate(state, item, draft, :deny, %{})

      "a" when once? ->
        notice(
          state,
          "an agent that named nobody is answered once: y publishes it as the menu has it"
        )

      "a" ->
        answer_gate(state, item, draft, :allow_session, Model.publish_answer(draft))

      _yes ->
        answer_gate(state, item, draft, :allow, Model.publish_answer(draft))
    end
  end

  # A digit ticks or unticks a choice of the menu: a team, the organisation, the one team's ownership.
  defp publish_pick(state, item, n) do
    draft = Model.publish_draft(Map.get(state, :gate), item, Map.get(state, :audience))
    Map.put(state, :gate, Model.publish_toggle(draft, n))
  end

  # A part to edit goes into the box as it stands, to be changed in place; an agent to
  # switch to is taken at once, and the gate shows it.
  defp gate_pick(state, path, n) do
    w = Map.fetch!(state.model.windows, path)

    with %{delegation: delegation} = item <- answerable(w, state.pane.agent || path),
         draft = Model.gate_draft(Map.get(state, :gate), item),
         {:ok, state} <- gate_choice(state, item, delegation, draft, n) do
      state
    else
      _ -> state
    end
  end

  defp gate_choice(state, item, _delegation, %{step: :edit} = draft, n) do
    case Enum.at(Model.gate_parts(), n - 1) do
      {part, _label} ->
        state = Map.put(state, :gate, %{draft | step: {:edit, part}})
        {:ok, put_win(state, Model.gate_part(draft, item, part))}

      nil ->
        :none
    end
  end

  defp gate_choice(state, _item, delegation, %{step: :switch} = draft, n) do
    case Enum.at(delegation["agents"] || [], n - 1) do
      %{"name" => name} -> {:ok, Map.put(state, :gate, %{draft | agent: name, step: nil})}
      _ -> :none
    end
  end

  defp gate_choice(_state, _item, _delegation, _draft, _n), do: :none

  defp gate_enter(%{gate: draft} = state, path) do
    w = Map.fetch!(state.model.windows, path)

    case answerable(w, state.pane.agent || path) do
      %{delegation: %{}, call_id: id} = item when id == draft.call_id ->
        case draft.step do
          :deny -> answer_gate(state, item, draft, :deny, word_back(state.win_text))
          {:edit, part} -> keep_part(state, item, draft, part)
        end

      _ ->
        state |> Map.put(:gate, nil) |> clear_input()
    end
  end

  defp word_back(text) do
    case String.trim(text) do
      "" -> %{}
      word -> %{"reason" => word}
    end
  end

  # A part kept as typed: the shape still holds, so an empty one is refused here, as the
  # daemon would refuse it, and the edit stays open. One typed back as it was is no edit.
  defp keep_part(state, item, draft, part) do
    text = String.trim(state.win_text)

    edits =
      if text == get_in(item.delegation, ["brief", part]),
        do: Map.delete(draft.edits, part),
        else: Map.put(draft.edits, part, text)

    if text == "" do
      notice(state, "a part of the brief cannot be empty: write none where it has nothing")
    else
      state |> Map.put(:gate, %{draft | edits: edits, step: nil}) |> clear_input()
    end
  end

  # A single-choice question is answered by the digit itself; a multiple-choice
  # one accumulates ticks until Enter, and re-pressing a digit unticks it.
  defp choose(state, %{multiple: false, call_id: id}, label),
    do: send_answer(state, id, label)

  defp choose(state, %{call_id: id}, label) do
    selected =
      case state.answer do
        %{call_id: ^id, selected: selected} ->
          if label in selected, do: List.delete(selected, label), else: selected ++ [label]

        _ ->
          [label]
      end

    %{state | answer: %{call_id: id, selected: selected}}
  end

  defp send_answer(state, call_id, text) do
    state = %{state | answer: nil}

    case Client.answer(state.session_id, call_id, text) do
      :ok -> follow(state)
      {:error, reason} -> notice(follow(state), approval_error(reason))
    end
  end

  # A question the session's start asks (onboarding, then the brief: TUI Decision 154) is
  # the first thing on a new session's screen, before anything is typed or a window is
  # opened, so its keys answer it from the command line as from its window, and Enter is
  # its default, while nothing is typed. `path` is the window focused, `nil` for the
  # command line, which answers whichever window asks.
  defp local_answer(%Key{code: code, modifiers: mods}, state, path) when mods in [[], ["shift"]] do
    with true <- typed(state, path) == "",
         {window, question} <- asked(state, path),
         key when is_binary(key) <- local_key(code, question) do
      case Client.answer_local(state.session_id, question.call_id, key) do
        :ok -> {:answered, if(path, do: follow(state), else: state)}
        {:error, reason} -> {:answered, notice(state, "#{window}: " <> to_message(reason))}
      end
    else
      _ -> :pass
    end
  end

  defp local_answer(_key, _state, _path), do: :pass

  defp typed(state, nil), do: state.cmd_text
  defp typed(state, _path), do: state.win_text

  # Whichever window asks it, the session's own among them, which command mode does not
  # list (TUI Decision 155).
  defp asked(state, nil), do: Model.asking(state.model)

  defp asked(state, path) do
    case Model.local_question(Map.fetch!(state.model.windows, path)) do
      nil -> nil
      q -> {path, q}
    end
  end

  defp local_key("enter", question), do: question.default

  defp local_key(code, question) do
    key = String.downcase(code)
    if key in question.keys, do: key
  end

  defp pending_of(w, viewed, kinds) do
    pending = Enum.filter(w.pending, &(&1.kind in kinds))
    Enum.find(pending, &(&1.agent_path == viewed)) || List.first(pending)
  end

  ## Helpers

  defp activate(state, path, agent \\ nil) do
    model = Model.seen(state.model, path)
    agent = if agent == path, do: nil, else: agent

    %{
      state
      | focus: {:window, path},
        win_text: "",
        win_pos: 0,
        win_armed: nil,
        model: model,
        pane: fresh_pane(agent),
        selection: nil
    }
    |> Map.put(:gate, nil)
  end

  defp fresh_pane(agent \\ nil),
    do: %{agent: agent, scroll: :follow, seen_entries: 0, open: MapSet.new()}

  ## Pane scrolling

  # The view sits at its top and the window's session has history this screen has not
  # folded: the page is asked for off the screen's process, of the branch's own session
  # for a branch's window, and the title says so until it lands. One on its way asks
  # nothing more.
  defp earlier_at_top(%{focus: {:window, path}} = state) do
    with %{more: true, loading: false, before: before, session_id: of} <-
           Model.earlier(state.model, path),
         %{offset: 0} <- View.pane_geometry(state) do
      server = self()
      sid = state.session_id

      {:ok, _task} =
        Task.start(fn ->
          send(server, {:earlier, sid, path, before, Client.earlier(of, before)})
        end)

      %{state | model: Model.loading_earlier(state.model, path), dirty: true}
    else
      _ -> state
    end
  end

  defp earlier_at_top(state), do: state

  # A page of history drawn above what the pane holds keeps the reader where they were:
  # the rows it added go above the view, the turns `e` opened keep their numbers' meaning,
  # and what arrived since they scrolled is still what arrived since.
  defp keep_place(state, fun) do
    before = View.pane_geometry(state)
    state = %{state | model: fun.(state.model)}

    case {before, View.pane_geometry(state)} do
      {%{} = was, %{} = now} ->
        turns = length(now.turns) - length(was.turns)
        open = MapSet.new(state.pane.open, &(&1 + turns))
        seen = state.pane.seen_entries + now.entries - was.entries

        state =
          if was.follow? and was.max_off > 0,
            do: state,
            else: set_scroll(state, now, was.offset + now.total - was.total)

        %{state | pane: %{state.pane | open: open, seen_entries: seen}}

      _ ->
        state
    end
  end

  defp page_by(state, direction) do
    case View.pane_geometry(state) do
      nil -> state
      g -> set_scroll(state, g, from(g) + direction * max(g.inner_h - 1, 1))
    end
  end

  defp scroll_by(state, delta) do
    case View.pane_geometry(state) do
      nil -> state
      g -> set_scroll(state, g, from(g) + delta)
    end
  end

  defp scroll_to(state, offset) do
    case View.pane_geometry(state) do
      nil -> state
      g -> set_scroll(state, g, offset)
    end
  end

  # At or past the bottom the pane follows new content again; anywhere else it stays put.
  defp set_scroll(state, g, offset) do
    offset = max(offset, 0)

    if offset >= g.max_off,
      do: follow(state),
      else: %{state | pane: %{state.pane | scroll: offset, seen_entries: g.entries}}
  end

  defp from(g), do: if(g.follow?, do: g.max_off, else: g.offset)

  defp follow(state), do: %{state | pane: %{state.pane | scroll: :follow}}

  defp to_command_line(state),
    do: %{
      state
      | focus: :command,
        win_text: "",
        win_pos: 0,
        win_armed: nil,
        pane: fresh_pane(),
        selection: nil
    }

  # Empties the input box without leaving the window, and takes any arming with it.
  defp clear_input(state), do: %{put_win(state, "") | win_armed: nil}

  # `e` opens the turn in view, every frame of it, or closes it again: the last turn while
  # the pane follows the tail, the one at the top of the view otherwise. The entry at the
  # top of the view stays where it is, instead of throwing the reader to the bottom of a
  # transcript that just changed height.
  defp toggle_turn(state) do
    case View.pane_geometry(state) do
      nil ->
        state

      before ->
        n = View.turn_in_view(before)
        open = state.pane.open
        open = if MapSet.member?(open, n), do: MapSet.delete(open, n), else: MapSet.put(open, n)
        stay_put(state, %{state | pane: %{state.pane | open: open}})
    end
  end

  defp cycle_agent(state, path, step) do
    paths = Model.agent_paths(Map.fetch!(state.model.windows, path))

    case paths do
      [_only] ->
        state

      _ ->
        current = Enum.find_index(paths, &(&1 == (state.pane.agent || path))) || 0
        next = Enum.at(paths, rem(current + step + length(paths), length(paths)))
        %{state | pane: fresh_pane(if(next == path, do: nil, else: next)), selection: nil}
    end
  end

  defp woken([]), do: "The session is awake; nothing in its log had to be skipped"
  defp woken(skipped), do: "Woken past #{Words.count(length(skipped), "event")} it could not read"

  defp notice(state, text),
    do: %{state | model: %{state.model | notices: Enum.take([text | state.model.notices], 3)}}

  # The activated pane's transcript as plain text: the same blocks the pane draws,
  # unstyled and unwrapped, so a copy is the agent's own line breaks rather than
  # the ones this terminal width happened to impose.
  @spec pane_text(map()) :: String.t() | nil
  defp pane_text(state) do
    case View.pane_geometry(state) do
      nil ->
        nil

      g ->
        g.blocks
        |> Enum.concat()
        |> Enum.map_join("\n", &Model.line_text/1)
        |> String.trim_trailing()
    end
  end

  defp copy_pane(state), do: notice(state, copy_result(state))

  # Releasing a drag copies straight away, so the notice says what landed on the
  # clipboard without the user reaching for a key.
  defp copy_selection(state), do: notice(state, copy_result(state))

  # The text a selection covers: the wrapped rows between its two ends, sliced by
  # column on the first and last, rails dropped. Wrapped rather than logical text
  # because a selection is by definition what the reader sees — unlike a whole-
  # transcript copy, which deliberately restores the agent's own line breaks.
  @spec selection_text(map(), selection()) :: String.t() | nil
  defp selection_text(state, sel) do
    case View.pane_geometry(state) do
      nil ->
        nil

      g ->
        {{r1, c1}, {r2, c2}} = ordered(sel)
        flat = Enum.concat(g.blocks)
        last = min(r2, max(g.total - 1, 0))

        if r1 > last do
          ""
        else
          r1..last
          |> Enum.map_join("\n", fn row ->
            case Model.rows(flat, g.inner_w, row, 1) do
              [line] -> Model.row_slice(line, from_col(row, r1, c1), to_col(row, last, r2, c2))
              [] -> ""
            end
          end)
        end
    end
  end

  # Anchor and cursor in reading order, so a drag upwards or leftwards selects the
  # same text as the same drag the other way.
  defp ordered(%{anchor: a, cursor: c}), do: if(a <= c, do: {a, c}, else: {c, a})

  defp from_col(row, first, col), do: if(row == first, do: col, else: 0)

  # The far end is exclusive of the cell under the pointer's *start* and inclusive
  # of the one it is on, which is what a drag looks like it selects.
  defp to_col(row, last, r2, col), do: if(row == last and last == r2, do: col + 1, else: :end)

  # The message the notice line shows: what was copied and by which command, or
  # why this machine could not.
  defp copy_result(%{selection: %{} = sel} = state) do
    case selection_text(state, sel) do
      nil ->
        "no window is activated"

      "" ->
        "nothing selected"

      text ->
        report(
          text,
          "#{Words.count(String.length(text), "char")} from the selection"
        )
    end
  end

  defp copy_result(state) do
    case pane_text(state) do
      nil ->
        "no window is activated"

      "" ->
        "nothing to copy yet"

      text ->
        lines = length(String.split(text, "\n"))
        report(text, Words.count(lines, "line"))
    end
  end

  defp report(text, what) do
    case Client.copy(text) do
      {:ok, cmd} -> "copied #{what} to the clipboard (#{cmd})"
      {:error, msg} -> msg
    end
  end

  defp apply_event(state, event) do
    model = Model.apply(state.model, event)

    model =
      case event do
        %{type: :notice, data: %{text: "watch mode" <> _}} -> model
        _ -> model
      end

    # A window that ends while it is open has been seen ending: only one you were not
    # looking at is unread.
    model =
      case state.focus do
        {:window, path} -> Model.seen(model, path)
        _ -> model
      end

    state =
      %{state | model: model}
      |> shell_ended(event)
      |> watch_triggered(event)
      |> left_window(event)
      |> audience_asked(event)

    state = if trees_moved?(event), do: refresh_worktrees(state), else: state
    if event.type == :remote_status, do: recheck_loop(state), else: state
  end

  # An agent's publication asks who reads a new one, ticked from the person's teams: read
  # from the daemon as the request arrives, so the box can offer them beside the teams the
  # plane named, and read again at each request, since teams change. Where the daemon
  # cannot say (signed out, Local only) the box offers the named teams and the organisation.
  defp audience_asked(state, %{type: :approval_requested, data: %{publication: %{}}}) do
    case Client.artifacts() do
      {:ok, %{teams: teams, organisation: organisation}} ->
        %{state | audience: %{teams: teams, organisation: organisation}}

      {:error, _reason} ->
        %{state | audience: %{teams: [], organisation: nil}}
    end
  end

  defp audience_asked(state, _event), do: state

  # A saved comment started a branch in the daemon (root Decision 844): its window opens
  # as one started here does, and the line under the screen says which file and comment
  # started which window. Only as it happens; a journal read back opens nothing.
  defp watch_triggered(state, %{type: :watch_triggered, data: %{session_id: child} = d})
       when is_binary(child) do
    prompt = d.markers |> List.first(%{}) |> Map.get("comment", "")

    case Client.adopt_branch(state.session_id, child, d.agent, prompt) do
      {:ok, window} ->
        notice(state, Model.watch_line(%{d | agent: window}))

      {:error, reason} ->
        notice(
          state,
          Model.watch_line(d) <> ", but its window did not open: " <> to_message(reason)
        )
    end
  end

  defp watch_triggered(state, %{type: :watch_triggered, data: d}),
    do: notice(state, Model.watch_line(d))

  defp watch_triggered(state, _event), do: state

  # A window that went while it was activated — `/merge`, `/discard` or `/dismiss` picked
  # from the palette over it, a cancel at rest — leaves the screen on the command line,
  # not on a focus that names it until the next key.
  defp left_window(%{focus: {:window, path}} = state, %{type: :window_dismissed, agent_path: path}),
    do: to_command_line(state)

  defp left_window(state, _event), do: state

  # The loop on the status line is the journal's, and a daemon that stopped mid-loop left
  # the journal saying it runs: `loop_stopped interrupted` is written only when the
  # session is next activated. So a screen that shows one asks the session, which knows
  # its tree is not running, whenever it may know better than the journal does — when the
  # screen opens, and when the connection says something about the session. From a task,
  # so a connection still coming up never holds the screen.
  defp recheck_loop(state) do
    case Model.loop(state.model) do
      nil ->
        state

      %{id: id} ->
        server = self()
        sid = state.session_id
        _ = Task.start(fn -> send(server, {:loop_checked, sid, id, Client.loop(sid)}) end)
        state
    end
  end

  # When the mailbox is deep, collapse every queued delta in one pass rather than one message at a time.
  defp drain_mailbox(state) do
    case Process.info(self(), :message_queue_len) do
      {:message_queue_len, n} when n > @mailbox_threshold -> drain(state, n)
      _ -> state
    end
  end

  defp drain(state, 0), do: state

  defp drain(state, n) do
    sid = state.session_id

    receive do
      {:troupe_event, %{session_id: ^sid} = e} -> drain(apply_event(state, e), n - 1)
    after
      0 -> state
    end
  end

  defp schedule_tick(state, delay \\ @tick_ms)
  defp schedule_tick(%{tick_scheduled: true} = state, _delay), do: state

  defp schedule_tick(state, delay) do
    Process.send_after(self(), :tick, delay)
    %{state | tick_scheduled: true}
  end

  defp rebuild(sid) do
    events = Client.events(sid)

    workspace =
      case Enum.find(events, &(&1.type == :session_started)) do
        %{data: %{workspace: ws}} -> ws
        _ -> workspace_of(sid)
      end

    model = Model.rebuild(sid, workspace, events) |> Model.with_host(host(sid))
    %{model | watch: Client.watch_status(sid), remote: remote(sid)}
  end

  # The host the session's model calls go to, as this machine's configuration names it:
  # what a request that draws nothing is said to be waiting on. A pod's configuration is
  # its plane's, which this machine does not read, so there it is "the model".
  defp host(sid) do
    case Client.context(sid) do
      {_workspace, config} -> Model.host_of(config)
      _ -> nil
    end
  end

  # The model learns what a remote session allows from `:remote_status` events,
  # but a window opened on one that is already attached has missed them: the
  # capability is read once here so the first frame is honest too.
  defp remote(sid) do
    case Client.capability(sid) do
      %{remote?: true} = capability ->
        capability

      # A session on this computer: only what its daemon takes beyond the core (Always
      # allow, an artifact by name), which a `:remote_status` would bring later.
      %{always_allow?: always, attach_artifact?: attach} when always or attach ->
        %{plane_url: nil, always_allow?: always, attach_artifact?: attach}

      _ ->
        nil
    end
  end

  # A remote session has no checkout here; its label is what the client calls it.
  defp workspace_of(sid) do
    case Client.context(sid) do
      {workspace, _config} when is_binary(workspace) -> workspace
      _ -> File.cwd!()
    end
  end

  defp split_first(text) do
    case String.split(text, " ", parts: 2) do
      [name] -> {name, ""}
      [name, rest] -> {name, String.trim(rest)}
    end
  end

  @doc """
  Tab completion on the command line: command names (`wor` → `/worktree `), window paths
  for the commands whose first argument is a window — `/merge`, `/discard`, `/cancel`,
  `/dismiss`, `/copy` as the table has them (repeated Tab cycles through the matches) —
  and `@file` paths anywhere. `/merge` and `/discard` only offer worktree branches that
  have finished and are neither merged nor discarded.

  What Tab completes is a command, so it comes back with its slash whether or not one was
  typed: a line without one is said to the agent (TUI Decision 101), and `mer` completed to
  `merge ` used to send "merge" there on Enter. A Tab that finds nothing leaves the
  line as it was typed.
  """
  @spec complete_command(String.t(), map()) :: String.t()
  def complete_command(text, state) do
    cond do
      Regex.match?(~r/@[^\s@]*$/, text) ->
        complete_file(text, state.model.workspace)

      not String.contains?(text, " ") ->
        slashed(text, complete_name(String.trim_leading(text, "/"), command_names(state)))

      true ->
        [name, arg] = String.split(text, " ", parts: 2)
        name = String.trim_leading(name, "/")

        cond do
          takes_window?(state, name) ->
            slashed(text, complete_path(name, String.trim(arg), state))

          name == "worktree" and not String.contains?(String.trim(arg), " ") ->
            slashed(text, complete_worktree(arg, state))

          true ->
            text
        end
    end
  end

  defp slashed(text, completed) do
    if completed == String.trim_leading(text, "/"), do: text, else: "/" <> completed
  end

  # What Tab completes on the line: the table's names and aliases (Decision 698), agents
  # included; before the harness has answered, the agents alone.
  defp command_names(%{commands: [], agents: agents}), do: agents

  defp command_names(%{commands: commands}),
    do: Enum.flat_map(commands, &[&1["name"] | &1["aliases"]])

  # A command whose first argument is a window takes a window's number or path after it.
  defp takes_window?(state, name) do
    case Enum.find(state.commands, &(&1["name"] == name)) do
      %{"args" => [%{"kind" => "window"} | _]} -> true
      _ -> false
    end
  end

  # `/worktree <Tab>` offers the worktrees the user has checked out (by relative path or
  # branch) and, as `<name>:`, the worktrees Troupe manages for this workspace.
  defp complete_worktree(arg, state) do
    arg = String.trim(arg)
    workspace = state.model.workspace

    {checked_out, managed} = Client.worktrees(workspace)

    names =
      checked_out
      |> Enum.flat_map(&[&1.rel, &1.branch])
      |> Enum.reject(&is_nil/1)
      |> Enum.concat(Enum.map(managed, &(&1 <> ":")))
      |> Enum.uniq()
      |> Enum.sort()

    picked = pick(names, arg)
    "worktree " <> picked <> if(picked == arg, do: "", else: " ")
  end

  defp complete_name(prefix, names) do
    case names |> Enum.filter(&String.starts_with?(&1, prefix)) |> Enum.sort() do
      [] -> prefix
      [only] -> only <> " "
      [first | _] = many -> if prefix in many, do: cycle(many, prefix) <> " ", else: first <> " "
    end
  end

  defp complete_path(name, arg, state) do
    candidates =
      state.model.windows
      |> Map.values()
      |> Enum.filter(&eligible?(name, &1))
      |> Enum.map(& &1.path)
      |> Enum.sort()

    name <> " " <> pick(candidates, arg)
  end

  defp eligible?(cmd, w) when cmd in ["merge", "discard"] do
    wt = w.worktree || %{}

    w.isolation == :worktree and w.state in [:done_unread, :failed_unread] and
      Map.get(wt, :managed, true) == true and not Map.get(wt, :merged, false) and
      not Map.get(wt, :discarded, false)
  end

  defp eligible?("cancel", w), do: w.state != :dismissed
  defp eligible?("dismiss", w), do: w.state in [:done_unread, :failed_unread]
  # Any window has a transcript worth copying, dismissed ones included.
  defp eligible?("copy", _w), do: true
  # A window command the table gained and this list has no rule for yet: any live window.
  defp eligible?(_cmd, w), do: w.state != :dismissed

  # Exact match: rotate through every candidate. Otherwise the first candidate with that prefix.
  defp pick(candidates, arg) do
    if arg in candidates,
      do: cycle(candidates, arg),
      else: Enum.find(candidates, arg, &String.starts_with?(&1, arg))
  end

  defp cycle(list, current) do
    i = Enum.find_index(list, &(&1 == current))
    Enum.at(list, rem(i + 1, length(list)))
  end

  @doc false
  def complete_file(text, workspace) do
    case Regex.run(~r/@([^\s@]*)$/, text) do
      [full, partial] ->
        # Neither the workspace nor what was typed is a pattern: a Windows workspace is
        # written with backslashes, and a `[` or a `{` in either is part of a name. Only the
        # trailing `*` is a wildcard, and the matches are relative to the workspace as the
        # glob reads it, with forward slashes.
        root = String.replace(workspace, "\\", "/")

        matches =
          root
          |> Glob.escape()
          |> Path.join(Glob.escape(partial) <> "*")
          |> Path.wildcard()
          |> Enum.map(&Path.relative_to(&1, root))
          |> Enum.sort()

        case matches do
          [first | _] ->
            String.replace_suffix(
              text,
              full,
              "@" <> first <> if(File.dir?(Path.join(root, first)), do: "/", else: "")
            )

          [] ->
            text
        end

      nil ->
        text
    end
  end
end
