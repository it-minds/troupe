defmodule Troupe.UI.TUI.View do
  @moduledoc """
  Renders the TUI model into ExRatatui widgets: window strip, activated pane,
  status and command line. Transcript text is wrapped in Elixir (`Model.rows/4`)
  and handed to the renderer as pre-wrapped lines, so only the rows in view are
  built and nothing is ever clipped at the bottom.

  Every colour is a role from `Troupe.UI.TUI.Theme` (Afterglow, generated from the
  design tokens), resolved for the terminal's depth once the frame is built. The
  reserved pink — `:needs_you` — is spent only where a person is needed.
  """

  alias ExRatatui.Layout
  alias ExRatatui.Layout.Rect
  alias ExRatatui.Style
  alias ExRatatui.Text.{Line, Span}
  alias ExRatatui.Widgets.{Block, Clear, Paragraph, Scrollbar}
  alias ExRatatui.Widgets.Block.Title
  alias Troupe.Client
  alias Troupe.Settings

  alias Troupe.UI.TUI.{
    AgentChooser,
    Agents,
    ArtifactsPage,
    Input,
    KeyLine,
    MemoryPage,
    Model,
    ConnectionsPage,
    NotificationsPage,
    ProfilesPage,
    SchedulesPage,
    Theme
  }

  # Command-box geometry. The focused box — the command line and an active
  # window's input — is a fixed `@input_rows` console rows: `@input_content`
  # rows to write in plus the two borders, so the box never jumps under the
  # typist and there is room to see what a long input actually says. Past that
  # it scrolls around the cursor rather than growing (Decision 88). The pages
  # (settings, sessions, files, HQ) keep the one-row `@cmd_rows` footer.
  @cmd_rows 3
  @input_content 5
  @input_rows @input_content + 2

  # The side panel is drawn from this many columns (Decision 48), and where it is, it says
  # what the window's last turn cost and the transcript does not (TUI Decision 160).
  @side_box 100

  @doc """
  The frame's widgets, coloured for the terminal: `state.theme` when the state carries
  one (a test drawing at a given depth), otherwise what the environment says.
  """
  @spec render(map(), ExRatatui.Frame.t()) :: [{term(), Rect.t()}]
  def render(state, frame) do
    theme = Map.get(state, :theme) || Theme.current()

    state
    |> Map.put(:theme, theme)
    |> draw(frame)
    |> Theme.paint(theme)
  end

  defp draw(%{focus: :settings} = state, frame) do
    area = %Rect{x: 0, y: 0, width: frame.width, height: frame.height}
    [page_rect, status_rect, cmd_rect] = Layout.split(area, :vertical, page_constraints())
    settings_page(state, page_rect) ++ [status(state, status_rect), command_line(state, cmd_rect)]
  end

  defp draw(%{focus: :observer} = state, frame) do
    area = %Rect{x: 0, y: 0, width: frame.width, height: frame.height}
    [page_rect, status_rect, cmd_rect] = Layout.split(area, :vertical, page_constraints())
    observer_page(state, page_rect) ++ [status(state, status_rect), command_line(state, cmd_rect)]
  end

  defp draw(%{focus: :sessions} = state, frame) do
    area = %Rect{x: 0, y: 0, width: frame.width, height: frame.height}
    [page_rect, status_rect, cmd_rect] = Layout.split(area, :vertical, page_constraints())
    sessions_page(state, page_rect) ++ [status(state, status_rect), command_line(state, cmd_rect)]
  end

  defp draw(%{focus: :hq} = state, frame) do
    area = %Rect{x: 0, y: 0, width: frame.width, height: frame.height}
    [page_rect, status_rect, cmd_rect] = Layout.split(area, :vertical, page_constraints())

    Troupe.UI.HQ.render(state.hq, page_rect, state) ++
      [status(state, status_rect), command_line(state, cmd_rect)]
  end

  # `/new`'s screen.
  defp draw(%{focus: :new_session} = state, frame) do
    area = %Rect{x: 0, y: 0, width: frame.width, height: frame.height}
    [page_rect, status_rect, cmd_rect] = Layout.split(area, :vertical, page_constraints())

    Troupe.UI.TUI.NewSessionPage.render(state.new_page, page_rect, state) ++
      [status(state, status_rect), command_line(state, cmd_rect)]
  end

  defp draw(%{focus: :files} = state, frame) do
    area = %Rect{x: 0, y: 0, width: frame.width, height: frame.height}
    [page_rect, status_rect, cmd_rect] = Layout.split(area, :vertical, page_constraints())
    files_page(state, page_rect) ++ [status(state, status_rect), command_line(state, cmd_rect)]
  end

  defp draw(%{focus: :scratch} = state, frame) do
    area = %Rect{x: 0, y: 0, width: frame.width, height: frame.height}
    [page_rect, status_rect, cmd_rect] = Layout.split(area, :vertical, page_constraints())
    scratch_page(state, page_rect) ++ [status(state, status_rect), command_line(state, cmd_rect)]
  end

  defp draw(%{focus: :mcp} = state, frame) do
    area = %Rect{x: 0, y: 0, width: frame.width, height: frame.height}
    [page_rect, status_rect, cmd_rect] = Layout.split(area, :vertical, page_constraints())
    mcp_page(state, page_rect) ++ [status(state, status_rect), command_line(state, cmd_rect)]
  end

  # `/agents`, the manager (TUI Decision 156).
  defp draw(%{focus: :agents} = state, frame) do
    area = %Rect{x: 0, y: 0, width: frame.width, height: frame.height}
    [page_rect, status_rect, cmd_rect] = Layout.split(area, :vertical, page_constraints())

    Agents.render(state.agents_page, page_rect, state) ++
      [status(state, status_rect), command_line(state, cmd_rect)]
  end

  # The agent picker is a popup over what it was opened from, as the palette is: the
  # window it switches, or command mode, where it starts.
  defp draw(%{focus: :switcher, switcher: chooser} = state, frame) do
    under =
      case chooser.for do
        {:window, path} when is_map_key(state.model.windows, path) -> {:window, path}
        {:new, :screen} when state.new_page != nil -> :new_session
        _start -> :command
      end

    behind = draw(%{state | focus: under}, frame)
    {_line, cmd_rect} = List.last(behind)
    area = %Rect{x: 0, y: 0, width: frame.width, height: frame.height}

    Enum.drop(behind, -1) ++
      [command_line(state, cmd_rect, cmd_rect.height)] ++
      AgentChooser.render(chooser, area, cmd_rect.y, Agents.running(state))
  end

  defp draw(%{focus: focus} = state, frame)
       when focus in [:artifacts, :own_memory, :profiles, :notifications, :connections, :schedules] do
    area = %Rect{x: 0, y: 0, width: frame.width, height: frame.height}
    [page_rect, status_rect, cmd_rect] = Layout.split(area, :vertical, page_constraints())

    page =
      case focus do
        :artifacts -> ArtifactsPage.render(state.artifacts_page, page_rect, state)
        :own_memory -> MemoryPage.render(state.memory_page, page_rect, state)
        :profiles -> ProfilesPage.render(state.profiles_page, page_rect, state)
        :notifications -> NotificationsPage.render(state.notifications_page, page_rect, state)
        :connections -> ConnectionsPage.render(state.connections_page, page_rect, state)
        :schedules -> SchedulesPage.render(state.schedules_page, page_rect, state)
      end

    page ++ [status(state, status_rect), command_line(state, cmd_rect)]
  end

  defp draw(%{focus: :memory} = state, frame) do
    area = %Rect{x: 0, y: 0, width: frame.width, height: frame.height}
    [page_rect, status_rect, cmd_rect] = Layout.split(area, :vertical, page_constraints())
    memory_page(state, page_rect) ++ [status(state, status_rect), command_line(state, cmd_rect)]
  end

  # The palette is a popup over the session (Decision 119): the screen is drawn as it was
  # where the palette was opened from, the command box shows the filter being typed, and
  # the popup sits over the rest.
  defp draw(%{focus: :palette} = state, frame) do
    behind = draw(%{state | focus: state.palette.return_to}, frame)
    {_line, cmd_rect} = List.last(behind)

    Enum.drop(behind, -1) ++
      [command_line(state, cmd_rect, cmd_rect.height)] ++ palette_popup(state, frame, cmd_rect)
  end

  # With a window activated, its pane under the tray of tiles; with none, command mode's
  # collection of everything the session has going (TUI Decision 155).
  defp draw(state, frame) do
    windows = Model.windows(state.model)
    geometry = pane_geometry(state, {frame.width, frame.height})
    cmd_rows = box_height(frame.height)

    {strip_rect, _pane_rect, status_rect, cmd_rect} =
      layout(frame.width, frame.height, geometry != nil, length(windows), cmd_rows)

    top =
      if geometry,
        do: strip(windows, strip_rect, state) ++ pane(geometry, state),
        else: command_mode(state, windows, strip_rect)

    top ++ [status(state, status_rect), command_line(state, cmd_rect, cmd_rows)]
  end

  @doc """
  The vertical layout for a frame: `{strip, pane | nil, status, command}` rects.
  With a pane open the strip becomes a compact tray (at most 8 rows) so the
  transcript gets the screen. `cmd_rows` sets the command box height; callers
  hand in `box_height/1` so the pane leaves room for the input box.
  """
  @spec layout(non_neg_integer(), non_neg_integer(), boolean(), non_neg_integer(), pos_integer()) ::
          {Rect.t(), Rect.t() | nil, Rect.t(), Rect.t()}
  def layout(width, height, activated?, windows \\ 2, cmd_rows \\ @cmd_rows) do
    area = %Rect{x: 0, y: 0, width: width, height: height}

    constraints =
      if activated?,
        do: [
          {:length, tray_height(height, windows)},
          {:fill, 1},
          {:length, 1},
          {:length, cmd_rows}
        ],
        else: [{:fill, 1}, {:length, 1}, {:length, cmd_rows}]

    rects = Layout.split(area, :vertical, constraints)
    {strip_rect, rest} = List.pop_at(rects, 0)
    {pane_rect, rest} = if activated?, do: List.pop_at(rest, 0), else: {nil, rest}
    [status_rect, cmd_rect] = rest
    {strip_rect, pane_rect, status_rect, cmd_rect}
  end

  defp tray_height(_height, windows) when windows <= 1, do: 3
  defp tray_height(height, _windows), do: min(8, max(div(height, 5), 4))

  @doc false
  @spec page_constraints() :: [tuple()]
  def page_constraints, do: [{:fill, 1}, {:length, 1}, {:length, 3}]

  @doc "Splits the pane into the transcript and the side panel; below 100 columns there is no side panel."
  @spec pane_split(Rect.t()) :: {Rect.t(), Rect.t() | nil}
  def pane_split(%Rect{width: width} = rect) when width < @side_box, do: {rect, nil}

  def pane_split(%Rect{width: width} = rect) do
    side_w = width |> div(4) |> max(30) |> min(60)
    [left, right] = Layout.split(rect, :horizontal, [{:fill, 1}, {:length, side_w}])
    {left, right}
  end

  ## Pane geometry (shared by render and the Server's scroll keys)

  @typedoc """
  Everything needed to draw or scroll the activated pane: the rects, the
  blocks of logical lines with their row heights, the total, and the clamped
  offset (`follow?` when the view sits at the bottom).
  """
  @type geometry :: %{
          window: Model.window(),
          agent: String.t(),
          left: Rect.t(),
          side: Rect.t() | nil,
          inner_w: pos_integer(),
          inner_h: pos_integer(),
          blocks: [[Model.line()]],
          heights: [non_neg_integer()],
          entries: non_neg_integer(),
          turns: [non_neg_integer()],
          view: Model.view(),
          total: non_neg_integer(),
          max_off: non_neg_integer(),
          offset: non_neg_integer(),
          follow?: boolean()
        }

  @doc "The activated pane's geometry at the size the server last saw, or nil when no window is activated."
  @spec pane_geometry(map()) :: geometry() | nil
  def pane_geometry(%{size: size} = state), do: pane_geometry(state, size)

  @spec pane_geometry(map(), {non_neg_integer(), non_neg_integer()}) :: geometry() | nil
  def pane_geometry(%{focus: {:window, path}} = state, {width, height}) do
    case Map.get(state.model.windows, path) do
      nil ->
        nil

      w ->
        {_strip, pane_rect, _status, _cmd} =
          layout(width, height, true, length(Model.windows(state.model)), box_height(height))

        {left, side} = pane_split(pane_rect)
        inner_w = max(left.width - 2, 1)
        inner_h = max(left.height - 2, 1)
        agent = viewed_agent(w, state.pane.agent)
        transcript = Map.get(w.agents, agent, %{transcript: []}).transcript
        entries = length(transcript)

        # How much is open (TUI Decision 161): the session's level, the turns `e` turned the
        # other way, and the cost lines the side box says where it is drawn (TUI Decision 160).
        view = %{
          detail: detail(state),
          open: Map.get(state.pane, :open, MapSet.new()),
          turn_lines: side == nil,
          now: state.now,
          # A laptop's session steered through the plane answers an approval once.
          once_only: Model.relayed?(state.model),
          # Always allow where the server writes the person's rule, and the call whose
          # Always allow is asking where.
          always_allow: Model.always_allow?(state.model),
          always: Map.get(state, :always),
          # Whom a publication can be for: the person's teams and profiles, as the server
          # learnt them when the agent asked.
          audience: Map.get(state, :audience)
        }

        pairs = Model.transcript_blocks(w, agent, view)

        live =
          Model.live_blocks(
            w,
            agent,
            view,
            state.tick,
            state.now,
            state.answer,
            Map.get(state, :gate)
          )

        blocks = Enum.map(pairs, &elem(&1, 1)) ++ live
        heights = block_heights(Enum.map(pairs, &elem(&1, 0)), blocks, inner_w)
        total = Enum.sum(heights)
        max_off = max(total - inner_h, 0)

        {offset, follow?} =
          case state.pane.scroll do
            :follow -> {follow_offset(blocks, heights, total, inner_h, max_off), true}
            n when is_integer(n) -> {min(n, max_off), n >= max_off}
          end

        %{
          window: w,
          agent: agent,
          left: left,
          side: side,
          inner_w: inner_w,
          inner_h: inner_h,
          blocks: blocks,
          heights: heights,
          entries: entries,
          turns: Model.turn_starts(transcript),
          view: view,
          total: total,
          max_off: max_off,
          offset: offset,
          follow?: follow?
        }
    end
  end

  def pane_geometry(_state, _size), do: nil

  @doc """
  The level a screen draws its transcripts at (TUI Decision 161): what `/detail` set for
  this session, else the `transcript.detail` setting, quiet by default.
  """
  @spec detail(map()) :: :quiet | :tools | :everything
  def detail(state), do: Map.get(state, :detail_own) || Map.get(state, :detail) || :quiet

  @doc """
  The turn `e` opens or closes in a pane: the last one while the pane follows the tail,
  otherwise the one at the top of the view, which stays where it is as the turn changes
  height.
  """
  @spec turn_in_view(geometry()) :: non_neg_integer()
  def turn_in_view(%{follow?: true, turns: turns}), do: max(length(turns) - 1, 0)

  def turn_in_view(g) do
    {idx, _row} = block_at(g.heights, g.offset)
    Model.turn_of(g.turns, min(idx, max(g.entries - 1, 0)))
  end

  @doc "Whether the turn `e` acts on is drawn with everything open."
  @spec turn_open?(geometry()) :: boolean()
  def turn_open?(g), do: Model.turn_level(g.view, turn_in_view(g)) == :everything

  # Following shows the end of the transcript — except when the last block is what the
  # branch is waiting on and it is taller than the pane: then its header (`APPROVAL: …`
  # and the diff's `--- path`) matters more than its last rows, so start at its top.
  defp follow_offset(blocks, heights, total, inner_h, max_off) do
    case {List.last(blocks), List.last(heights)} do
      {[{:blank, _}, {:pending, _} | _], h} when is_integer(h) and h > inner_h -> total - h + 1
      _ -> max_off
    end
  end

  # Measuring every block is the part of a frame that grows with the session, and a
  # finished entry does not change: its height is remembered per process, beside the key
  # it was drawn from — the entry and how it is drawn (`Model.transcript_blocks/3`) — and
  # only an entry that is new or drawn differently, and the live blocks after the
  # transcript, are measured again. An unchanged entry is the very term remembered, so
  # matching its key is a pointer check, not a walk of its text.
  defp block_heights(keys, blocks, width) do
    key = {__MODULE__, :heights}

    known =
      case Process.get(key) do
        {^width, pairs} -> pairs
        _ -> []
      end

    {entry_blocks, live} = Enum.split(blocks, length(keys))
    pairs = measure(keys, entry_blocks, known, width)
    Process.put(key, {width, pairs})
    Enum.map(pairs, &elem(&1, 1)) ++ Enum.map(live, &Model.row_count(&1, width))
  end

  defp measure([], _blocks, _known, _width), do: []

  defp measure([entry | entries], [_block | blocks], [{entry, h} | known], width),
    do: [{entry, h} | measure(entries, blocks, known, width)]

  defp measure([entry | entries], [block | blocks], known, width),
    do: [{entry, Model.row_count(block, width)} | measure(entries, blocks, drop1(known), width)]

  defp drop1([]), do: []
  defp drop1([_ | rest]), do: rest

  defp viewed_agent(w, nil), do: w.path
  defp viewed_agent(w, agent), do: if(Map.has_key?(w.agents, agent), do: agent, else: w.path)

  @doc """
  Maps a screen cell to a transcript coordinate: `{visual_row, cell_col}` where
  the row is absolute (`offset` plus the row within the view) so it survives new
  output and scrolling, and the column is a cell offset into that wrapped row.
  `nil` when the cell is outside the transcript's interior — the borders, the
  side panel, and the last inner column, where the scrollbar rides.
  """
  @spec pane_point(geometry(), non_neg_integer(), non_neg_integer()) ::
          {non_neg_integer(), non_neg_integer()} | nil
  def pane_point(g, x, y) do
    top = g.left.y + 1
    left = g.left.x + 1

    if x >= left and x < left + g.inner_w and y >= top and y < top + g.inner_h,
      do: {g.offset + (y - top), x - left},
      else: nil
  end

  @doc "Which way a drag at screen row `y` wants the pane to scroll, or nil while it is inside."
  @spec pane_edge(geometry(), non_neg_integer()) :: :above | :below | nil
  def pane_edge(g, y) do
    top = g.left.y + 1

    cond do
      y < top -> :above
      y >= top + g.inner_h -> :below
      true -> nil
    end
  end

  @doc "Which block covers visual row `offset`, and the row within it: `{index, row}`."
  @spec block_at([non_neg_integer()], non_neg_integer()) :: {non_neg_integer(), non_neg_integer()}
  def block_at(heights, offset), do: block_at(heights, offset, 0)

  defp block_at([], _offset, idx), do: {max(idx - 1, 0), 0}
  defp block_at([h | _], offset, idx) when offset < h, do: {idx, offset}
  defp block_at([_only], offset, idx), do: {idx, offset}
  defp block_at([h | rest], offset, idx), do: block_at(rest, offset - h, idx + 1)

  ## Observer page

  @doc "The observer's rows and the clamped cursor, given the model and page state."
  @spec observer_view(map()) :: {[Model.row()], non_neg_integer()}
  def observer_view(state) do
    rows = Model.observer_rows(state.model)
    {rows, min(state.observer.cursor, max(length(rows) - 1, 0))}
  end

  defp observer_page(state, rect) do
    {rows, cursor} = observer_view(state)
    [tree_rect, detail_rect] = Layout.split(rect, :horizontal, [{:fill, 2}, {:fill, 3}])

    tree = %ExRatatui.Widgets.List{
      items: Enum.map(rows, &tree_line(&1, state)),
      selected: if(rows == [], do: nil, else: cursor),
      highlight_symbol: "▸ ",
      highlight_style: selected(),
      block: %Block{
        title: " agents — #{observer_totals(rows)} ",
        borders: [:all],
        border_type: :double
      }
    }

    detail = %Paragraph{
      text: detail_text(Enum.at(rows, cursor), state),
      wrap: true,
      block: %Block{title: " detail — Enter opens this agent's transcript ", borders: [:all]}
    }

    [{tree, tree_rect}, {detail, detail_rect}]
  end

  defp observer_totals([]), do: "nothing running yet"

  defp observer_totals(rows) do
    by_state = Enum.frequencies_by(rows, &Model.agent_state/1)
    branches = rows |> Enum.count(& &1.root?)
    usage = rows |> Enum.map(& &1.agent.usage) |> Enum.reduce(Model.empty_usage(), &Model.add/2)

    counts =
      [:needs_input, :thinking, :acting, :compacting, :delegating, :done]
      |> Enum.filter(&Map.has_key?(by_state, &1))
      |> Enum.map_join(" · ", &"#{Map.fetch!(by_state, &1)} #{&1}")

    "#{length(rows)} agents in #{branches} branches" <>
      if(counts == "", do: "", else: " · " <> counts) <> " · #{Model.tokens(%{usage: usage})}"
  end

  defp tree_line(row, state) do
    indent = String.duplicate("  ", row.depth)

    label =
      if row.root?, do: row.path, else: "↳ " <> (row.path |> String.split("/") |> List.last())

    name = row.agent.name || row.window.profile
    st = Model.agent_state(row)

    detail =
      case Model.running_tools(row.agent) do
        [] -> ""
        tools -> Enum.join(tools, ", ")
      end

    [
      String.pad_trailing(indent <> label, 22),
      String.pad_trailing("(#{name})", 10),
      String.pad_trailing(state_text(st, state, row.root? and row.window.badge), 12),
      String.pad_trailing(Model.agent_elapsed(row, state.now), 6),
      String.pad_leading(Model.tokens(row.agent), 15),
      detail
    ]
    |> Enum.join(" ")
    |> String.trim_trailing()
    |> needs_you_line(st == :needs_input)
  end

  # The word beside the mark says what the mark says: `●` while the end has not been read,
  # gone once the window has been opened (`badge`), as the mark goes from ⏺ to ○.
  defp state_text(:needs_input, state, _badge?),
    do: if(blink?(state), do: "▶ you", else: "needs you")

  defp state_text(:done_unread, _, true), do: "done ●"
  defp state_text(:done_unread, _, _badge?), do: "done"
  defp state_text(:failed_unread, _, true), do: "failed ●"
  defp state_text(:failed_unread, _, _badge?), do: "failed"
  defp state_text(state, _, _badge?), do: to_string(state)

  defp detail_text(nil, _state),
    do: "No agents yet.\n\nDispatch one from the command line, e.g. /code fix the failing test."

  defp detail_text(row, state) do
    w = row.window
    a = row.agent

    prompt =
      Enum.find_value(a.transcript, fn
        {:user, t} -> t
        _ -> nil
      end)

    ([
       "#{row.path}  (#{a.name || w.profile}#{if row.root?, do: "", else: " subagent"}, depth #{row.depth})",
       "",
       field("state", state_line(row)),
       field(
         "branch",
         "#{w.path} · #{w.state} · #{Model.elapsed(w, state.now)} · #{Model.tokens(w)}"
       ),
       field("isolation", isolation_text(w)),
       field("working in", Model.working_dir(w, state.model.workspace)),
       field("model", a.model || "(not called yet)"),
       field("tokens", Model.token_detail(a)),
       field("running", Model.agent_elapsed(row, state.now)),
       present(prompt) && field("prompt", String.slice(prompt, 0, 300)),
       row.root? && present(w.summary) && field("summary", w.summary),
       row.root? && present(w.message) && field("failure", w.message),
       row.root? && present(w.diff_stat) && field("diff", w.diff_stat)
     ] ++
       todo_block(a, row.root?) ++
       pending_block(w, row.path, Model.relayed?(state.model)) ++ recent_block(a))
    |> Enum.filter(& &1)
    |> Enum.join("\n")
  end

  defp field(label, value), do: String.pad_trailing(label, 11) <> to_string(value)

  defp present(value), do: value not in [nil, ""]

  defp state_line(row) do
    st = Model.agent_state(row)

    case Model.running_tools(row.agent) do
      [] -> to_string(st)
      tools -> "#{st} · #{Enum.join(tools, ", ")}"
    end
  end

  defp isolation_text(%{isolation: :worktree, worktree: %{git_branch: b} = wt}) do
    "worktree #{b}" <>
      cond do
        Map.get(wt, :managed, true) == false -> " (yours; nothing committed)"
        Map.get(wt, :merged) -> " (merged)"
        Map.get(wt, :discarded) -> " (discarded)"
        true -> " (Troupe-managed)"
      end
  end

  # A session the daemon started in a worktree of its own (`troupe run --worktree`) is
  # told so by `session.create`, not by a `worktree_created` of its own.
  defp isolation_text(%{isolation: :worktree}), do: "worktree"
  defp isolation_text(%{isolation: :remote}), do: "a worker on the plane"
  defp isolation_text(_), do: "shared checkout"

  defp todo_block(%{todos: []}, _root?), do: []

  defp todo_block(%{todos: todos}, root?),
    do: ["", "tasks"] ++ Enum.map(todo_texts(todos, root?), &("  " <> &1))

  defp pending_block(w, path, once?) do
    case Enum.filter(w.pending, &(&1.agent_path == path)) do
      [] ->
        []

      pending ->
        ["", "waiting for you"] ++
          Enum.map(pending, &("  " <> pending_summary(&1, once?, " in the window")))
    end
  end

  # One line per outstanding request, shared by the observer's detail pane and the
  # side panel. The catch-all clause is load-bearing: an unmatched `kind` raises
  # inside `render/2`, which ExRatatui rescues by dropping the frame — the screen
  # would freeze on stale content while the app kept consuming keys.
  # A delegation at the gate (TUI Decision 157) has five answers, not three.
  # `once?` is a laptop's session steered through the plane, which takes an answer once:
  # no `a`, which would allow for the rest of the session.
  defp pending_summary(%{kind: :approval, delegation: %{"agent" => agent}}, once?, _where),
    do: "delegation to #{agent} (y / e / s / n#{if once?, do: "", else: " / a"} in the window)"

  # An agent's publication: a new one's readers ticked by digit in the window, a new version asked nothing.
  defp pending_summary(%{kind: :approval, publication: %{} = publication}, once?, _where),
    do:
      "publication: #{Model.one_line(publication["title"] || "untitled")} " <>
        "(#{if is_binary(publication["id"]), do: "", else: "a digit ticks who reads it, "}y / n#{if once? or (publication["id"] == nil and publication["visibility"] == nil), do: "", else: " / a"} in the window)"

  defp pending_summary(%{kind: :approval, name: name}, once?, where),
    do: "approval: #{name} (#{if once?, do: "y / n", else: "y / n / a"}#{where})"

  defp pending_summary(%{kind: :budget} = p, _once?, where),
    do: "budget exhausted: #{Map.get(p, :detail) || "limit reached"} (y / n / a#{where})"

  defp pending_summary(%{kind: :question, questions: parts}, _once?, _where),
    do: "#{length(parts)} questions (open the window)"

  defp pending_summary(%{kind: :question, question: q, options: [_ | _] = opts}, _once?, _where),
    do: "question: #{q} (#{length(opts)} options — open the window)"

  defp pending_summary(%{kind: :question, question: q}, _once?, _where),
    do: "question: #{q} (type + Enter)"

  defp pending_summary(%{kind: kind}, _once?, _where), do: "#{kind} (see the window)"

  defp recent_block(agent) do
    case agent.transcript |> Enum.filter(&match?({:tool, _}, &1)) |> Enum.take(-6) do
      [] ->
        []

      tools ->
        ["", "recent tool calls"] ++
          Enum.map(tools, fn {:tool, t} -> "  " <> Model.tool_head(t) end)
    end
  end

  ## Session picker

  @doc "The picker's sessions and the clamped cursor, given the model and page state."
  @spec sessions_view(map()) :: {[Client.summary()], non_neg_integer()}
  def sessions_view(state) do
    entries = state.sessions.entries
    {entries, min(state.sessions.cursor, max(length(entries) - 1, 0))}
  end

  defp sessions_page(state, rect) do
    {entries, cursor} = sessions_view(state)
    [list_rect, detail_rect] = Layout.split(rect, :horizontal, [{:fill, 3}, {:fill, 2}])

    list = %ExRatatui.Widgets.List{
      items:
        entries
        |> Enum.with_index(1)
        |> Enum.map(fn {entry, n} ->
          session_line(entry, n, state, max(list_rect.width - 4, 20))
        end),
      selected: if(entries == [], do: nil, else: cursor),
      highlight_symbol: "▸ ",
      highlight_style: selected(),
      block: %Block{
        title: sessions_title(entries, state, list_rect.width - 2),
        borders: [:all],
        border_type: :double
      }
    }

    entry = Enum.at(entries, cursor)

    detail = %Paragraph{
      text: session_detail(entry, state, max(detail_rect.width - 2, 20)),
      wrap: true,
      block: %Block{title: detail_title(entry, archived_list?(state)), borders: [:all]}
    }

    [{list, list_rect}, {detail, detail_rect}]
  end

  defp detail_title(_entry, true), do: " detail — Enter opens · u unarchives it "

  defp detail_title(entry, false) do
    if claimable?(entry),
      do: " detail — Enter resumes · c claims it here ",
      else: " detail — Enter resumes this session "
  end

  @doc """
  Whether `c` on this row restores the plane's copy over this computer's and claims it: a
  claim of it was refused as diverged, and the picker remembers the offer for the row.
  """
  @spec restore_offered?(map(), map() | nil) :: boolean()
  def restore_offered?(%{sessions: %{restore: id}}, %{id: id}) when is_binary(id), do: true
  def restore_offered?(_state, _entry), do: false

  # Whether the picker lists the archived sessions (`/sessions archived`) rather than the rest.
  defp archived_list?(%{sessions: %{} = sessions}), do: Map.get(sessions, :archived, false)
  defp archived_list?(_state), do: false

  @doc """
  Whether `c` takes the session over here: a private one another device sealed last, as
  this machine's daemon says it (root Decision 785).
  """
  @spec claimable?(map() | nil) :: boolean()
  def claimable?(%{kind: "private", sync: "elsewhere"}), do: true
  def claimable?(_entry), do: false

  @doc """
  Where a private session is kept and how its sealing stands, `private · synced`, in the
  desktop app's words (`@troupe/client`'s `syncWords`); `only you` for a pod session of the
  person's own the team cannot open (`@troupe/client`'s `onlyYou`), never "private", which
  is a sealed session's word; empty for any other session. Then how long it lasts, where it
  is not normal (root #1209): `throwaway · goes in 18 h`, `persistent`; then `sensitive`,
  where it is (root #1239); then `on a schedule: NAME` for a run of a schedule on this
  computer (root #1282).
  """
  @spec kept(map()) :: String.t()
  def kept(entry) do
    whose =
      case {Map.get(entry, :kind), Map.get(entry, :sync)} do
        {"private", nil} -> "private"
        {"private", sync} -> "private · " <> elem(sync_words(sync, Map.get(entry, :device)), 0)
        _other -> if only_you?(entry), do: only_you(), else: ""
      end

    lasts = Client.lifespan_mark(Map.get(entry, :lifespan), Map.get(entry, :erases_at))
    sensitive = Client.sensitive_mark(Map.get(entry, :sensitive))
    scheduled = if name = Map.get(entry, :schedule), do: "on a schedule: " <> name, else: ""
    [whose, lasts, sensitive, scheduled] |> Enum.reject(&(&1 == "")) |> Enum.join(" · ")
  end

  @doc "The mark of a pod session only its owner and the people they invite can open."
  @spec only_you() :: String.t()
  def only_you, do: "only you"

  @doc "Whether a row is a pod session of the person's own whose visibility is `private`."
  @spec only_you?(map()) :: boolean()
  def only_you?(entry),
    do:
      Map.get(entry, :kind) == "team" and Map.get(entry, :visibility) == "private" and
        Map.get(entry, :your_role) == "owner"

  @doc "A private session's sync state in words: the label, and the sentence behind it."
  @spec sync_words(String.t(), String.t() | nil) :: {String.t(), String.t()}
  def sync_words("current", _device),
    do: {"synced", "sealed under your key through its last event"}

  def sync_words("behind", _device),
    do: {"syncing", "being sealed; its latest events are not sealed yet"}

  def sync_words("paused", _device),
    do: {"not syncing", "nothing is sealed until this computer is signed in again"}

  def sync_words("elsewhere", device) do
    holder = device || "another device"
    {"on " <> holder, holder <> " sealed it last; claim it to seal it from this computer"}
  end

  def sync_words("local_only", _device),
    do:
      {"not syncing",
       "under Local only; nothing is sealed until a client not in Local only gives it work"}

  def sync_words("erasure_pending", _device),
    do: {"waiting to be erased", "erased; its key is not destroyed yet"}

  def sync_words(other, _device), do: {other, other}

  defp sessions_title(entries, state, width) do
    count =
      if archived_list?(state),
        do: "#{length(entries)} archived session(s)",
        else: "#{length(entries)} session(s)"

    [
      " #{count} in #{state.workspace} ",
      " #{count} in #{Path.basename(state.workspace)} ",
      " #{count} "
    ]
    |> fit(width)
  end

  # One row per session: its number (`/resume 2` takes it), whether it is this one,
  # how long ago it was written to, what its branches came to, and the prompt the
  # first one was given.
  defp session_line(entry, n, state, width) do
    head =
      [
        String.pad_leading(Integer.to_string(n), 2),
        session_marker(entry, state),
        String.pad_trailing(age(entry.updated_at, state.now), 10),
        String.pad_trailing(branch_count(entry), 11),
        String.pad_trailing(branch_states(entry), 24)
      ]
      |> Enum.join(" ")

    room = max(width - Model.cell_width(head) - 1, 8)

    (head <> " " <> clip(kept_title(entry), room))
    |> String.trim_trailing()
    |> needs_you_line(needs_you?(entry))
  end

  # A private session says so before its title, and how its sealing stands.
  defp kept_title(entry) do
    case kept(entry) do
      "" -> Model.one_line(entry.title)
      kept -> "[" <> kept <> "] " <> Model.one_line(entry.title)
    end
  end

  # A row in a list that says a person is needed is drawn in the reserved colour, whole,
  # so it is the row that is found from across the room; any other row is left as text.
  defp needs_you_line(text, true), do: Line.new([Span.new(text, style: Theme.style(:needs_you))])
  defp needs_you_line(text, false), do: text

  @doc false
  @spec needs_you?(Client.summary()) :: boolean()
  def needs_you?(%{status: "waiting"}), do: true
  def needs_you?(entry), do: Enum.any?(branches(entry), &(&1.state == :needs_input))

  defp session_marker(%{id: sid}, %{session_id: sid}), do: "●"
  defp session_marker(%{state: :active}, _state), do: "○"
  defp session_marker(_entry, _state), do: " "

  defp branch_count(entry) do
    case length(branches(entry)) do
      1 -> "1 branch"
      n -> "#{n} branches"
    end
  end

  # A remote summary has no branches to count: it says where it lives instead,
  # which is the thing a mixed list needs to make plain.
  defp branches(%{branches: branches}) when is_list(branches), do: branches
  defp branches(_entry), do: []

  @doc false
  @spec origin_label(Client.origin() | nil) :: String.t()
  def origin_label({:remote, plane}), do: "remote · " <> host(plane)
  def origin_label({:local, _workspace}), do: "local"
  def origin_label(_origin), do: "local"

  defp host(url) do
    case URI.parse(url) do
      %URI{host: host} when is_binary(host) -> host
      _ -> url
    end
  end

  @branch_order [:needs_input, :interrupted, :done]

  defp branch_states(%{origin: {:remote, _plane}} = entry),
    do: String.trim("#{entry.state} #{entry.status || ""}")

  # What the daemon says of the branches (`Troupe.Client.Daemon`): those asking you
  # something, and those asleep with how they stopped. A live one it says nothing about.
  defp branch_states(entry) do
    entry
    |> branches()
    |> Enum.reject(&is_nil(&1.state))
    |> Enum.frequencies_by(& &1.state)
    |> Enum.sort_by(fn {state, _n} -> Enum.find_index(@branch_order, &(&1 == state)) || 9 end)
    |> Enum.map_join(" · ", &state_count/1)
  end

  defp state_count({:needs_input, 1}), do: "1 needs you"
  defp state_count({:needs_input, n}), do: "#{n} need you"
  defp state_count({state, n}), do: "#{n} #{state}"

  # "just now", "12m ago", "3h ago", "2d ago" — a picker row is read at a glance.
  defp age(nil, _now), do: "unknown"

  defp age(ts, now) do
    s = div(max(now - ts, 0), 1000)

    cond do
      s < 60 -> "just now"
      s < 3600 -> "#{div(s, 60)}m ago"
      s < 86_400 -> "#{div(s, 3600)}h ago"
      true -> "#{div(s, 86_400)}d ago"
    end
  end

  defp clip(text, room) do
    if Model.cell_width(text) <= room,
      do: text,
      else: String.slice(text, 0, max(room - 1, 1)) <> "…"
  end

  defp session_detail(nil, %{sessions: %{archived: true}}, _width),
    do:
      "No archived sessions in this directory.\n\n" <>
        "/archive in a session puts it away here: hidden from the list, kept whole; " <>
        "/sessions lists the rest."

  defp session_detail(nil, _state, _width),
    do:
      "No sessions in this directory yet.\n\n" <>
        "Say something, or dispatch a branch, and this session shows up here; " <>
        "`troupe` in another directory keeps its own list."

  defp session_detail(entry, state, width) do
    branches = branches(entry)

    ([
       "#{entry.id}  (#{where(entry, state)})",
       "",
       field("origin", origin_label(entry.origin)),
       field("workspace", entry.workspace || "on the worker"),
       field("last event", "#{age(entry.updated_at, state.now)} · #{stamp(entry.updated_at)}"),
       field("owner", Map.get(entry, :owner_name) || entry.owner || "you"),
       field("profile", entry.profile || "—"),
       field("branches", "#{length(branches)}")
     ] ++ private_block(entry) ++ branch_block(branches, width))
    |> Enum.join("\n")
  end

  # A private session's sealing, in a sentence, and what `c` does where another device
  # holds it.
  defp private_block(%{kind: "private", sync: sync} = entry) when is_binary(sync) do
    {label, detail} = sync_words(sync, Map.get(entry, :device))
    said = [field("private", label <> " — " <> detail)]

    if claimable?(entry),
      do:
        said ++
          [
            "",
            "c claims it for this computer: it is sealed from here, and the other device stops."
          ],
      else: said
  end

  defp private_block(%{kind: "private"}), do: [field("private", "yes")]
  defp private_block(_entry), do: []

  defp where(%{id: sid}, %{session_id: sid}), do: "this session"
  defp where(%{origin: {:remote, _plane}} = entry, _state), do: "on the plane — #{entry.state}"
  defp where(%{state: :active}, _state), do: "running in this VM"
  defp where(_entry, _state), do: "on disk — Enter replays it"

  defp branch_block([], _width), do: ["", "No branches yet."]

  # Each branch as the daemon lists it: its session, its agent, what it says of it, and
  # the git branch of its worktree when it has one.
  defp branch_block(branches, width) do
    ["", "branches"] ++
      Enum.map(branches, fn b ->
        head =
          "  " <>
            String.pad_trailing(b.id, 12) <>
            String.pad_trailing(b.profile || "—", 10) <>
            String.pad_trailing(branch_word(b.state), 13)

        head <> clip(b.git_branch || "", max(width - Model.cell_width(head), 12))
      end)
  end

  defp branch_word(nil), do: "open"
  defp branch_word(:needs_input), do: "needs you"
  defp branch_word(state), do: to_string(state)

  defp stamp(nil), do: "unknown"

  defp stamp(ms) do
    ms |> DateTime.from_unix!(:millisecond) |> Calendar.strftime("%Y-%m-%d %H:%M UTC")
  end

  ## Files panel

  @doc "The files panel's entries and the clamped cursor."
  @spec files_view(map()) :: {[map()], non_neg_integer()}
  def files_view(%{files: %{entries: entries, cursor: cursor}}),
    do: {entries, min(cursor, max(length(entries) - 1, 0))}

  def files_view(_state), do: {[], 0}

  defp files_page(state, rect) do
    {entries, cursor} = files_view(state)
    [list_rect, detail_rect] = Layout.split(rect, :horizontal, [{:fill, 2}, {:fill, 3}])

    list = %ExRatatui.Widgets.List{
      items: Enum.map(entries, &file_line(&1, max(list_rect.width - 4, 12))),
      selected: if(entries == [], do: nil, else: cursor),
      highlight_symbol: "▸ ",
      highlight_style: selected(),
      block: %Block{
        title: fit([" #{state.files.path} ", " files "], list_rect.width - 2),
        borders: [:all],
        border_type: :double
      }
    }

    detail = %Paragraph{
      text: files_detail(state, Enum.at(entries, cursor)),
      wrap: false,
      block: %Block{title: files_detail_title(state), borders: [:all]}
    }

    [{list, list_rect}, {detail, detail_rect}]
  end

  defp file_line(entry, width) do
    mark = if entry.dir?, do: "/", else: " "
    size = if entry.dir?, do: "", else: human_size(entry.size)
    head = clip(entry.name <> mark, max(width - 10, 8))
    String.trim_trailing(String.pad_trailing(head, max(width - 10, 8)) <> " " <> size)
  end

  defp files_detail_title(%{files: %{preview: {path, _lines}}}), do: " #{path} — Esc closes "
  defp files_detail_title(_state), do: " Enter opens · ← up · r reloads · Esc closes "

  defp files_detail(%{files: %{error: error}}, _entry) when is_binary(error), do: error

  defp files_detail(%{files: %{preview: {_path, lines}}}, _entry), do: Enum.join(lines, "
")

  defp files_detail(_state, nil), do: "This directory is empty."

  defp files_detail(_state, entry) do
    kind = if entry.dir?, do: "directory", else: "file"

    Enum.join(
      [
        field("name", entry.name),
        field("path", entry.path),
        field("kind", kind),
        field("size", if(entry.dir?, do: "—", else: human_size(entry.size)))
      ],
      "
"
    )
  end

  ## Scratchpad

  @doc """
  `/scratch`'s documents, from the model's cards, and the clamped cursor; a document
  `scratch.list` marks lost carries `lost: true`.
  """
  @spec scratch_view(map()) :: {[map()], non_neg_integer()}
  def scratch_view(%{scratch: %{cursor: cursor, lost: lost}} = state) do
    docs =
      state.model
      |> Model.scratch_documents()
      |> Enum.map(fn doc ->
        if MapSet.member?(lost, {doc.window, doc.name}), do: Map.put(doc, :lost, true), else: doc
      end)

    {docs, min(cursor, max(length(docs) - 1, 0))}
  end

  def scratch_view(_state), do: {[], 0}

  # The documents on the left, each its title, name and how often it was written; the
  # open one on the right, Markdown drawn as a reply is, or the selected one's details.
  defp scratch_page(state, rect) do
    {docs, cursor} = scratch_view(state)
    [list_rect, detail_rect] = Layout.split(rect, :horizontal, [{:fill, 2}, {:fill, 3}])
    width = max(list_rect.width - 4, 12)

    list = %ExRatatui.Widgets.List{
      items: Enum.map(docs, &clip("#{&1.title} · #{&1.name} · #{scratch_facts(&1)}", width)),
      selected: if(docs == [], do: nil, else: cursor),
      highlight_symbol: "▸ ",
      highlight_style: selected(),
      block: %Block{
        title: fit([" scratchpad ", " scratch "], list_rect.width - 2),
        borders: [:all],
        border_type: :double
      }
    }

    [{list, list_rect}, {scratch_detail(state, Enum.at(docs, cursor), detail_rect), detail_rect}]
  end

  defp scratch_detail(%{scratch: %{error: error}}, _doc, _rect) when is_binary(error),
    do: %Paragraph{text: error, wrap: true, block: %Block{title: " scratchpad ", borders: [:all]}}

  defp scratch_detail(%{scratch: %{open: %{} = open}}, _doc, rect) do
    width = max(rect.width - 2, 1)
    height = max(rect.height - 2, 1)
    offset = min(open.scroll, max(Model.row_count(open.lines, width) - height, 0))

    %Paragraph{
      text: styled(Model.rows(open.lines, width, offset, height)),
      wrap: false,
      block: %Block{
        title: clip(" #{open.title} · #{open.name} — Esc closes ", width),
        borders: [:all]
      }
    }
  end

  defp scratch_detail(_state, nil, _rect) do
    %Paragraph{
      text:
        "Nothing on the scratchpad yet. An agent puts a plan, a report or a table here with show.",
      wrap: true,
      block: %Block{title: " scratchpad ", borders: [:all]}
    }
  end

  defp scratch_detail(_state, %{lost: true} = doc, _rect) do
    %Paragraph{
      text: lost_sentence(doc),
      wrap: true,
      block: %Block{title: " lost · Esc closes ", borders: [:all]}
    }
  end

  defp scratch_detail(_state, doc, _rect) do
    %Paragraph{
      text:
        Enum.join(
          [
            field("title", doc.title),
            field("name", doc.name),
            field("kind", doc.kind),
            field("size", Model.scratch_note(doc)),
            field("window", doc.window),
            field("path", doc.path)
          ],
          "\n"
        ),
      wrap: false,
      block: %Block{title: " Enter opens · Esc closes ", borders: [:all]}
    }
  end

  # A lost document is not offered to open: its row says what happened instead of its size.
  defp scratch_facts(%{lost: true}), do: "lost"
  defp scratch_facts(doc), do: Model.scratch_note(doc)

  @doc "What `/scratch` says of a document whose words a sleep took and could not bring back."
  @spec lost_sentence(%{name: String.t()}) :: String.t()
  def lost_sentence(%{name: name}),
    do:
      "#{name} was lost while the session slept, and its words could not be brought back. " <>
        "Ask the agent to show it again."

  defp scratch_footer(%{scratch: %{open: %{}}}),
    do: " scratchpad — ↑↓ PgUp PgDn scroll · Esc back to the list "

  defp scratch_footer(_state), do: " scratchpad — ↑↓ move · Enter opens · Esc back "

  defp sessions_footer(true),
    do: " archived sessions — ↑↓ move · Enter opens · u unarchives · r refreshes · Esc back "

  defp sessions_footer(false),
    do: " sessions — ↑↓ move · Enter resumes · r refreshes · Esc back "

  defp human_size(size) when is_integer(size) and size >= 1_000_000,
    do: "#{Float.round(size / 1_000_000, 1)} MB"

  defp human_size(size) when is_integer(size) and size >= 1_000, do: "#{div(size, 1000)} kB"
  defp human_size(size) when is_integer(size), do: "#{size} B"
  defp human_size(_size), do: ""

  ## MCP page (troupe-remote Decision 700)

  @doc """
  The rows the `/mcp` page lists, in order: every server the layers give the workspace,
  then every skill, then every skill the layers hold and do not offer (root Decision
  822). What the page's cursor and keys index.
  """
  @spec mcp_entries(map()) :: [{:server, map()} | {:skill, map()} | {:skipped, map()}]
  def mcp_entries(%{mcp_page: %{servers: servers, skills: skills} = page}),
    do:
      Enum.map(servers, &{:server, &1}) ++
        Enum.map(skills, &{:skill, &1}) ++
        Enum.map(Map.get(page, :skipped, []), &{:skipped, &1}) ++
        Enum.map(Map.get(page, :found, []), &{:found, &1})

  def mcp_entries(_state), do: []

  defp mcp_page(state, rect) do
    entries = mcp_entries(state)
    [list_rect, detail_rect] = Layout.split(rect, :horizontal, [{:fill, 2}, {:fill, 3}])

    items =
      case entries do
        [] ->
          [
            "No MCP servers or skills yet.",
            "",
            "/mcp import <path>    copy a .mcp.json (Claude Code, Cursor, VS Code, Claude Desktop)",
            "/mcp link <path>      read one in place",
            "/mcp add <name> <command> [args…] | <url>   write one; --env K=V --header K=V --oauth",
            "/mcp try <name> …     the same, run once and not kept",
            "/skills import <dir>  copy a directory of skills, such as ~/.claude/skills",
            "/skills link <dir>    read one in place",
            "",
            "Add --workspace to write the workspace's .troupe/ files instead of yours.",
            "Or write mcp.json beside config.yaml by hand: {\"mcpServers\": {...}}."
          ] ++ mcp_warnings(state)

        list ->
          Enum.map(list, &mcp_line/1) ++ mcp_warnings(state)
      end

    list = %ExRatatui.Widgets.List{
      items: items,
      selected: if(entries == [], do: nil, else: min(state.mcp_cursor, length(entries) - 1)),
      highlight_symbol: "▸ ",
      highlight_style: selected(),
      block: %Block{
        title: " MCP servers and skills ",
        borders: [:all],
        border_type: :double
      }
    }

    detail = %Paragraph{
      text:
        case Map.get(state, :mcp_secret) do
          %{} = asking -> secret_prompt(asking)
          nil -> mcp_detail(Enum.at(entries, state.mcp_cursor), Map.get(state, :mcp_sign_in))
        end,
      wrap: true,
      block: %Block{title: mcp_detail_title(), borders: [:all]}
    }

    [{list, list_rect}, {detail, detail_rect}]
  end

  defp sign_in_text(%{state: :signed_in, account: account}) when is_binary(account),
    do: "signed in as #{account} — o signs out"

  defp sign_in_text(%{state: :signed_in}), do: "signed in — o signs out"
  defp sign_in_text(%{state: :signing_in}), do: "waiting for the browser"

  defp sign_in_text(%{state: :expired, account: account}) when is_binary(account),
    do: "run out for #{account} — s signs in again"

  defp sign_in_text(%{state: :expired}), do: "run out — s signs in again"
  defp sign_in_text(_signed_out), do: "not signed in — s signs in"

  # The URL in full while the browser is out, for a person whose browser did not open:
  # the daemon listens for the answer on this machine, so it is opened here.
  defp sign_in_url(%{name: name}, %{state: :signing_in}, %{name: name, url: url}),
    do: field("open", url)

  defp sign_in_url(_server, _auth, _sign_in), do: nil

  defp mcp_warnings(%{mcp_page: %{warnings: [_ | _] = warnings}}),
    do: [""] ++ Enum.map(warnings, &("! " <> &1))

  defp mcp_warnings(_state), do: []

  defp mcp_line({:server, %{name: name, layer: layer} = server}),
    do: "#{mcp_glyph(server)} #{name}  [#{layer}]  #{mcp_summary(server)}"

  defp mcp_line({:skill, %{name: name, layer: layer, description: description}}),
    do: "◆ #{name}  [#{layer}]  #{clip(description, 48)}"

  defp mcp_line({:skipped, %{layer: layer, reason: reason} = skill}),
    do: "◇ #{skill.name || skill.dir}  [#{layer}]  #{reason}"

  defp mcp_line({:found, %{app: app, dir: dir, skills: skills}}),
    do: "+ #{app}  #{dir}  #{length(skills)} skills — l links, i copies"

  # The value a server needs, typed or pasted and never shown: a dot a character.
  defp secret_prompt(%{name: name, key: key, text: text}) do
    [
      field("server", name),
      field("secret", key),
      field("value", String.duplicate("•", String.length(text))),
      "",
      "Paste or type it. Enter keeps it in your keychain and writes {secret:…} into the",
      "entry, never the value; Esc leaves it as it was."
    ]
    |> Enum.join("\n")
  end

  defp mcp_glyph(%{disabled?: true}), do: "–"
  defp mcp_glyph(%{state: :ready}), do: "✓"
  defp mcp_glyph(%{state: :connecting}), do: "…"
  defp mcp_glyph(%{state: :error}), do: "✗"
  defp mcp_glyph(%{state: :stopped}), do: "○"
  defp mcp_glyph(%{state: :pending}), do: "?"
  defp mcp_glyph(%{state: :disabled}), do: "–"
  defp mcp_glyph(%{state: :sign_in}), do: "→"
  defp mcp_glyph(_server), do: "·"

  # A server that wants the person signed in (troupe-remote Decision 741) says so on
  # its line, and what `s` does about it.
  defp mcp_summary(%{disabled?: true}), do: "disabled"
  defp mcp_summary(%{missing: [key | _]}), do: "needs #{key} — p sets it"

  defp mcp_summary(%{auth: %{state: :signing_in}}),
    do: "signing in — finish in the browser, then r"

  defp mcp_summary(%{state: :sign_in, auth: %{state: :expired}}), do: "sign in again — s"
  defp mcp_summary(%{state: :sign_in}), do: "sign in — s"
  defp mcp_summary(%{state: nil}), do: "not in this session yet — c starts it"

  # A tool wanted a scope the sign-in did not grant (troupe-remote Decision 872).
  defp mcp_summary(%{state: :ready, tools: tools, auth: %{step_up: scope}}) when is_binary(scope),
    do: "#{length(tools)} tools · wants #{scope} — s"

  defp mcp_summary(%{state: :ready, tools: tools, auth: %{state: :signed_in, account: account}})
       when is_binary(account),
       do: "#{length(tools)} tools · #{account}"

  defp mcp_summary(%{state: :ready, tools: tools}), do: "#{length(tools)} tools"
  defp mcp_summary(%{state: state}), do: to_string(state)

  defp names_list(_label, names) when names in [nil, []], do: nil
  defp names_list(label, names), do: field(label, Enum.join(names, ", "))

  # Each tool as its server describes it, and which change things: what a person reads
  # before letting an agent use them. A server that says nothing of a tool is named.
  defp tools_field(%{about: [_ | _] = about}) do
    lines =
      Enum.map(about, fn tool ->
        mark = if tool.read_only?, do: "reads only", else: "changes things"
        title = tool.title || tool.name
        summary = if tool.summary, do: " — " <> clip(tool.summary, 60), else: ""
        "  #{title} (#{tool.name}) · #{mark}#{summary}"
      end)

    Enum.join([field("tools", "") | lines], "\n")
  end

  defp tools_field(server), do: field("tools", Enum.join(server.tools, ", "))

  # A server's env and headers by name: the daemon never sends a value.
  defp names_field(_label, names) when names in [nil, []], do: nil
  defp names_field(label, names), do: field(label, Enum.join(names, ", ") <> " (values kept)")

  defp stores_field(%{stores: "files", files: [_ | _] = tools}),
    do: field("stores files", "with " <> Enum.join(tools, ", "))

  defp stores_field(%{stores: "files"}), do: field("stores files", "with every tool")
  defp stores_field(_server), do: nil

  defp returns_field(%{returns: "outside_text", outside_text: [_ | _] = tools}),
    do: field("returns", "outside text, from " <> Enum.join(tools, ", "))

  defp returns_field(%{returns: "outside_text"}),
    do: field("returns", "outside text, from every tool")

  defp returns_field(_server), do: nil

  defp oauth_field(nil), do: nil

  defp oauth_field(oauth) do
    parts =
      [
        oauth["client_id"] && "client #{oauth["client_id"]}",
        oauth["scopes"] && "scopes #{Enum.join(oauth["scopes"], " ")}",
        oauth["issuer"] && "issuer #{oauth["issuer"]}",
        oauth["redirect_uri"] && "redirect #{oauth["redirect_uri"]}",
        oauth["resource"] == false && "no resource indicator"
      ]
      |> Enum.filter(&is_binary/1)

    field("oauth", if(parts == [], do: "Troupe introduces itself", else: Enum.join(parts, " · ")))
  end

  defp mcp_detail_title,
    do:
      " ↑↓ move · r reload · c check · p secret · s sign in · o sign out · d enable/disable · x remove · l/i skills · Esc back "

  defp mcp_detail(nil, _sign_in), do: "Select a server or a skill to see where it comes from."

  defp mcp_detail({:server, server}, sign_in) do
    auth = Map.get(server, :auth)

    [
      field("name", server.name),
      field("layer", server.layer),
      field("source", server.source || "(this session)"),
      if(Map.get(server, :linked?), do: field("follows", "read from that file each time")),
      transport_field(server),
      names_field("env", Map.get(server, :env)),
      names_field("headers", Map.get(server, :headers)),
      names_list("keychain", Map.get(server, :secrets)),
      if(Map.get(server, :missing, []) != [],
        do: field("missing", Enum.join(server.missing, ", ") <> " — p sets it")
      ),
      if(Map.get(server, :permission) == "auto", do: field("permission", "auto")),
      stores_field(server),
      returns_field(server),
      oauth_field(Map.get(server, :oauth)),
      field("state", server.state || "not started in this session"),
      if(auth, do: field("sign-in", sign_in_text(auth))),
      if(auth && Map.get(auth, :step_up),
        do: field("wants", "#{auth.step_up} on top of the sign-in — s signs in for it")
      ),
      if(auth && auth.error, do: field("last sign-in", auth.error)),
      sign_in_url(server, auth, sign_in),
      tools_field(server),
      if(server.error, do: field("error", server.error)),
      if(server.trust, do: field("trust", server.trust)),
      if(server.disabled?, do: field("disabled", "yes"))
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  defp mcp_detail({:found, found}, _sign_in) do
    [
      field("from", found.app),
      field("directory", found.dir),
      field("skills", Enum.join(found.skills, ", ")),
      "",
      "l reads it where it is, so edits there show up here; i copies the skills into your",
      "own, to change without touching the originals."
    ]
    |> Enum.join("\n")
  end

  defp mcp_detail({:skill, skill}, _sign_in) do
    [
      field("name", skill.name),
      field("layer", skill.layer),
      field("source", skill.source),
      if(skill.linked?, do: field("linked", "read in place")),
      "",
      skill.description
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  defp mcp_detail({:skipped, skill}, _sign_in) do
    [
      field("name", skill.name || "(the whole directory)"),
      field("layer", skill.layer),
      field("source", skill.dir || skill.source),
      field("offered", "no"),
      field("why", skill.reason)
    ]
    |> Enum.join("\n")
  end

  defp transport_field(%{url: url}) when is_binary(url), do: field("url", url)

  defp transport_field(%{command: command, args: args}) when is_binary(command),
    do: field("command", Enum.join([command | args], " "))

  defp transport_field(_server), do: field("command", "(none)")

  ## Memory page (root Decision 839)

  # The order the page lists kinds in: what every prompt carries first, then what
  # `recall` answers.
  @kinds ~w(command convention negative overview layout note)
  @kind_titles %{
    "command" => "Commands",
    "convention" => "Conventions",
    "negative" => "What does not work",
    "overview" => "Overview",
    "layout" => "Layout",
    "note" => "Notes"
  }
  @doubtful ~w(moved missing)

  @doc """
  The facts the `/memory` page lists, in its order: kind by kind, each kind in the order
  the facts were written. What the page's cursor indexes.
  """
  @spec memory_facts(map()) :: [map()]
  def memory_facts(%{memory: %{facts: facts}}),
    do:
      Enum.sort_by(Enum.with_index(facts), fn {f, i} -> {kind_rank(f["kind"]), i} end)
      |> Enum.map(&elem(&1, 0))

  def memory_facts(_state), do: []

  defp kind_rank(kind), do: Enum.find_index(@kinds, &(&1 == kind)) || length(@kinds)

  defp memory_page(state, rect) do
    facts = memory_facts(state)
    [list_rect, detail_rect] = Layout.split(rect, :horizontal, [{:fill, 3}, {:fill, 2}])
    rows = memory_rows(facts)
    cursor = state.memory.cursor

    items =
      case rows do
        [] ->
          [
            "No facts yet.",
            "",
            "/memory refresh has the librarian survey the repository and write them;",
            "an agent's `remember` adds one as it works."
          ]

        rows ->
          Enum.map(rows, &memory_line/1)
      end

    doubtful = Enum.count(facts, &(&1["status"] in @doubtful))

    list = %ExRatatui.Widgets.List{
      items: items,
      selected: if(facts == [], do: nil, else: row_of(rows, Enum.at(facts, cursor))),
      highlight_symbol: "▸ ",
      highlight_style: selected(),
      block: %Block{
        title: memory_title(length(facts), doubtful),
        borders: [:all],
        border_type: :double
      }
    }

    detail = %Paragraph{
      text: memory_detail(Enum.at(facts, cursor)),
      wrap: true,
      block: %Block{title: " where it came from ", borders: [:all]}
    }

    [{list, list_rect}, {detail, detail_rect}]
  end

  defp memory_title(count, 0), do: " Memory: #{facts(count)} "

  defp memory_title(count, doubtful),
    do: " Memory: #{facts(count)}, #{doubtful} may no longer be true "

  defp facts(1), do: "1 fact"
  defp facts(count), do: "#{count} facts"

  defp memory_rows(facts) do
    facts
    |> Enum.chunk_by(& &1["kind"])
    |> Enum.flat_map(fn [first | _] = kind ->
      [{:heading, Map.get(@kind_titles, first["kind"], first["kind"]), length(kind)}] ++
        Enum.map(kind, &{:fact, &1})
    end)
  end

  defp row_of(rows, fact), do: Enum.find_index(rows, &(&1 == {:fact, fact}))

  defp memory_line({:heading, title, count}),
    do: Line.new([Span.new("#{title} (#{count})", style: Theme.style(:accent, [:bold]))])

  defp memory_line({:fact, %{"status" => status} = fact}) when status in @doubtful,
    do:
      Line.new([
        Span.new("  #{fact["claim"]}  "),
        Span.new("may no longer be true", style: Theme.style(:stale))
      ])

  defp memory_line({:fact, fact}), do: Line.new([Span.new("  #{fact["claim"]}")])

  defp memory_detail(nil), do: "Select a fact to see where it came from."

  defp memory_detail(fact) do
    evidence = fact["evidence"] || %{}

    [
      field("kind", fact["kind"]),
      memory_status(fact["status"]),
      field("claim", fact["claim"]),
      field("scope", fact["scope"] || "the whole repository"),
      anchors_field(fact["anchors"] || []),
      field("written by", evidence["by"]),
      evidence["session"] && field("session", "#{evidence["session"]} (event #{evidence["seq"]})"),
      evidence["head"] && field("at", evidence["head"]),
      is_integer(evidence["exit_status"]) && field("exited", evidence["exit_status"]),
      field("written", fact["created_at"]),
      field("verified", fact["verified_at"]),
      field("id", fact["id"])
    ]
    |> Enum.filter(&(&1 not in [nil, false]))
    |> Enum.map(&memory_detail_line/1)
  end

  defp memory_detail_line(%Line{} = line), do: line
  defp memory_detail_line(text), do: Line.new([Span.new(text)])

  defp memory_status(status) when status in @doubtful do
    why = if status == "moved", do: "an anchor changed", else: "an anchor is gone"

    Line.new([
      Span.new(field("status", "#{status}: #{why}, ")),
      Span.new("may no longer be true", style: Theme.style(:stale))
    ])
  end

  defp memory_status("unanchored"), do: field("status", "unanchored: it ages out")
  defp memory_status(status), do: field("status", status)

  defp anchors_field([]), do: field("anchors", "none")

  defp anchors_field(anchors),
    do:
      field(
        "anchors",
        Enum.map_join(anchors, ", ", &"#{&1["path"]} (#{String.slice(&1["hash"] || "", 0, 8)})")
      )

  ## Settings page

  defp settings_page(state, rect) do
    %{settings: s} = state
    [list_rect, help_rect] = Layout.split(rect, :horizontal, [{:fill, 2}, {:fill, 3}])

    # Each value with the layer that set it, when that is not the default: what the
    # daemon says a session here would read (#57). A key the organisation enforces says
    # so, whichever layer's value is in effect under it (root Decision 869).
    items =
      Enum.map(Settings.fields(), fn field ->
        value = Settings.format(s.view, s.config, field.key)

        from =
          cond do
            Settings.enforced(s.view, field.key) -> "  · set by your organisation"
            Settings.layer(s.view, field.key) in [nil, "default"] -> ""
            Settings.layer(s.view, field.key) == "org" -> "  · organisation"
            true -> "  · " <> Settings.layer(s.view, field.key)
          end

        "#{String.pad_trailing(field.label, 26)} #{value}#{from}"
      end)

    list = %ExRatatui.Widgets.List{
      items: items,
      selected: s.cursor,
      highlight_symbol: "▸ ",
      highlight_style: selected(),
      block: %Block{
        title: " settings — #{settings_title(s)} ",
        borders: [:all],
        border_type: :double
      }
    }

    right = if s.picker, do: picker_list(state, help_rect), else: help_paragraph(state)
    [{list, list_rect}, {right, help_rect}]
  end

  # The menu for a setting that has one: every model Troupe found, plus a way out
  # to typing one it did not; or every theme there is.
  defp picker_list(%{settings: %{picker: p} = s}, rect) do
    # "▸ " takes two columns of the block's interior, and a note that would not fit
    # drops back a form rather than being clipped mid-word.
    width = max(rect.width - 4, 20)
    label_w = p.choices |> Enum.map(&Model.cell_width(&1.label)) |> Enum.max(fn -> 0 end)
    room = width - label_w - 2

    items =
      Enum.map(p.choices, fn c ->
        String.trim_trailing(String.pad_trailing(c.label, label_w) <> "  " <> note(c, room))
      end) ++ if(p.typed?, do: ["type one instead…"], else: [])

    %ExRatatui.Widgets.List{
      items: items,
      selected: min(p.cursor, length(items) - 1),
      highlight_symbol: "▸ ",
      highlight_style: selected(),
      block: %Block{
        title: " #{picker_count(p, picked_type(s))} — Enter picks · Esc back ",
        borders: [:all]
      }
    }
  end

  defp picker_count(%{typed?: true, choices: choices}, _type),
    do: "#{length(choices)} models detected"

  defp picker_count(%{choices: choices}, :detail), do: "#{length(choices)} levels"
  defp picker_count(%{choices: choices}, :provider), do: "#{length(choices)} provider types"
  defp picker_count(%{choices: choices}, _type), do: "#{length(choices)} themes"

  defp picked_type(s), do: Map.get(Enum.at(Settings.fields(), s.cursor) || %{}, :type)

  defp note(choice, room),
    do: Enum.find(choice.notes, "", &(Model.cell_width(&1) <= room))

  defp help_paragraph(%{settings: s} = state) do
    field = Enum.at(Settings.fields(), s.cursor)

    head =
      [
        field.label <> "  (" <> field.key <> ")",
        String.duplicate("─", String.length(field.label) + String.length(field.key) + 4),
        effect_line(field.effect),
        where_line(s, field.key),
        ""
      ] ++ String.split(String.trim_trailing(field.help), "\n") ++ [""]

    %Paragraph{
      text:
        Enum.join(
          head ++
            Settings.help_lines(
              state.commands,
              Map.get(s.view, :rules, []),
              Map.get(s.view, :sensitive)
            ),
          "\n"
        ),
      wrap: true,
      scroll: {s.scroll, 0},
      block: %Block{title: " help — PgUp/PgDn or the wheel scrolls ", borders: [:all]}
    }
  end

  ## Command palette

  @doc """
  The palette's rows for the filter typed so far, and the cursor over them: each row is
  the table's entry with whether this client can run it now — `:ok`, `{:window, why}`
  (acts on a window, and none is activated) or `{:no, why}` (a session on this machine
  only, or a plane). Rows keep the table's order, so sections stay together.
  """
  @spec palette_view(map()) :: {[%{entry: Client.command(), status: term()}], non_neg_integer()}
  def palette_view(%{palette: %{query: query, cursor: cursor, return_to: return_to}} = state) do
    query = String.downcase(query)

    rows =
      state.commands
      |> Enum.filter(&matches?(&1, query))
      |> Enum.map(&%{entry: &1, status: runnable(availability(&1, return_to, state), &1, state)})

    {rows, min(cursor, max(length(rows) - 1, 0))}
  end

  # An agent the daemon says cannot run here (a model the provider does not serve) is a row
  # that says why, as any other that cannot run now (TUI Decision 156).
  defp runnable(:ok, %{"source" => "agent", "name" => name}, state) do
    case state |> Map.get(:agent_rows, %{}) |> Map.get(name) do
      %{"available" => false, "reason" => reason} -> {:no, "#{name} cannot run here: #{reason}"}
      _ -> :ok
    end
  end

  defp runnable(status, _entry, _state), do: status

  # Names, aliases and summaries, as the filter is typed: `mer` finds `/merge`.
  defp matches?(_entry, ""), do: true

  defp matches?(entry, query) do
    String.contains?(entry["name"], query) or
      Enum.any?(entry["aliases"], &String.contains?(&1, query)) or
      String.contains?(String.downcase(entry["summary"]), query)
  end

  defp availability(%{"availability" => "window", "name" => name}, return_to, _state) do
    if match?({:window, _}, return_to),
      do: :ok,
      else: {:window, "acts on a window: activate one (1-9), or name one — /#{name} 2"}
  end

  defp availability(%{"availability" => "local"}, _return_to, state) do
    if Client.remote?(state.session_id),
      do: {:no, "only for a session on this machine; this one runs on a plane"},
      else: :ok
  end

  # As the daemon last said when the palette opened: greyed only once it has said it is
  # signed in to none, not while it has not yet answered.
  defp availability(%{"availability" => "plane"}, _return_to, state) do
    if Map.get(state, :plane_linked) == false,
      do: {:no, "needs a plane: troupe login first"},
      else: :ok
  end

  defp availability(_entry, _return_to, _state), do: :ok

  # Centred above the status line and the command box, split into the list and the
  # selected command's detail — beside it where the screen is wide, below it where not.
  defp palette_popup(state, frame, cmd_rect) do
    {rows, cursor} = palette_view(state)
    top_height = max(cmd_rect.y - 1, 3)
    width = frame.width |> Kernel.-(4) |> min(120) |> max(min(frame.width, 24))
    height = top_height |> Kernel.-(2) |> min(34) |> max(min(top_height, 6))

    rect = %Rect{
      x: div(frame.width - width, 2),
      y: max(div(top_height - height, 2), 0),
      width: width,
      height: height
    }

    [list_rect, detail_rect] =
      if width >= 90,
        do: Layout.split(rect, :horizontal, [{:fill, 3}, {:fill, 2}]),
        else: Layout.split(rect, :vertical, [{:fill, 1}, {:length, min(9, div(height, 2))}])

    [
      {%Clear{}, rect},
      {palette_list(rows, cursor, state, list_rect), list_rect},
      {palette_detail(Enum.at(rows, cursor), state, detail_rect), detail_rect}
    ]
  end

  # One row per command under its section's heading; the cursor's row is the list's
  # selection, which the widget keeps in view.
  defp palette_list(rows, cursor, state, rect) do
    width = max(rect.width - 4, 10)

    name_w =
      rows |> Enum.map(&String.length(&1.entry["name"])) |> Enum.max(fn -> 6 end) |> Kernel.+(2)

    tagged =
      rows
      |> Enum.with_index()
      |> Enum.chunk_by(fn {row, _i} -> row.entry["section"] end)
      |> Enum.flat_map(fn [{first, _} | _] = chunk ->
        [
          {nil, section_line(first.entry["section"], width)}
          | Enum.map(chunk, fn {row, i} -> {i, palette_line(row, name_w, width, state)} end)
        ]
      end)

    {items, selected} =
      case tagged do
        [] -> {[nothing_line(state)], nil}
        _ -> {Enum.map(tagged, &elem(&1, 1)), Enum.find_index(tagged, &(elem(&1, 0) == cursor))}
      end

    %ExRatatui.Widgets.List{
      items: items,
      selected: selected,
      highlight_symbol: "▸ ",
      highlight_style: selected(),
      block: %Block{
        title: " commands — #{length(rows)} of #{length(state.commands)} ",
        borders: [:all],
        border_type: :double
      }
    }
  end

  defp section_line(section, width) do
    label = "─ " <> String.capitalize(section) <> " "

    Line.new([
      Span.new(label <> String.duplicate("─", max(width - String.length(label), 0)),
        style: Theme.style(:rail)
      )
    ])
  end

  # A command this client cannot run now is greyed rather than hidden; the detail says why.
  # Three kinds of row, and each looks it (TUI Decision 156): a command Troupe has; an
  # agent, which is not a command but starts a branch on itself, with where it comes from
  # and what it may do; and a command a file defines, with whose file it is.
  @kind_w 11

  defp palette_line(%{entry: entry, status: status}, name_w, width, state) do
    style = Theme.style(if(status == :ok, do: nil, else: :muted))
    name = String.pad_trailing("/" <> entry["name"], name_w)
    {kind, kind_style} = row_kind(entry)
    badges = palette_badges(entry, state)
    used = name_w + @kind_w + Enum.sum(Enum.map(badges, &String.length(elem(&1, 0))))
    summary = Model.wrap(entry["summary"], max(width - used, 8), :char) |> List.first() || ""

    Line.new(
      [
        Span.new(name, style: Map.put(style, :modifiers, [:bold])),
        Span.new(String.pad_trailing(kind, @kind_w),
          style: if(status == :ok, do: kind_style, else: style)
        )
      ] ++
        Enum.map(badges, fn {text, badge_style} ->
          Span.new(text, style: if(status == :ok, do: badge_style, else: style))
        end) ++ [Span.new(summary, style: style)]
    )
  end

  defp row_kind(%{"source" => "agent"}), do: {"agent", Theme.style(:accent, [:bold])}
  defp row_kind(%{"source" => "project"}), do: {"repository", Theme.style(:hunk)}
  defp row_kind(%{"source" => "user"}), do: {"yours", Theme.style(:ok)}
  defp row_kind(_builtin), do: {"command", Theme.style(:muted)}

  # An agent's row carries where it comes from, its model (`default`: the session's),
  # whether it is read-only and whether a branch on it gets a worktree or works in the
  # checkout, ahead of its description, in as few cells as say it.
  defp palette_badges(%{"source" => "agent", "name" => name}, state) do
    case state |> Map.get(:agent_rows, %{}) |> Map.get(name) do
      %{} = row ->
        [
          {Agents.layer_word(row["layer"]), Agents.layer_style(row["layer"])},
          {" · " <> Enum.join(Agents.badges(row), " · ") <> "  ", Theme.style(:muted)}
        ]

      nil ->
        []
    end
  end

  defp palette_badges(_entry, _state), do: []

  defp nothing_line(%{commands: []}),
    do:
      Line.new([
        Span.new("the session's harness did not answer commands.list",
          style: Theme.style(:muted)
        )
      ])

  defp nothing_line(%{palette: %{query: query}}),
    do:
      Line.new([
        Span.new("nothing matches /#{query} — Enter runs it as typed",
          style: Theme.style(:muted)
        )
      ])

  defp palette_detail(nil, %{commands: []}, _rect) do
    %Paragraph{
      text:
        "No commands to list: the session's harness did not answer, or is older than this client.\n\nA command typed in full still runs; Esc goes back.",
      wrap: true,
      block: %Block{title: " detail ", borders: [:all]}
    }
  end

  defp palette_detail(nil, _state, _rect) do
    %Paragraph{
      text:
        "Nothing matches. Enter runs what you typed, as it would on the command line; Backspace narrows the filter; Esc goes back.",
      wrap: true,
      block: %Block{title: " detail ", borders: [:all]}
    }
  end

  defp palette_detail(%{entry: entry, status: status}, state, rect) do
    example = if entry["example"], do: ["", "for example: " <> entry["example"]], else: []
    now = if status == :ok, do: [], else: ["", "not now: " <> elem(status, 1)]

    lines =
      [entry["summary"], "", entry["detail"]] ++
        agent_lines(entry, state) ++
        example ++
        ["", source_word(entry["source"]) <> " · " <> availability_word(entry["availability"])] ++
        now

    %Paragraph{
      text: Enum.join(lines ++ body_lines(entry["body"], lines, rect), "\n"),
      wrap: true,
      block: %Block{title: " " <> entry["usage"] <> " ", borders: [:all]}
    }
  end

  # An agent is not a command: the row starts a branch on it, and the detail says what it
  # is and where to change it (TUI Decision 156).
  defp agent_lines(%{"source" => "agent", "name" => name}, state) do
    case state |> Map.get(:agent_rows, %{}) |> Map.get(name) do
      %{} = row ->
        [
          "",
          "An agent, from #{Agents.layer_word(row["layer"])}: " <>
            Enum.join(Agents.facts(row, worktree: true), " · ") <> ".",
          "Typed with a prompt it starts a branch on #{name}. Tab in a window switches " <>
            "the agent that window runs; /agents reads, edits and copies it."
        ]

      nil ->
        []
    end
  end

  defp agent_lines(_entry, _state), do: []

  # What a command a file defines sends, last in its detail (troupe Decision 814): its
  # first lines, as many as the pane has room for, and how many more the file holds.
  defp body_lines(body, head, rect) when is_binary(body) do
    width = max(rect.width - 2, 1)
    used = Enum.sum(Enum.map(head, &text_rows(&1, width))) + 2
    room = rect.height - 2 - used
    lines = body |> Model.sanitize() |> String.split("\n") |> Enum.map(&("│ " <> &1))

    shown =
      if Enum.sum(Enum.map(lines, &text_rows(&1, width))) <= room,
        do: lines,
        else: fit_rows(lines, room - 1, width)

    case length(lines) - length(shown) do
      0 -> ["", "sends:" | shown]
      1 -> ["", "sends:" | shown] ++ ["… 1 more line in the file"]
      more -> ["", "sends:" | shown] ++ ["… #{more} more lines in the file"]
    end
  end

  defp body_lines(_body, _head, _rect), do: []

  defp fit_rows(lines, room, width) do
    lines
    |> Enum.reduce_while({[], 0}, fn line, {acc, taken} ->
      taken = taken + text_rows(line, width)
      if taken <= room, do: {:cont, {[line | acc], taken}}, else: {:halt, {acc, taken}}
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  defp text_rows(text, width),
    do: text |> String.split("\n") |> Enum.map(&Model.height(&1, width, :word)) |> Enum.sum()

  defp source_word("builtin"), do: "built-in"
  defp source_word(other), do: other

  defp availability_word("always"), do: "always available"
  defp availability_word("window"), do: "acts on the activated window, or one named"
  defp availability_word("local"), do: "for a session on this machine"
  defp availability_word("plane"), do: "needs a plane"
  # The terminal client's alone: always, here.
  defp availability_word("tui"), do: "always available"
  defp availability_word(other), do: other

  defp settings_command_line(%{settings: %{picker: %{typed?: true}} = s}) do
    {s.status || "",
     " choose a model — ↑↓ move · Enter picks · Esc back · `troupe config` lists them all "}
  end

  defp settings_command_line(%{settings: %{picker: p} = s}) when p != nil do
    what =
      case picked_type(s) do
        :detail -> "level"
        :provider -> "provider type"
        _theme -> "theme"
      end

    {s.status || "", " choose a #{what} — ↑↓ move · Enter picks · Esc back "}
  end

  defp settings_command_line(%{settings: %{editing: nil, view: %{pod?: true}} = s}),
    do: {s.status || "", " settings in force on the platform — ↑↓ move · Esc back "}

  # A row the organisation enforces has no edit and no change to send anywhere, so the line
  # offers neither, as the pod's does not.
  defp settings_command_line(%{settings: %{editing: nil} = s}) do
    field = Enum.at(Settings.fields(), s.cursor)

    hint =
      case field do
        %{type: :bool} -> "Enter/Space toggles"
        %{type: :model} -> "Enter opens the model menu"
        %{type: :theme} -> "Enter opens the theme menu"
        %{type: :detail} -> "Enter opens the levels"
        %{type: :provider} -> "Enter opens the provider types"
        _ -> "Enter edits"
      end

    if field && Settings.enforced(s.view, field.key),
      do: {s.status || "", " settings — ↑↓ move · Esc back "},
      else: {s.status || "", " settings — ↑↓ move · #{hint} · s where it goes · Esc back "}
  end

  defp settings_command_line(%{settings: %{editing: text} = s}) do
    field = Enum.at(Settings.fields(), s.cursor)
    {text <> "▏", " " <> (s.status || "#{field.key} = (Enter saves, Esc cancels)") <> " "}
  end

  # Where the selected setting's change goes: the scope and its file.
  defp settings_title(s) do
    field = Enum.at(Settings.fields(), s.cursor)

    cond do
      s.view[:pod?] ->
        "in force in this session on the platform; nothing here changes it"

      Settings.enforced(s.view, field.key) ->
        "#{field.label} is set by your organisation"

      true ->
        scope = Settings.target(s.view, field.key, s.scope)
        "a change goes to #{scope}: #{Map.get(s.view.files, scope, "config.yaml")}"
    end
  end

  defp where_line(s, key) do
    enforced = Settings.enforced(s.view, key)

    case Settings.layer(s.view, key) do
      _layer when is_map(enforced) ->
        "set by: your organisation (#{enforced["source"]}), which enforces it; it cannot be changed here"

      nil ->
        "set by: unknown to this daemon"

      "default" ->
        "set by: nobody; this is the default"

      "org" ->
        "set by: your organisation's defaults (#{get_in(s.view.keys, [key, "source"])}); a change here wins over them"

      # A pod's: its worker profile, and the terms the session was created with, which
      # the source names.
      layer when layer in ["profile", "session"] ->
        "set by: #{get_in(s.view.keys, [key, "source"])}"

      layer ->
        "set by: #{layer} (#{get_in(s.view.keys, [key, "source"])})"
    end
  end

  defp effect_line(:now), do: "applies immediately"
  defp effect_line(:new_branches), do: "applies to branches dispatched from now on"
  defp effect_line(:next_run), do: "applies the next time the TUI starts"

  @doc "Rects of the (at most nine) tiles in the strip, in window order."
  @spec tile_rects(Rect.t(), non_neg_integer()) :: [Rect.t()]
  def tile_rects(_strip, 0), do: []

  def tile_rects(strip, n),
    do: Layout.split(strip, :horizontal, Enum.map(1..min(n, 9), fn _ -> {:fill, 1} end))

  ## Command mode (TUI Decision 155)

  # The screen with no window activated: not a chat with the session's own agent but one
  # view over everything the session has going. The session's facts on top, then what
  # waits on a person, first and in the reserved colour, the session's own latest lines,
  # one row per branch, and one per worktree. With nothing started and nothing asked, the
  # mask and what to type stand under the facts.
  defp command_mode(state, windows, rect) do
    inner_w = max(rect.width - 2, 1)
    inner_h = max(rect.height - 2, 1)
    asked = Model.asking(state.model)
    {above, branches, trees} = collection(state, windows, asked, inner_w, inner_h)
    rows = Model.rows(above ++ branches ++ trees, inner_w, 0, inner_h)

    block = %Block{
      title: " command mode · #{state.model.workspace} ",
      borders: [:all],
      border_type: :rounded,
      border_style: Theme.style(:rail)
    }

    frame = {%Paragraph{text: styled(rows), wrap: false, block: block}, rect}
    used = length(rows)

    if windows == [] and asked == nil and inner_h - used > 2 do
      rest = %Rect{
        x: rect.x + 1,
        y: rect.y + 1 + used + 1,
        width: inner_w,
        height: inner_h - used - 1
      }

      [frame | empty_state(rest, state)]
    else
      [frame]
    end
  end

  # The collection's parts: what goes above the branches (the facts, what waits on you,
  # the session's own lines in whatever room the rest leaves), the branches' rows, and
  # the worktrees'.
  defp collection(state, windows, asked, inner_w, inner_h) do
    head = [facts_line(state)] ++ needs_lines(windows, asked, Model.relayed?(state.model))
    branches = branch_lines(state, windows, inner_w)
    trees = worktree_lines(state, windows)
    room = inner_h - Model.row_count(head ++ branches ++ trees, inner_w)
    {head ++ session_lines(state, windows, inner_w, room), branches, trees}
  end

  @doc """
  The window whose row in command mode's collection is at screen cell `{x, y}`, or nil:
  a click on a branch's row opens it, as its tile's did.
  """
  @spec branch_at(map(), non_neg_integer(), non_neg_integer()) :: String.t() | nil
  def branch_at(%{size: {width, height}} = state, x, y) do
    windows = Model.windows(state.model)

    {rect, _pane, _status, _cmd} =
      layout(width, height, false, length(windows), box_height(height))

    inner_w = max(rect.width - 2, 1)
    inner_h = max(rect.height - 2, 1)

    {above, _branches, _trees} =
      collection(state, windows, Model.asking(state.model), inner_w, inner_h)

    # The blank row and the heading come before the first branch's.
    first = rect.y + 1 + Model.row_count(above, inner_w) + 2
    inside? = x > rect.x and x < rect.x + rect.width - 1

    case inside? and y >= first and Enum.at(windows, y - first) do
      %{path: path} -> path
      _ -> nil
    end
  end

  def branch_at(_state, _x, _y), do: nil

  # The session's own facts, on one line: its model, goal, watch, the tightest budget
  # warning any window has had, and what it has spent.
  defp facts_line(state) do
    model = state.model
    own = Model.session_window(model)
    agent = own && Map.get(own.agents, own.path)
    name = (agent && agent.model) || get_in(Map.get(state, :facts, %{}), [:model])

    watch =
      case model.watch do
        %{enabled: true, backend: b} -> "on (#{b})"
        _ -> "off"
      end

    goal =
      case Model.goal(model) do
        nil -> []
        text -> [{"goal ", clip(text |> String.split("\n", trim: true) |> Enum.join(" "), 60)}]
      end

    spent =
      case Model.total_cost(model) do
        "" -> []
        money -> [{"spent ", money}]
      end

    budget = Model.headroom(model) || "no limit near"

    model_part = if name, do: [{"model ", name}], else: []
    parts = model_part ++ goal ++ [{"watch ", watch}, {"budget ", budget}] ++ spent

    segments =
      parts
      |> Enum.map(fn {label, value} -> [{Theme.style(:muted), label}, {:text, value}] end)
      |> Enum.intersperse([{Theme.style(:muted), " · "}])
      |> Enum.concat()

    {:text, segments}
  end

  # What waits on a person: the start's question as its own window would draw it, then a
  # line per window asking something, with the digit that opens it.
  defp needs_lines(windows, asked, once?) do
    question =
      case asked do
        nil -> []
        {_path, item} -> Model.local_lines(item)
      end

    asking =
      windows
      |> Enum.with_index(1)
      |> Enum.flat_map(fn {w, n} ->
        w.pending
        |> Enum.reject(&(&1.kind == :local))
        |> Enum.map(fn p ->
          {:pending,
           [
             {:pending, "#{n} #{w.path} · "},
             {:pending, pending_summary(p, once?, " in its window")},
             {Theme.style(:muted), " — #{n} opens it"}
           ]}
        end)
      end)

    case question ++ asking do
      [] -> []
      lines -> [{:blank, ""}, {:pending, [{:pending, "▶ waiting for you"}]}] ++ lines
    end
  end

  # The session's own lines while its agent is no branch of its own: what its start said,
  # what `!` ran and printed. Its tail, in whatever room the rest leaves, a few rows at least.
  defp session_lines(state, windows, width, room) do
    own = Model.session_window(state.model)

    if own == nil or Enum.any?(windows, &(&1.path == own.path)) do
      []
    else
      lines = Model.tile_lines(own, state.tick, state.now, false, false)
      rows = Model.tail_rows(lines, width, room |> Kernel.-(2) |> max(4) |> min(12))
      if rows == [], do: [], else: [{:blank, ""} | rows]
    end
  end

  # One row per branch: its digit and mark, the window, its agent, its state, how long it
  # has gone, the last thing it said or did, and the model it runs (as its agent's replies
  # name it: `quick`'s is the cheap one) with what it has used and cost.
  defp branch_lines(_state, [], _width), do: []

  defp branch_lines(state, windows, width) do
    path_w = windows |> Enum.map(&Model.cell_width(&1.path)) |> Enum.max() |> min(24)
    agent_w = windows |> Enum.map(&Model.cell_width(&1.profile || "")) |> Enum.max() |> min(14)

    rows =
      windows
      |> Enum.with_index(1)
      |> Enum.map(fn {w, n} ->
        %Span{content: glyph, style: style} = mark(w, state)
        word = state_text(w.state, state, w.badge)
        used = String.trim("#{runs(w)}  #{Model.tokens(w)}  #{Model.cost(w)}")

        left =
          "#{n} " <>
            String.pad_trailing(clip(w.path, path_w), path_w + 2) <>
            String.pad_trailing(clip(w.profile || "", agent_w), agent_w + 2) <>
            String.pad_trailing(word, 11) <> String.pad_trailing(Model.elapsed(w, state.now), 7)

        room =
          width - Model.cell_width(glyph) - Model.cell_width(left) - Model.cell_width(used) - 2

        said = if room > 1, do: clip(Model.last_line(w, state.tick, state.now), room), else: ""
        said = String.pad_trailing(said, max(room, 0))
        word_style = if w.state == :needs_input, do: Theme.style(:needs_you, [:bold]), else: nil

        {:text,
         [
           {style, glyph},
           {word_style || :text, left},
           {:text, said},
           {Theme.style(:muted), "  " <> used}
         ]}
      end)

    [{:blank, ""}, {:heading, "branches"} | rows]
  end

  # The model the window's own agent last answered with; nothing before its first reply.
  defp runs(w) do
    case Map.get(w.agents, w.path) do
      %{model: model} when is_binary(model) and model != "" -> clip(model, 28)
      _ -> ""
    end
  end

  # One row per worktree of the repository, as `worktree.list` has them (root Decision
  # 840): its branch, how far it is ahead of and behind the checkout's, what it changed,
  # whether it is dirty, and whose it is and whether that session is alive.
  defp worktree_lines(state, windows) do
    case Map.get(state, :worktrees, []) do
      [] ->
        []

      trees ->
        branch_w = trees |> Enum.map(&Model.cell_width(&1.branch || "")) |> Enum.max() |> min(28)

        rows =
          Enum.map(trees, fn t ->
            {:text,
             [
               {:text, String.pad_trailing(clip(t.branch || "(detached)", branch_w), branch_w + 2)},
               {Theme.style(:muted), String.pad_trailing(ahead_behind(t), 10)},
               {:text, String.pad_trailing(changed(t), 12)},
               {if(t.dirty, do: Theme.style(:working), else: Theme.style(:muted)),
                String.pad_trailing(dirt(t), 7)},
               {Theme.style(:muted), whose(t, state, windows)}
             ]}
          end)

        [{:blank, ""}, {:heading, "worktrees"} | rows]
    end
  end

  defp ahead_behind(%{ahead: a, behind: b}) when is_integer(a) and is_integer(b),
    do: "↑#{a} ↓#{b}"

  defp ahead_behind(_tree), do: ""

  defp changed(%{added: a, removed: r}) when is_integer(a) and is_integer(r), do: "+#{a} −#{r}"
  defp changed(_tree), do: ""

  # A tree the daemon's listing had no time to look at says nothing rather than "clean".
  defp dirt(%{dirty: true}), do: "dirty"
  defp dirt(%{dirty: false}), do: "clean"
  defp dirt(_tree), do: ""

  # Whose a tree is: this session's checkout, a branch's (by the session working in it, or
  # by its path while none is), or another session's.
  defp whose(tree, state, windows) do
    alive = if tree.session_id, do: "alive", else: "no session"
    here = same_dir(tree.path)

    cond do
      tree.session_id == state.session_id or here == same_dir(state.model.workspace) ->
        "this session's checkout"

      w = tree.session_id && Enum.find(windows, &(Map.get(&1, :session_id) == tree.session_id)) ->
        "#{w.path} · alive"

      w = Enum.find(windows, &(tree_dir(&1) == here)) ->
        "#{w.path} · #{alive}"

      true ->
        alive
    end
  end

  defp tree_dir(%{worktree: %{path: path}}) when is_binary(path), do: same_dir(path)
  defp tree_dir(_window), do: nil

  # git writes `C:/…` where the daemon wrote `c:\…`: one directory, whichever way it is
  # spelled. Only for matching a label, never for opening anything.
  defp same_dir(nil), do: nil

  defp same_dir(path),
    do: path |> String.replace("\\", "/") |> String.trim_trailing("/") |> String.downcase()

  ## The agent picker

  # The command box under the picker: what it is open for, and the task a start is for.
  defp picker_line(%{step: :where} = picker),
    do: " where it works — w a worktree of its own · c the checkout · Esc back#{task_note(picker)} "

  defp picker_line(%{for: {:new, :screen}}),
    do: " the agent it starts as — ↑↓ choose · Enter picks it · Esc back "

  defp picker_line(%{for: {:window, path}}),
    do: " the agent #{path} runs — ↑↓ choose · Enter switches · Esc keeps it "

  defp picker_line(picker),
    do: " start an agent — ↑↓ choose · Enter starts it · Esc back#{task_note(picker)} "

  defp task_note(%{for: {:start, prompt}}) when prompt != "", do: " · for: " <> clip(prompt, 40)
  defp task_note(_picker), do: ""

  ## Window strip

  defp strip([], rect, state), do: empty_state(rect, state)

  defp strip(windows, rect, state) do
    shown = Enum.take(windows, 9)
    rects = tile_rects(rect, length(shown))
    # Where the side box is drawn it says what the window's last turn cost (TUI Decision
    # 160), so a tile, like the pane, draws the line that said it under the turn as
    # nothing; a screen too narrow for the box keeps it.
    moved? = rect.width >= @side_box

    shown
    |> Enum.with_index(1)
    |> Enum.zip(rects)
    |> Enum.flat_map(fn {{w, n}, r} -> window_tile(w, n, r, state, not moved?) end)
  end

  # Nothing started yet: the mask and the word over what to type, when the screen has
  # room for them, and the words alone when it has not.
  defp empty_state(rect, state) do
    hint =
      if Map.get(state, :branches?, true) do
        "Nothing running. Type what you want done: Enter starts it on " <>
          "#{Map.get(state, :default_agent, "build")} in the checkout. Ctrl-N chooses the " <>
          "agent, its instruction shown, and a worktree. / lists the commands."
      else
        "Type what you want done: Enter sends it to the session's agent. / lists the commands."
      end

    {mask_w, mask_h} = Theme.mask_size(:large)
    hint_h = div(Model.cell_width(hint) + rect.width - 1, max(rect.width, 1))

    if rect.width >= mask_w + 2 and rect.height >= mask_h + 4 + hint_h do
      top = rect.y + div(rect.height - (mask_h + 4 + hint_h), 2)
      mark_rect = %Rect{x: rect.x, y: top, width: rect.width, height: mask_h + 2}

      hint_rect = %Rect{
        x: rect.x,
        y: top + mask_h + 3,
        width: rect.width,
        height: rect.y + rect.height - (top + mask_h + 3)
      }

      # The mask is not wrapped: wrapping trims a line's leading blanks, and those are
      # the picture.
      mark =
        Theme.mask(:large, state.theme) ++
          [Line.new([]), Line.new([Span.new("troupe", style: Theme.style(nil, [:bold]))])]

      [
        {%Paragraph{text: mark, alignment: :center}, mark_rect},
        {%Paragraph{text: hint, style: Theme.style(:muted), alignment: :center, wrap: true},
         hint_rect}
      ]
    else
      [{%Paragraph{text: hint, style: Theme.style(:muted), wrap: true}, rect}]
    end
  end

  # A session nobody has said anything to yet is the TUI's empty state: its one window
  # says it started and little else, so the mask and the word stand in the middle of it
  # until the first line is typed. Not wrapped: wrapping trims a line's leading blanks,
  # and those are the picture.
  defp lockup(w, rect, used, state) do
    {mask_w, mask_h} = Theme.mask_size(:large)
    {inner_w, inner_h} = {rect.width - 2, rect.height - 2}
    height = mask_h + 2
    top = max(div(inner_h - height, 2), used + 1)

    if fresh?(w) and inner_w >= mask_w + 2 and top + height <= inner_h do
      area = %Rect{x: rect.x + 1, y: rect.y + 1 + top, width: inner_w, height: height}

      mark =
        Theme.mask(:large, state.theme) ++
          [Line.new([]), Line.new([Span.new("troupe", style: Theme.style(nil, [:bold]))])]

      [{%Paragraph{text: mark, alignment: :center}, area}]
    else
      []
    end
  end

  defp fresh?(w) do
    w.pending == [] and
      w.agents
      |> Map.get(w.path, %{transcript: []})
      |> Map.get(:transcript, [])
      |> Enum.all?(&match?({:system, _}, &1))
  end

  defp window_tile(w, n, rect, state, turn_lines?) do
    inner_w = max(rect.width - 2, 1)
    inner_h = max(rect.height - 2, 1)
    focused? = state.focus == {:window, w.path}

    # Every tile keeps showing its own tail, the focused one included: while you read back
    # through the pane, its tile is where the newest output still shows up.
    rows =
      w
      |> Model.tile_lines(state.tick, state.now, inner_h > 3, true, turn_lines?)
      |> Model.tail_rows(inner_w, inner_h)

    tile = %Paragraph{
      text: styled(rows),
      wrap: false,
      style: text_style(w),
      block: %Block{
        # The mark takes the top border's right end, three cells with its spaces; the
        # title fits in what is left.
        title: tile_title(w, n, state, inner_w - 3),
        title_style: title_style(w),
        titles: [%Title{content: mark(w, state), alignment: :right}],
        borders: [:all],
        border_type: if(focused?, do: :double, else: :rounded),
        border_style: border_style(w, state)
      }
    }

    [{tile, rect} | lockup(w, rect, length(rows), state)]
  end

  # Each window says which agent it runs (TUI Decision 156): its name is where it started,
  # and a switch changes the agent, not the name.
  defp tile_title(w, n, state, inner_w) do
    badge = if w.badge, do: " ●", else: ""
    blink = if w.state == :needs_input and blink?(state), do: " ▶ needs input", else: ""
    stats = " · #{Model.elapsed(w, state.now)} · #{Model.tokens(w)}"
    who = "#{w.path} (#{w.profile})"

    [
      " #{n} #{who} · #{w.state}#{badge}#{blink}#{stats} ",
      " #{n} #{who} · #{w.state}#{badge}#{blink} ",
      " #{n} #{who} · #{w.state}#{badge} ",
      " #{n} #{who} ",
      " #{n} #{w.path} ",
      " #{n} "
    ]
    |> fit(inner_w)
  end

  @doc """
  The mark in a window's corner (#228): one glyph, one meaning — fill is what the agent
  did alone, hollow is what waits on you. ◐ ◓ ◑ ◒ turning while its agent works; ◑, the
  mark itself, in the reserved colour while it needs a person, blinking with its border;
  ⏺ done and not yet read; ○ at rest; ✗ failed. It is always the glyph and the word in
  the title and the colour together, never the colour alone, so it reads with none.
  """
  @spec mark(map(), map()) :: Span.t()
  def mark(%{state: :needs_input}, state) do
    style = if blink?(state), do: Theme.style(:needs_you, [:bold]), else: Theme.style(:rail)
    Span.new(" ◑ ", style: style)
  end

  def mark(%{state: :done_unread, badge: true}, _state),
    do: Span.new(" ⏺︎ ", style: Theme.style(:ok, [:bold]))

  def mark(%{state: :done_unread}, _state), do: Span.new(" ○ ", style: Theme.style(:muted))

  def mark(%{state: :failed_unread, badge: true}, _state),
    do: Span.new(" ✗ ", style: Theme.style(:error, [:bold]))

  def mark(%{state: :failed_unread}, _state), do: Span.new(" ✗ ", style: Theme.style(:muted))

  # Nothing asked of it yet (TUI Decision 155): at rest, not turning.
  def mark(%{state: :idle}, _state), do: Span.new(" ○ ", style: Theme.style(:muted))

  def mark(_w, state), do: Span.new(" #{Model.spinner(state.now)} ", style: Theme.style(:working))

  # The widest candidate that fits, or the narrowest when none does.
  defp fit(candidates, width) do
    Enum.find(candidates, List.last(candidates), &(Model.cell_width(&1) <= width))
  end

  # A window that needs you is the one thing on screen that blinks, and the only border
  # in the reserved colour; everything else is quieter than it.
  defp border_style(%{state: :needs_input}, state) do
    if blink?(state),
      do: Theme.style(:needs_you_edge, [:bold]),
      else: Theme.style(:rail)
  end

  defp border_style(%{state: :running}, _), do: Theme.style(:working_edge)
  defp border_style(%{state: :done_unread, badge: true}, _), do: Theme.style(:ok, [:bold])
  defp border_style(%{state: :done_unread}, _), do: Theme.style(:rail, [:dim])
  defp border_style(%{state: :failed_unread, badge: true}, _), do: Theme.style(:error, [:bold])
  defp border_style(%{state: :failed_unread}, _), do: Theme.style(:rail, [:dim])
  defp border_style(_, _), do: Theme.style(nil)

  defp title_style(%{state: :needs_input}), do: Theme.style(:needs_you, [:bold])
  defp title_style(_w), do: nil

  # On for half a second and off for half: about once a second, whatever the tick's pace;
  # lit throughout when the person turned blinking off (`ui.blink`).
  defp blink?(%{now: now} = state), do: Theme.lit?(Map.get(state, :theme, %{}), now)

  defp text_style(%{state: s}) when s in [:done_unread, :failed_unread],
    do: Theme.style(nil, [:dim])

  defp text_style(_), do: Theme.style(nil)

  ## Activated pane

  defp pane(g, state) do
    w = g.window

    # Only the blocks from the one at the top of the view are wrapped: the heights
    # already say where the view starts, so nothing above it is measured again.
    {first, row} = block_at(g.heights, g.offset)

    rows =
      g.blocks
      |> Enum.drop(first)
      |> Enum.concat()
      |> Model.rows(g.inner_w, row, g.inner_h)
      |> highlight(g, Map.get(state, :selection))

    # The surface runs to the column before the scrollbar's.
    transcript = %Paragraph{
      text: styled(rows, g.inner_w - 1),
      wrap: false,
      block: %Block{
        title: pane_title(w, g.agent),
        titles: [
          %Title{content: scroll_title(g, state), alignment: :right},
          %Title{content: hint_title(g, state), position: :bottom}
        ],
        borders: [:all]
      }
    }

    scrollbar =
      if g.total > g.inner_h do
        [
          {%Scrollbar{
             content_length: g.total,
             position: g.offset,
             viewport_content_length: g.inner_h,
             thumb_style: Theme.style(:muted),
             track_style: Theme.style(:rail)
           }, %Rect{x: g.left.x + g.left.width - 1, y: g.left.y + 1, width: 1, height: g.inner_h}}
        ]
      else
        []
      end

    side =
      if g.side do
        inner_w = max(g.side.width - 2, 1)
        lines = side_lines(w, g.agent, inner_w, Model.relayed?(state.model))

        [
          {%Paragraph{
             text: styled(Model.rows(lines, inner_w, 0, max(g.side.height - 2, 1))),
             wrap: false,
             block: %Block{title: " tokens · tasks · agents · pending ", borders: [:all]}
           }, g.side}
        ]
      else
        []
      end

    [{transcript, g.left}] ++ scrollbar ++ side
  end

  defp pane_title(w, agent) when agent == w.path, do: " #{w.path} (#{w.profile}) — Esc back "

  defp pane_title(w, agent) do
    name = get_in(w.agents, [agent, :name]) || "subagent"
    " #{w.path} › #{String.replace_prefix(agent, w.path <> "/", "")} (#{name}) — Esc back "
  end

  defp scroll_title(%{follow?: true}, state), do: " ⇣ following" <> loading_earlier(state) <> " "

  defp scroll_title(g, state) do
    new = g.entries - state.pane.seen_entries
    last = min(g.offset + g.inner_h, g.total)

    " ↕ #{g.offset + 1}–#{last}/#{g.total}" <>
      if(new > 0, do: " · #{new} new", else: "") <> loading_earlier(state) <> " "
  end

  # A page of the history before the checkpoint the window opened from is on its way.
  defp loading_earlier(state) do
    case viewed_earlier(state) do
      %{loading: true} -> " · loading earlier…"
      _ -> ""
    end
  end

  # The view is at its top and the window has history this screen has not drawn.
  defp earlier_above?(%{offset: 0}, state),
    do: match?(%{more: true, loading: false}, viewed_earlier(state))

  defp earlier_above?(_g, _state), do: false

  defp viewed_earlier(%{focus: {:window, path}, model: model}), do: Model.earlier(model, path)
  defp viewed_earlier(_state), do: nil

  # Context keys on the bottom border: the widest phrasing that fits, and only the keys
  # that do something right now. `End` stays in every form — once you have scrolled up it
  # is the one key you need.
  defp hint_title(g, state) do
    w = g.window
    agents = length(Model.agent_paths(w))
    delegation? = Enum.any?(w.pending, &match?(%{kind: :approval, delegation: %{}}, &1))
    publication? = Enum.any?(w.pending, &match?(%{kind: :approval, publication: %{}}, &1))

    approval? =
      not delegation? and not publication? and
        Enum.any?(w.pending, &(&1.kind in [:approval, :budget]))

    once? = Model.relayed?(state.model)

    always? =
      approval? and Model.always_allow?(state.model) and
        not Enum.any?(w.pending, &Model.writes_file?/1)

    asking? =
      always? and Map.get(state, :always) != nil and
        Enum.any?(w.pending, &(&1[:call_id] == Map.get(state, :always)))

    verb = if turn_open?(g), do: "closes", else: "opens"
    selection? = Map.get(state, :selection) != nil

    pieces = [
      {earlier_above?(g, state), ["PgUp loads earlier", "PgUp earlier", "PgUp ↑"]},
      {true, ["PgUp/PgDn ↑↓ scroll", "PgUp/PgDn scroll", "PgUp/PgDn"]},
      {not g.follow?, ["End follows the tail", "End follows", "End"]},
      {agents > 1, ["←→ other agents", "←→ agents", "←→"]},
      {not delegation?, ["e #{verb} the turn", "e #{verb}", "e"]},
      {selection?, ["Ctrl-Y copies the selection", "Ctrl-Y copies selection", "Ctrl-Y sel"]},
      {not selection?, ["drag selects · Ctrl-Y copies all", "drag · Ctrl-Y copy", nil]},
      # Through the plane an approval is answered once, so there is no `a` to offer.
      {approval? and once?, ["y/n approve once", "y/n", "y/n"]},
      # Always allow where the server writes the rule, and, once `w` is
      # pressed, the question where: `w` this workspace, `g` everywhere.
      {asking?,
       ["w this workspace · g everywhere · Esc back", "w workspace · g everywhere · Esc", "w/g"]},
      {approval? and not once? and always? and not asking?,
       ["y/n/a approve · w always", "y/n/a/w approve", "y/n/a/w"]},
      {approval? and not once? and not always?, ["y/n/a approve", "y/n/a", "y/n/a"]},
      # A delegation at the gate (TUI Decision 157): run, edit, switch, deny, always.
      {delegation? and once?, ["y/e/s/n delegation", "y/e/s/n", "y/e/s/n"]},
      {delegation? and not once?, ["y/e/s/n/a delegation", "y/e/s/n/a", "y/e/s/n/a"]},
      # An agent's publication: a digit ticks who reads a new one, then y or Enter publishes.
      {publication?, ["1-9 who reads · y/n publish", "1-9 · y/n publish", "1-9 y/n"]},
      {armed?(state, w.path, "x"), ["x again cancels & removes", "x again cancels", "x again"]},
      {armed?(state, w.path, "d"), ["d again dismisses", "d again dismisses", "d again"]},
      {not armed?(state, w.path, "x") and w.state in [:running, :needs_input],
       ["xx cancel & remove", "xx cancel", "xx"]},
      {not armed?(state, w.path, "d") and w.state in [:done_unread, :failed_unread],
       ["dd dismiss", "dd dismiss", "dd"]},
      {true, ["Tab switches its agent", "Tab agent", nil]}
    ]

    0..2
    |> Enum.map(fn tier ->
      pieces
      |> Enum.flat_map(fn {applies?, forms} ->
        label = Enum.at(forms, tier)
        if applies? and label, do: [label], else: []
      end)
      |> then(&(" " <> Enum.join(&1, " · ") <> " "))
    end)
    |> fit(g.left.width - 2)
  end

  # `x`/`d` are armed by their first press and act on the second (Decision 83),
  # so the hint has to say which press the reader is one keystroke away from.
  defp armed?(state, path, code), do: Map.get(state, :win_armed) == {path, code}

  ## Selection highlight

  # Paints the selected cell span of each visible row by re-tagging its segments
  # with their own resolved style plus `:reversed`, so syntax highlighting and
  # colours survive and no theme decision is needed. Styling stays in this module,
  # which is why `Model` only slices rows and never re-tags them.
  defp highlight(rows, _g, nil), do: rows

  defp highlight(rows, g, %{anchor: anchor, cursor: cursor}) do
    {{r1, c1}, {r2, c2}} = if anchor <= cursor, do: {anchor, cursor}, else: {cursor, anchor}

    rows
    |> Enum.with_index(g.offset)
    |> Enum.map(fn {row, abs_row} ->
      if abs_row >= r1 and abs_row <= r2,
        do: reverse_span(row, if(abs_row == r1, do: c1, else: 0), span_end(abs_row, r2, c2)),
        else: row
    end)
  end

  defp span_end(row, last, col), do: if(row == last, do: col + 1, else: :end)

  defp reverse_span({kind, _} = row, from, to) do
    {pre, inside, post} = Model.split_row(row, from, to)

    # A frame's rail is not text, and keeps its tag so the row stays on the surface.
    reversed =
      Enum.map(inside, fn
        {:frame, _rail} = rail -> rail
        {tag, text} -> {add_reversed(segment_style(tag, kind, text)), text}
      end)

    {kind, pre ++ reversed ++ post}
  end

  defp add_reversed(%Style{modifiers: mods} = style),
    do: %{style | modifiers: Enum.uniq([:reversed | mods])}

  ## Styling

  # A list's selected row: the light that is not a status, bold.
  defp selected, do: Theme.style(:accent, [:bold])

  @doc """
  Rows `offset` to `offset + height` of tagged lines wrapped at `width`, drawn as the pane
  draws a transcript: a frame's rows on its surface, out to `width`. What a page shows a
  document in, an artifact's or a memory's.
  """
  @spec frame_rows([Model.line()], pos_integer(), non_neg_integer(), pos_integer()) :: term()
  def frame_rows(lines, width, offset, height),
    do: styled(Model.rows(lines, width, offset, height), width)

  defp styled([]), do: ""
  defp styled(rows), do: Enum.map(rows, &styled_row/1)

  # The pane's rows, those on the rendered surface laid on it out to `width`.
  defp styled([], _width), do: ""
  defp styled(rows, width), do: Enum.map(rows, &surface_row(&1, width))

  # A row of a frame (TUI Decision 161): its rail first, and every cell of it, out to the
  # edge, on the surface's background — one step from the terminal's own, where the
  # terminal can draw one. With sixteen colours or none the role has no background, and
  # the rail and the rules carry the frame alone; the rows are the same at every depth.
  defp surface_row({_kind, [{:frame, rail} | segments]} = row, width) do
    %Line{spans: spans} = line = styled_row(row)
    used = Enum.reduce([{:frame, rail} | segments], 0, &(Model.cell_width(elem(&1, 1)) + &2))
    pad = if width > used, do: [Span.new(String.duplicate(" ", width - used))], else: []
    %{line | spans: Enum.map(spans ++ pad, &%{&1 | style: Theme.on_surface(&1.style)})}
  end

  defp surface_row(row, _width), do: styled_row(row)

  # A row is its kind's segments: each one carries either a tag the view maps to
  # a style, or a style of its own (syntax highlighting).
  defp styled_row({kind, text}) when is_binary(text), do: styled_row({kind, [{kind, text}]})

  defp styled_row({kind, segments}) do
    Line.new(
      for {tag, text} <- segments,
          text != "",
          do: Span.new(text, style: segment_style(tag, kind, text))
    )
  end

  # A segment's tag, as the model draws it, in a role (issue #228). The pink is for the
  # three things that wait on a person — the pending line with the keys that answer it,
  # an option ticked in a question, and "waiting for you" where the activity line would
  # be — and a test holds every other tag the model emits to something else. The neon
  # that is left is the accent, for what structures a reply; reasoning stays muted.
  @doc false
  @spec segment_style(atom() | Style.t(), atom(), String.t()) :: Style.t()
  def segment_style(%Style{} = style, _kind, _text), do: style
  def segment_style(:muted, _kind, _text), do: Theme.style(:muted)

  def segment_style(tag, _kind, _text)
      when tag in [:code_rail, :quote_rail, :linenum, :fill, :frame, :table_rail],
      do: Theme.style(:rail)

  # A turn's strip and a frame cut short are read second, as reasoning is; a failure the
  # strip counts is in the colour every failure is in (TUI Decision 161).
  def segment_style(tag, _kind, _text) when tag in [:strip, :strip_glyph, :more],
    do: Theme.style(:muted)

  def segment_style(:strip_failed, _kind, _text), do: Theme.style(:error)

  # The curtain line's flourish is the quiet half of it; its facts are the activity's.
  def segment_style(:curtain, _kind, _text), do: Theme.style(:muted, [:italic])

  def segment_style(:code_lang, _kind, _text), do: Theme.style(:accent)
  def segment_style(:code_inline, _kind, _text), do: Theme.style(:accent)
  def segment_style(:strong, _kind, _text), do: Theme.style(nil, [:bold])

  def segment_style(tag, :heading, _text) when tag in [:heading, :text],
    do: Theme.style(:accent, [:bold])

  def segment_style(:heading, _kind, _text), do: Theme.style(:accent, [:bold])
  def segment_style(:bullet_marker, _kind, _text), do: Theme.style(:accent)
  def segment_style(:quote, _kind, _text), do: Theme.style(nil, [:dim])
  def segment_style(:system, _kind, _text), do: Theme.style(nil, [:dim])
  def segment_style(:reasoning_marker, _kind, _text), do: Theme.style(:muted)
  def segment_style(:reasoning_title, _kind, _text), do: Theme.style(:muted, [:dim])
  def segment_style(:reasoning_body, _kind, _text), do: Theme.style(:muted, [:dim])
  def segment_style(:pending, _kind, _text), do: Theme.style(:needs_you, [:bold])
  def segment_style(:diff_add, _kind, _text), do: Theme.style(:added)
  def segment_style(:diff_del, _kind, _text), do: Theme.style(:removed)
  def segment_style(:diff_meta, _kind, _text), do: Theme.style(:hunk)
  def segment_style(:user_marker, _kind, _text), do: Theme.style(:accent, [:bold])
  def segment_style(:activity_glyph, _kind, _text), do: Theme.style(:working)

  # `Model.activity_line/4` says this where a spinner would be when the agent is waiting
  # on a person; it is the one activity line that is not the machine working.
  def segment_style(:activity, _kind, "waiting for you" <> _),
    do: Theme.style(:needs_you, [:bold])

  def segment_style(:activity, _kind, _text), do: Theme.style(:working, [:dim])
  def segment_style(:tool_glyph, _kind, text), do: glyph_style(text)
  def segment_style(:tool_name, _kind, _text), do: Theme.style(nil, [:bold])
  def segment_style(:tool_note, _kind, _text), do: Theme.style(:muted)

  # A wrapped tool head's later rows have no glyph to key off: draw them dim.
  def segment_style(kind, kind, _text) when kind in [:tool_ok, :tool_err, :tool_running],
    do: Theme.style(nil, [:dim])

  def segment_style(_tag, _kind, _text), do: Theme.style(nil)

  defp glyph_style("✓"), do: Theme.style(:ok)
  defp glyph_style("✗"), do: Theme.style(:error, [:bold])
  defp glyph_style(_), do: Theme.style(:working)

  ## Side panel

  defp side_lines(w, viewed, width, once?) do
    todos = todo_lines(w, w.path, "")
    paths = Model.agent_paths(w)

    agents =
      if length(paths) > 1 do
        [{:blank, ""}, {:system, "Agents (←→ to view):"}] ++
          Enum.flat_map(paths, fn p ->
            depth = length(String.split(p, "/")) - 1
            indent = String.duplicate("  ", depth)
            mark = if p == viewed, do: "▸ ", else: "  "
            label = if p == w.path, do: p, else: "↳ " <> (p |> String.split("/") |> List.last())
            agent = Map.fetch!(w.agents, p)
            row = %{window: w, path: p, agent: agent, depth: depth, root?: p == w.path}
            kind = if p == viewed, do: :user, else: :text

            [
              {kind,
               "#{mark}#{indent}#{label} (#{agent.name || w.profile}) #{Model.agent_state(row)}"}
            ] ++ if(p == w.path, do: [], else: todo_lines(w, p, indent <> "    "))
          end)
      else
        []
      end

    pending =
      case w.pending do
        [] ->
          []

        items ->
          [{:blank, ""}, {:system, "Waiting for you:"}] ++
            Enum.map(items, &{:pending, "  " <> pending_summary(&1, once?, "")})
      end

    # What the last turn cost and, beneath it, the session (TUI Decision 160), indented
    # two columns inside the box.
    room = max(width - 2, 1)

    [{:system, "This turn:"}] ++
      this_turn(w, room) ++
      [{:system, "Session:"}] ++
      Enum.map(Model.session_box(w, room), &{:text, "  " <> &1}) ++
      [{:blank, ""}, {:system, "Tasks:"}] ++
      if(todos == [], do: [{:text, "  (none)"}], else: todos) ++
      agents ++ pending
  end

  # The window's last turn once it has ended; while the next one runs, that its figures
  # come when it ends, and never a running count (Decision 139).
  defp this_turn(w, room) do
    case Map.get(w, :last_turn) do
      %{} = turn -> Enum.map(Model.turn_box(turn, room), &{:text, "  " <> &1})
      nil when w.state in [:running, :needs_input] -> [{:text, "  said when it ends"}]
      nil -> [{:text, "  (none)"}]
    end
  end

  # An item as `Troupe.Remote.Translate` spells it: `text`, `status`, `id`.
  defp todo_lines(w, path, indent) do
    w.agents
    |> Map.get(path, %{todos: []})
    |> Map.get(:todos, [])
    |> todo_texts(path == w.path)
    |> Enum.map(&{:text, indent <> &1})
  end

  # The window's own list is numbered, because the number is what `/todo cancel` takes:
  # an item's id is the model's, or a hash of its text, and is never shown. A subagent's
  # list is not the one `/todo` edits, so it has no numbers to mistake for its own.
  defp todo_texts(todos, true) do
    todos
    |> Enum.with_index(1)
    |> Enum.map(fn {t, n} -> "#{n}. [#{glyph(t.status)}] #{t.text}" end)
  end

  defp todo_texts(todos, false), do: Enum.map(todos, &"[#{glyph(&1.status)}] #{&1.text}")

  defp glyph(:completed), do: "x"
  defp glyph(:in_progress), do: ">"
  defp glyph(:cancelled), do: "-"
  defp glyph(_), do: " "

  ## Status and command line

  defp status(state, rect) do
    watch =
      case state.model.watch do
        %{enabled: true, backend: b} -> "watch: #{b}"
        _ -> "watch: off"
      end

    notice = List.first(state.model.notices)

    windows = Model.windows(state.model)

    # A question the session's start asks takes Enter from the command line itself (TUI
    # Decision 154), so the line says what Enter does there rather than where to go.
    hint =
      case {Model.asking(state.model), Enum.find_index(windows, &(&1.state == :needs_input))} do
        {{_window, asked}, _i} ->
          " · Enter answers the start's question: #{Model.local_default(asked)} " <>
            "(or #{Enum.join(asked.keys, " / ")})"

        {nil, nil} ->
          ""

        {nil, i} ->
          " · press #{i + 1} (or Enter, or click the window) to answer"
      end

    mcp =
      case state.model.mcp do
        map when map_size(map) > 0 ->
          total = map_size(map)
          ready = Enum.count(map, fn {_, v} -> v.state == :ready end)
          tools = Enum.reduce(map, 0, fn {_, v}, acc -> acc + v.tools end)
          " · mcp: #{ready}/#{total} srvs · #{tools} tools"

        _ ->
          ""
      end

    # A question the person must answer before anything happens, such as whether a private
    # session may pass through the plane unsealed, is drawn as a person being needed.
    {notice, asked} =
      if Client.consent_asked?(notice), do: {nil, " · " <> notice}, else: {notice, ""}

    text =
      "#{goal_note(state.model)}#{loop_note(state.model)}#{present_note(state.model)}" <>
        " · #{watch}#{mcp}" <>
        " · #{state.session_id}" <>
        remote_note(state) <>
        if(notice, do: " · #{notice}", else: "")

    text =
      if state.quit_armed,
        do: text <> " · PRESS CTRL-C AGAIN TO QUIT",
        else: text <> " · /help lists the commands · /settings · /quit or Ctrl-C twice exits"

    # The count of windows that need you, and how to answer, are the needs-you status:
    # in the reserved colour, on a line that is otherwise muted.
    {needs, others} =
      case Model.attention(state.model) do
        [] -> {"", "idle"}
        [{:needs_input, needs} | rest] -> {needs, Enum.map_join(rest, &(", " <> elem(&1, 1)))}
        parts -> {"", Enum.map_join(parts, ", ", &elem(&1, 1))}
      end

    line =
      [{needs, :needs_you}, {others, nil}, {hint, :needs_you}, {asked, :needs_you}, {text, nil}]
      |> Enum.reject(fn {part, _role} -> part == "" end)
      |> Enum.map(fn
        {part, nil} -> Span.new(part)
        {part, role} -> Span.new(part, style: Theme.style(role, [:bold]))
      end)
      |> Line.new()

    {%Paragraph{text: [line], style: Theme.style(:muted)}, rect}
  end

  # Who else is here, live from presence (root #58): somebody steering from another device
  # is named as they arrive and dropped as they go, not only when `/steer` is asked.
  defp present_note(model) do
    case Model.present(model) do
      [] -> ""
      names -> " · with " <> Enum.join(names, ", ")
    end
  end

  # The session's goal, for as long as it has one, near the front of the line where a
  # narrow terminal still shows it. Clipped: `/goal` prints the whole of it.
  @goal_width 60

  defp goal_note(model) do
    case Model.goal(model) do
      nil ->
        ""

      goal ->
        line = goal |> String.split("\n", trim: true) |> Enum.join(" ")

        clipped =
          if String.length(line) > @goal_width,
            do: String.slice(line, 0, @goal_width - 1) <> "…",
            else: line

        " · goal: " <> clipped
    end
  end

  # Where a running loop is, beside the goal it works towards. It runs on its own, so the
  # line is all it takes of the screen: the input box stays yours.
  defp loop_note(model) do
    case Model.loop(model) do
      nil -> ""
      %{iteration: n, max: nil} -> " · loop #{n}"
      %{iteration: n, max: max} -> " · loop #{n}/#{max}"
    end
  end

  # A remote session says what it is and what it will not let you do; a local one, in
  # the daemon on this machine (no plane), says only the second, when there is one.
  defp remote_note(%{model: %{remote: %{plane_url: nil} = remote}}) do
    case remote[:reason] do
      reason when is_binary(reason) -> " · #{reason}"
      _ -> ""
    end
  end

  defp remote_note(%{model: %{remote: %{} = remote}}) do
    mine = if remote[:only_me?], do: " · " <> only_you(), else: ""
    sensitive = if remote[:sensitive?], do: " · " <> Client.sensitive_word(), else: ""

    state =
      " · remote (#{remote[:state] || "?"})" <>
        mine <> sensitive <> on_github(remote[:repositories])

    case remote[:reason] do
      reason when is_binary(reason) -> state <> " · #{reason}"
      _ -> state
    end
  end

  defp remote_note(_state), do: ""

  # The GitHub repositories a pod session holds (root #1207): the first, and how many more.
  defp on_github([_ | _] = names), do: " · on " <> Troupe.Client.repositories_summary(names)
  defp on_github(_none), do: ""

  # The reason input is off, when it is: a read-only session, a viewer token, or
  # a connection that is coming back.
  @doc false
  @spec input_blocked(map()) :: String.t() | nil
  def input_blocked(%{model: %{remote: %{can_input?: false, reason: reason}}})
      when is_binary(reason),
      do: reason

  def input_blocked(_state), do: nil

  # The armed half of a double-press: the letter is in the box as text, and the
  # box's own title is where the reader is looking, so it says what a second
  # press would do and that anything else typed keeps the letter (Decision 83).
  defp armed_note(state, path) do
    case Map.get(state, :win_armed) do
      {^path, "x"} -> " → #{path} — press x again to cancel & remove, or keep typing "
      {^path, "d"} -> " → #{path} — press d again to dismiss, or keep typing "
      _ -> nil
    end
  end

  # Shell mode says, in one line, what the command it runs does not have: there is no
  # terminal behind it and no shell kept between commands (Decision 152).
  defp command_title(state) do
    cond do
      multiline?(state.cmd_text) ->
        pasted_title(state.cmd_text)

      run = Map.get(state, :shell) ->
        " ! #{run.command} — running · Esc or Ctrl-C kills it "

      String.starts_with?(state.cmd_text, "!") ->
        " shell — runs in the session's workspace · no stdin · cd does not carry over · !! keeps it from the agent "

      String.starts_with?(state.cmd_text, "/") ->
        " command "

      true ->
        plain_title(state)
    end
  end

  # What Enter does with a line that is no command (TUI Decision 155): starts the agent
  # chosen with Ctrl-N, or the default one in the checkout; on a session that starts no
  # branches (a pod's), it is said to the session's own agent. The keys come first, what
  # Enter starts in its own words, so at 80 columns the line keeps every key the box is
  # typed with and gives up a note first.
  defp plain_title(state) do
    case Map.get(state, :choice) do
      %{agent: agent, where: where} ->
        " type the task — Enter starts #{agent} in #{where_words(where)} · Esc forgets the choice "

      nil ->
        if Map.get(state, :branches?, true),
          do:
            " Enter starts #{Map.get(state, :default_agent, "build")} in the checkout · " <>
              "Ctrl-N chooses agent and worktree · / commands ",
          else: " → the session's agent · Enter sends · / commands "
    end
  end

  @doc """
  The window's box title while an artifact is attached to the message: what goes with it,
  and how to send or drop it.
  """
  @spec attached_title(String.t(), map()) :: String.t()
  def attached_title(path, att) do
    version = if att[:version], do: " v#{att.version}", else: ""
    " → #{path} + “#{att.title}”#{version} — Enter sends it with the message, Backspace drops it "
  end

  @doc false
  @spec where_words(:worktree | :checkout) :: String.t()
  def where_words(:worktree), do: "a worktree of its own"
  def where_words(:checkout), do: "the checkout"

  defp command_line(state, rect), do: command_line(state, rect, @cmd_rows)

  defp command_line(state, rect, box_rows) do
    {text, title} =
      case state.focus do
        :command ->
          # The box shows the slash; a line that carries its own (one the palette put
          # there, or a typed one) is not shown with two. A line that starts with `!` is
          # shell mode, whose `!` is its prompt (Decision 152).
          prompt = if String.starts_with?(state.cmd_text, ["/", "!"]), do: "", else: "/"

          {{:edit, {prompt <> state.cmd_text, state.cmd_pos + String.length(prompt)}},
           command_title(state)}

        :palette ->
          query = state.palette.query

          {{:edit, {"/" <> query, String.length(query) + 1}},
           " commands — type to filter · ↑↓ move · Enter runs · Tab puts it on the line · Esc back "}

        {:window, path} ->
          target = if state.pane.agent in [nil, path], do: "", else: " to the branch root"
          stopped = Model.stopped(state.model, path)

          title =
            cond do
              blocked = input_blocked(state) ->
                " → #{path} — input disabled: #{blocked} "

              # The agent takes no more input: the box says why in its place, and the
              # title what still works.
              stopped ->
                " → #{path} — takes no more input · /new starts a session · Esc back "

              armed = armed_note(state, path) ->
                armed

              # An artifact attached to the message goes with it.
              att = Map.get(Map.get(state, :attached, %{}), path) ->
                attached_title(path, att)

              multiline?(state.win_text) ->
                pasted_title(state.win_text)

              true ->
                " → #{path} (Enter sends#{target}, Esc back) "
            end

          # Nothing typed in a box whose agent takes no more input shows why, not an empty
          # line that would take a message only to drop it.
          if stopped && state.win_text == "",
            do: {{:said, stopped}, title},
            else: {{:edit, {state.win_text, state.win_pos}}, title}

        :settings ->
          settings_command_line(state)

        :observer ->
          {"", " agents — ↑↓ move · Enter opens the agent · Esc back "}

        :sessions ->
          {"", sessions_footer(archived_list?(state))}

        :files ->
          {"", " files — ↑↓ move · Enter opens · ← up · r reloads · Esc back "}

        :scratch ->
          {"", scratch_footer(state)}

        :mcp ->
          {"", " mcp — ↑↓ move · r reload · c check · d enable/disable · x remove · Esc back "}

        :agents ->
          Agents.command_line(state.agents_page)

        :switcher ->
          {"", picker_line(state.switcher)}

        :memory ->
          {"", " memory — ↑↓ move · x forgets the fact · r reload · Esc back "}

        :artifacts ->
          {"", ArtifactsPage.footer(state.artifacts_page)}

        :own_memory ->
          {"", MemoryPage.footer(state.memory_page)}

        :profiles ->
          {"", ProfilesPage.footer(state.profiles_page)}

        :notifications ->
          {"", NotificationsPage.footer(state.notifications_page)}

        :connections ->
          {"", ConnectionsPage.footer(state.connections_page)}

        :schedules ->
          {"", SchedulesPage.footer(state.schedules_page)}

        :hq ->
          {hq_text(state), Troupe.UI.HQ.footer(state.hq)}

        :new_session ->
          {"", Troupe.UI.TUI.NewSessionPage.footer(state.new_page)}
      end

    focused_cmd? = state.focus in [:command, :palette]

    # The key line fits the border it is drawn on; the keys that leave it are shown in the
    # box under it, where a page has nothing typed.
    {title, more} = KeyLine.fit(title, cmd_inner_width(state, box_rows))
    text = with_more_keys(text, more)

    {%Paragraph{
       text: input_box_text(state, text, box_rows),
       block: %Block{
         title: title,
         borders: [:all],
         border_style: Theme.style(if(focused_cmd?, do: nil, else: :rail))
       },
       wrap: false
     }, rect}
  end

  defp with_more_keys(text, nil), do: text
  defp with_more_keys({:edit, input}, more), do: {:edit, input, "also " <> more}
  defp with_more_keys({:said, text}, more), do: {:said, text <> "\nalso " <> more}
  defp with_more_keys("", more), do: "also " <> more
  defp with_more_keys(text, more), do: text <> "\nalso " <> more

  # A box typed in shows the keys its line could not hold on its last row, while what is
  # typed leaves that row free; a longer input takes the row back.
  defp input_box_text(state, {:edit, input, more}, box_rows) do
    content = max(box_rows - 2, 1)
    w = cmd_inner_width(state, box_rows)
    {rows, _cursor_row} = Input.rows(input, w)
    typed = input_box_text(state, {:edit, input}, box_rows)
    below = Model.wrap(more, w, :char)
    free = content - length(rows)

    if free >= length(below),
      do: Enum.join([typed | List.duplicate("", free - length(below))] ++ below, "\n"),
      else: typed
  end

  # An editable box scrolls: fold the whole input to the inner width (hard
  # breaking, so a too-long row's continuation stays visible), then show the
  # window of rows around the one the cursor is on — centred, so there is
  # context either side, and pinned to the ends so the first and last rows are
  # reachable. An input that fits draws whole.
  defp input_box_text(state, {:edit, input}, box_rows) do
    content = max(box_rows - 2, 1)
    {rows, cursor_row} = Input.rows(input, cmd_inner_width(state, box_rows))

    offset =
      (cursor_row - div(content - 1, 2))
      |> max(0)
      |> min(max(length(rows) - content, 0))

    rows |> Enum.slice(offset, content) |> Enum.join("\n")
  end

  # A sentence in the box's place, wrapped at words from its first row: prose, whose
  # beginning is what is read.
  defp input_box_text(state, {:said, text}, box_rows) do
    w = cmd_inner_width(state, box_rows)
    content = max(box_rows - 2, 1)

    text
    |> String.split("\n")
    |> Enum.flat_map(&Model.wrap(&1, w, :word))
    |> Enum.map(&String.trim_trailing/1)
    |> Enum.take(content)
    |> Enum.join("\n")
  end

  # A box nobody types into (a page's footer, the HQ wizard) just shows its tail.
  defp input_box_text(state, text, box_rows) do
    w = cmd_inner_width(state, box_rows)
    content = max(box_rows - 2, 1)

    text
    |> String.split("\n")
    |> Enum.take(-content)
    |> Enum.map(&Model.wrap(&1, w, :char))
    |> List.flatten()
    |> Enum.take(-content)
    |> Enum.join("\n")
  end

  # The inner width the box draws at, matching the layout: the command rect
  # minus its two border columns.
  defp cmd_inner_width(%{size: {w, h}} = state, box_rows) do
    activated? = match?({:window, _}, state.focus)
    {_, _, _, cmd} = layout(w, h, activated?, 0, box_rows)
    max(cmd.width - 2, 1)
  end

  defp cmd_inner_width(_state, _box_rows), do: 120

  # How tall the command box is: `@input_rows`, always — a fixed box is one the
  # typist can aim at, and five rows is enough of a long input to read back. On
  # a short terminal it gives way so the strip, the status line and two pane
  # rows still fit.
  defp box_height(height), do: max(@cmd_rows, min(@input_rows, height - 5))

  # The wizard's free-text steps type into the command line, so the page itself
  # stays a list and the box stays where the user is already looking.
  defp hq_text(%{hq: %{create: %{step: step} = create}}) when step in [:url, :ref, :prompt],
    do: Map.fetch!(create, step) <> "▏"

  defp hq_text(_state), do: ""

  @doc false
  @spec multiline?(String.t()) :: boolean()
  def multiline?(text), do: String.contains?(text, "\n")

  @doc false
  @spec pasted_title(String.t()) :: String.t()
  def pasted_title(text) do
    lines = text |> String.split("\n") |> Enum.count(&(&1 != "")) |> max(1)
    " pasted #{lines} lines — Enter sends, Alt-Enter/Ctrl-J newline, Esc clears "
  end
end
