defmodule Troupe.UI.HQ do
  @moduledoc """
  The remote HQ page: teams, the profiles a team can run with their health and
  capacity, and the sessions on the plane — with this machine's local sessions
  in the same list, labelled, so switching between the two is one keypress
  rather than two programs.

  It holds page state and answers keys; the TUI server owns the process and the
  frame, exactly like the settings, observer and sessions pages. Everything it
  knows comes from `Troupe.Client`, so it works against a plane, against
  `FakeRemote`, and (with no teams and no capacity) against a local-only
  machine.

  When the plane is unreachable the page still renders: the sessions already
  attached keep streaming, the list shows what the last call returned, and a
  banner says that creating and activating are the things that will not work
  (Decision 78).
  """

  alias ExRatatui.Layout
  alias ExRatatui.Layout.Rect
  alias ExRatatui.Text.{Line, Span}
  alias ExRatatui.Widgets.{Block, List, Paragraph}
  alias Troupe.Client
  alias Troupe.Protocol.Words
  alias Troupe.UI.TUI.{Model, Theme, View}

  @type column :: :inbox | :teams | :profiles | :sessions

  @type t :: %{
          origin: Client.origin() | nil,
          workspace: String.t(),
          teams: [map()],
          profiles: [map()],
          sessions: [Client.summary()],
          column: column(),
          cursors: %{column() => non_neg_integer()},
          status: map(),
          error: String.t() | nil,
          invitations: [map()],
          shared: non_neg_integer(),
          archived: boolean()
        }

  @doc "Opens HQ against a plane (or nothing, for a local-only machine)."
  @spec open(Client.origin() | nil, String.t()) :: t()
  def open(origin, workspace) do
    %{
      origin: origin,
      workspace: workspace,
      teams: [],
      profiles: [],
      sessions: [],
      column: :sessions,
      cursors: %{teams: 0, profiles: 0, sessions: 0},
      status: status(origin),
      error: nil,
      invitations: [],
      shared: 0,
      archived: false
    }
    |> load_teams()
    |> reload()
  end

  @doc "Reloads profiles and sessions for the selected team, and the plane's status."
  @spec reload(t()) :: t()
  def reload(hq) do
    hq = %{hq | status: status(hq.origin)}
    team = selected_team(hq)

    hq
    |> load_profiles(team)
    |> load_sessions(team)
    |> load_inbox()
  end

  @doc "The row the cursor is on in a column."
  @spec selected(t(), column()) :: map() | nil
  def selected(hq, :inbox), do: Enum.at(inbox(hq), cursor(hq, :inbox))
  def selected(hq, :teams), do: Enum.at(hq.teams, cursor(hq, :teams))
  def selected(hq, :profiles), do: Enum.at(hq.profiles, cursor(hq, :profiles))
  def selected(hq, :sessions), do: Enum.at(hq.sessions, cursor(hq, :sessions))

  @spec selected_team(t()) :: String.t() | nil
  def selected_team(hq) do
    case selected(hq, :teams) do
      %{id: id} -> id
      _ -> nil
    end
  end

  @doc "Whether the plane is answering. A local-only HQ is always up."
  @spec up?(t()) :: boolean()
  def up?(%{status: %{up?: up?}}), do: up?
  def up?(_hq), do: false

  ## Keys

  @doc """
  Handles a key. Returns `{:ok, hq}`, `{:open, hq, session_id}` when a session
  was attached and should take the screen, `{:artifacts, hq}` for the artifacts shared with
  the person, `{:new_session, hq, profile}` for `n`, which is `/new`'s screen on the
  platform on the profile selected here, or `:close`.
  """
  @spec key(t(), map()) ::
          {:ok, t()}
          | {:open, t(), String.t()}
          | {:artifacts, t()}
          | {:new_session, t(), String.t() | nil}
          | :close
  def key(_hq, %{code: "esc"}), do: :close

  def key(hq, %{code: code}) when code in ["tab", "right", "l"],
    do: {:ok, %{hq | column: next_column(hq, 1)}}

  def key(hq, %{code: code}) when code in ["left", "h"],
    do: {:ok, %{hq | column: next_column(hq, -1)}}

  def key(hq, %{code: code}) when code in ["up", "k"], do: {:ok, move(hq, -1)}
  def key(hq, %{code: code}) when code in ["down", "j"], do: {:ok, move(hq, 1)}
  def key(hq, %{code: "r"}), do: {:ok, reload(hq)}
  def key(hq, %{code: "n"}), do: {:new_session, hq, selected_profile(hq)}

  # `a` turns the sessions column to the archived ones and back: they are left out of it
  # otherwise, for everyone who can see them.
  def key(hq, %{code: "a"}) do
    # The other list's rows are not kept for a plane that does not answer.
    hq =
      hq
      |> Map.put(:archived, not archived?(hq))
      |> Map.merge(%{sessions: [], cursors: Map.put(hq.cursors, :sessions, 0)})

    {:ok, load_sessions(hq, selected_team(hq))}
  end

  def key(hq, %{code: "enter"}) do
    case hq.column do
      :inbox -> open_inbox(hq)
      :teams -> {:ok, reload(hq)}
      :profiles -> {:ok, %{hq | column: :sessions}}
      :sessions -> open_selected(hq)
    end
  end

  def key(hq, _key), do: {:ok, hq}

  @doc "Applies a fleet `summary` notification to the list without a round trip."
  @spec summary(t(), String.t(), map()) :: t()
  def summary(hq, session_id, diff) when is_binary(session_id) do
    sessions =
      Enum.map(hq.sessions, fn session ->
        if session.id == session_id, do: merge_diff(session, diff), else: session
      end)

    %{hq | sessions: sessions}
  end

  def summary(hq, _session_id, _diff), do: hq

  ## Rendering

  @doc "Renders the page into `rect`."
  @spec render(t(), Rect.t(), map()) :: [{term(), Rect.t()}]
  def render(hq, rect, state) do
    {header, rect} = header(hq, rect, state)
    {banner, rect} = banner(hq, rect)

    header ++ banner ++ inbox_box(hq, rect, state)
  end

  defp inbox_box(hq, rect, state) do
    case inbox(hq) do
      [] ->
        columns(hq, rect, state)

      lines ->
        [box, rest] =
          Layout.split(rect, :vertical, [{:length, min(length(lines), 4) + 2}, {:fill, 1}])

        [{inbox_list(hq), box} | columns(hq, rest, state)]
    end
  end

  @doc "The line under the page that says what the keys do."
  @spec footer(t()) :: String.t()
  def footer(hq) do
    archived = if archived?(hq), do: "a the rest", else: "a archived"

    " HQ — ↑↓ move · ←/→/Tab column · Enter opens · n new session · #{archived} · " <>
      "r refresh · Esc back "
  end

  # A page made before archiving was listed has no `archived`.
  defp archived?(hq), do: Map.get(hq, :archived, false)

  # The lockup over the page — the mask, the word, where this HQ looks and what waits on
  # you — when the page is tall enough to give it the rows; on a short terminal the
  # lists need them more.
  defp header(hq, rect, state) do
    {mask_w, mask_h} = Theme.mask_size(:small)

    if rect.height >= 3 * (mask_h + 1) and rect.width >= mask_w + 30 do
      [top, rest] = Layout.split(rect, :vertical, [{:length, mask_h + 1}, {:fill, 1}])

      [mark, words] =
        Layout.split(top, :horizontal, [{:length, mask_w + 2}, {:fill, 1}])

      mask = Theme.mask(:small, Map.get(state, :theme) || Theme.current())

      {[{%Paragraph{text: mask, alignment: :center}, mark}, {%Paragraph{text: lockup(hq)}, words}],
       rest}
    else
      {[], rect}
    end
  end

  defp lockup(hq) do
    waiting = Enum.count(hq.sessions, &View.needs_you?/1)

    where =
      case hq.origin do
        {:remote, plane} -> "HQ · " <> plane
        _ -> "HQ · this computer"
      end

    count = "#{length(hq.sessions)} session(s)"

    [
      Line.new([Span.new("troupe", style: Theme.style(nil, [:bold]))]),
      Line.new([Span.new(where, style: Theme.style(:muted))]),
      Line.new([]),
      Line.new(
        [Span.new(count, style: Theme.style(:muted))] ++
          if(waiting > 0,
            do: [Span.new(" · #{waiting} need you", style: Theme.style(:needs_you, [:bold]))],
            else: []
          )
      )
    ]
  end

  defp banner(hq, rect) do
    cond do
      not up?(hq) ->
        [line, rest] = Layout.split(rect, :vertical, [{:length, 1}, {:fill, 1}])
        {[{%Paragraph{text: banner_text(hq), style: Theme.style(:offline, [:bold])}, line}], rest}

      # A newer version the plane recommends is one quiet line with what to run, never
      # the warning above (Decision 874).
      is_binary(suggest(hq)) ->
        [line, rest] = Layout.split(rect, :vertical, [{:length, 1}, {:fill, 1}])
        {[{%Paragraph{text: suggest(hq), style: Theme.style(:muted)}, line}], rest}

      # What the last thing asked here answered, where it was not done.
      is_binary(hq.error) ->
        [line, rest] = Layout.split(rect, :vertical, [{:length, 1}, {:fill, 1}])
        {[{%Paragraph{text: hq.error, style: Theme.style(:muted)}, line}], rest}

      true ->
        {[], rect}
    end
  end

  defp suggest(%{status: %{suggest: line}}), do: line
  defp suggest(_hq), do: nil

  # A plane that does not serve this version is not unreachable, and saying so would send
  # somebody to check their network: it says what to run instead (Decision 868).
  defp banner_text(%{status: %{update_required: sentence}}) when is_binary(sentence),
    do: "⚠ " <> sentence

  defp banner_text(hq) do
    "⚠ the plane is unreachable — attached sessions keep streaming; " <>
      "creating and activating sessions are unavailable" <> reason(hq)
  end

  defp reason(%{error: error}) when is_binary(error), do: " (#{error})"

  defp reason(%{status: %{error: error}}) when error not in [nil, :not_started],
    do: " (#{inspect(error)})"

  defp reason(_hq), do: ""

  defp columns(hq, rect, state) do
    [teams_rect, profiles_rect, sessions_rect] =
      Layout.split(rect, :horizontal, [{:fill, 2}, {:fill, 3}, {:fill, 5}])

    [
      {team_list(hq), teams_rect},
      {profile_list(hq), profiles_rect},
      {session_list(hq, state), sessions_rect}
    ]
  end

  defp team_list(hq) do
    items = Enum.map(hq.teams, & &1.name)

    %List{
      items: if(items == [], do: ["(no teams)"], else: items),
      selected: if(hq.teams == [], do: nil, else: cursor(hq, :teams)),
      highlight_symbol: "▸ ",
      highlight_style: highlight(hq, :teams),
      block: %Block{title: " teams ", borders: [:all], border_style: border(hq, :teams)}
    }
  end

  defp profile_list(hq) do
    items =
      Enum.map(hq.profiles, fn profile ->
        String.trim_trailing(
          String.pad_trailing(profile.name, 14) <>
            String.pad_trailing(to_string(profile.health), 10) <> capacity(profile.capacity)
        )
      end)

    %List{
      items: if(items == [], do: ["(no profiles)"], else: items),
      selected: if(hq.profiles == [], do: nil, else: cursor(hq, :profiles)),
      highlight_symbol: "▸ ",
      highlight_style: highlight(hq, :profiles),
      block: %Block{
        title: " profiles — health · capacity ",
        borders: [:all],
        border_style: border(hq, :profiles)
      }
    }
  end

  defp capacity(%{free: free, total: total}) when is_integer(free) and is_integer(total),
    do: "#{free}/#{total} free"

  defp capacity(_capacity), do: ""

  defp session_list(hq, state) do
    items = Enum.map(hq.sessions, &session_line(&1, state))

    %List{
      items: if(items == [], do: [empty_sessions(hq)], else: items),
      selected: if(hq.sessions == [], do: nil, else: cursor(hq, :sessions)),
      highlight_symbol: "▸ ",
      highlight_style: highlight(hq, :sessions),
      block: %Block{
        title:
          if(archived?(hq),
            do: " archived sessions — remote and local ",
            else: " sessions — remote and local "
          ),
        borders: [:all],
        border_style: border(hq, :sessions)
      }
    }
  end

  defp empty_sessions(hq),
    do: if(archived?(hq), do: "(no archived sessions)", else: "(no sessions)")

  # Where a session lives is the first thing on its row, not a footnote: a list
  # that mixes the two has to say which is which at a glance.
  defp session_line(session, state) do
    marker = if session.id == state.session_id, do: "●", else: " "

    [
      marker,
      String.pad_trailing(label(session), 8),
      String.pad_trailing(state_word(session), 10),
      String.pad_trailing(to_string(session.profile || "—"), 10),
      String.pad_trailing(
        to_string(session.team || Map.get(session, :owner_name) || session.owner || ""),
        10
      ),
      kept_title(session)
    ]
    |> Enum.join(" ")
    |> String.trim_trailing()
    |> then(fn text ->
      # A session waiting on a person is found from across the room.
      if View.needs_you?(session),
        do: Line.new([Span.new(text, style: Theme.style(:needs_you))]),
        else: text
    end)
  end

  # A laptop's session offered for steering (root #58) is on a laptop, not the plane.
  defp label(%{kind: "remote"}), do: "laptop"
  defp label(%{origin: {:remote, _plane}}), do: "remote"
  defp label(_session), do: "local"

  # `erasure_pending` (root Decision 756) in the column's width; its title says it whole.
  # A laptop's says whether the laptop is there.
  defp state_word(%{kind: "remote", status: "online"}), do: "online"
  defp state_word(%{kind: "remote"}), do: "offline"
  defp state_word(%{state: :erasure_pending}), do: "erasing"
  defp state_word(%{state: state}), do: to_string(state)

  # A private session says so before its title, as the session picker does, and one parked
  # because its agent is gone says that, as the desktop app's list does.
  defp kept_title(session) do
    title = Model.one_line(session.title || session.id)
    parked = if Client.parked?(session), do: Client.parked_tag(), else: ""

    case Enum.reject([View.kept(session), parked], &(&1 == "")) do
      [] -> title
      tags -> "[" <> Enum.join(tags, " · ") <> "] " <> title
    end
  end

  defp highlight(hq, column) do
    if hq.column == column,
      do: Theme.style(:accent, [:bold]),
      else: Theme.style(nil, [:bold])
  end

  defp border(hq, column) do
    if hq.column == column, do: Theme.style(:accent), else: Theme.style(:rail)
  end

  # The profile under HQ's cursor, which `n` starts the new-session screen on.
  defp selected_profile(%{column: :profiles} = hq) do
    case selected(hq, :profiles) do
      %{name: name} -> name
      _none -> nil
    end
  end

  defp selected_profile(_hq), do: nil

  ## Opening

  defp open_selected(hq) do
    case selected(hq, :sessions) do
      nil ->
        {:ok, hq}

      session ->
        # Browsing is always mode `read`: opening a dormant session must not
        # wake it, and the first activating action is what does. A laptop's session
        # offered for steering (root #58) is opened through the relay, by its kind.
        # One of the person's own the team cannot open says so on the status line.
        case Client.open_session(session.origin, session.id, :read,
               kind: session.kind,
               only_me: View.only_you?(session)
             ) do
          {:ok, session_id} -> {:open, %{hq | error: nil}, session_id}
          {:error, reason} -> {:ok, %{hq | error: message(reason)}}
        end
    end
  end

  ## Loading

  defp load_teams(%{origin: nil} = hq), do: hq

  defp load_teams(hq) do
    case Client.teams(hq.origin) do
      {:ok, teams} -> %{hq | teams: teams, error: nil}
      {:error, reason} -> %{hq | error: message(reason)}
    end
  end

  defp load_profiles(%{origin: nil} = hq, _team), do: %{hq | profiles: []}

  defp load_profiles(hq, team) do
    case Client.profiles(hq.origin, team) do
      {:ok, profiles} -> %{hq | profiles: profiles}
      {:error, reason} -> %{hq | error: message(reason)}
    end
  end

  # Remote sessions first, then this machine's own: one list, each row saying
  # where it lives, so a local session is never hidden behind a plane outage.
  defp load_sessions(hq, team) do
    archived = if archived?(hq), do: %{archived: true}, else: %{}

    remote =
      case hq.origin && Client.sessions(hq.origin, Map.put(archived, :team, team)) do
        {:ok, sessions} -> sessions
        _ -> keep_remote(hq)
      end

    local =
      case Client.sessions({:local, hq.workspace}, archived) do
        {:ok, sessions} -> sessions
        _ -> []
      end

    %{hq | sessions: remote ++ local}
  end

  ## What waits for the person: invitations and what is shared with them

  @doc """
  HQ's inbox, one line each: an invitation into a session (root #765), and how many
  artifacts are shared with the person through a link, when any are (root #62).
  """
  @spec inbox(t()) :: [{:invitation, map()} | {:shared, pos_integer()}]
  def inbox(hq) do
    # A page made before these were kept has neither.
    shared = Map.get(hq, :shared, 0)

    Enum.map(Map.get(hq, :invitations, []), &{:invitation, &1}) ++
      if(shared > 0, do: [{:shared, shared}], else: [])
  end

  defp load_inbox(%{origin: nil} = hq), do: hq

  defp load_inbox(hq) do
    invitations =
      case Client.invitations(hq.origin) do
        {:ok, invitations} -> invitations
        {:error, _reason} -> hq.invitations
      end

    shared =
      case Client.artifacts(%{"shared" => true}) do
        {:ok, %{artifacts: rows}} -> Enum.count(rows, &(Client.audience_of(&1) == :shared))
        {:error, _reason} -> hq.shared
      end

    %{hq | invitations: invitations, shared: shared}
  end

  # An invitation opens its session to follow, as Enter on a session does; a private one is
  # read on the invitee's own machine by the desktop app, which holds its key.
  defp open_inbox(hq) do
    case selected(hq, :inbox) do
      {:shared, _n} ->
        {:artifacts, hq}

      {:invitation, %{"kind" => "private"} = invite} ->
        {:ok,
         %{
           hq
           | error:
               "“#{invite["title"] || invite["session_id"]}” is a private session: the desktop app reads it, with its key"
         }}

      {:invitation, invite} ->
        case Client.open_session(hq.origin, invite["session_id"], :read) do
          {:ok, session_id} -> {:open, %{hq | error: nil}, session_id}
          {:error, reason} -> {:ok, %{hq | error: message(reason)}}
        end

      nil ->
        {:ok, hq}
    end
  end

  defp inbox_list(hq) do
    items =
      Enum.map(inbox(hq), fn
        {:invitation, invite} ->
          who = invite["invited_by_name"] || invite["invited_by"] || "someone"
          role = if invite["role"] == "control", do: "steer", else: "follow"

          "✉ #{who} invited you to #{role} “#{Model.one_line(invite["title"] || invite["session_id"] || "")}” · Enter opens it"

        {:shared, n} ->
          "◐ #{Words.count(n, "artifact")} shared with you · Enter opens /artifacts"
      end)

    %List{
      items: items,
      selected: cursor(hq, :inbox),
      highlight_symbol: "▸ ",
      highlight_style: highlight(hq, :inbox),
      block: %Block{title: " for you ", borders: [:all], border_style: border(hq, :inbox)}
    }
  end

  # A plane that stopped answering should not empty the list: what it last said
  # is still the best description of what is out there.
  defp keep_remote(hq), do: Enum.filter(hq.sessions, &match?({:remote, _}, &1.origin))

  defp status(nil), do: %{up?: true, origin: nil, principal: nil, scopes: [], error: nil}
  defp status(origin), do: Client.fleet_status(origin)

  defp merge_diff(session, diff) when is_map(diff) do
    Enum.reduce(diff, session, fn {key, value}, acc ->
      case key do
        "state" -> %{acc | state: state_atom(value)}
        "status" -> %{acc | status: value}
        "title" -> %{acc | title: value}
        "tokens" -> %{acc | tokens: value}
        "cost" -> %{acc | cost: value}
        "updated_at" -> %{acc | updated_at: value}
        _ -> acc
      end
    end)
  end

  defp merge_diff(session, _diff), do: session

  defp state_atom(value) when is_binary(value) do
    case value do
      "active" -> :active
      "dormant" -> :dormant
      "read_only" -> :read_only
      "erasure_pending" -> :erasure_pending
      "erased" -> :erased
      other -> String.to_atom(other)
    end
  end

  defp state_atom(value) when is_atom(value), do: value
  defp state_atom(_value), do: :dormant

  defp cursor(hq, column) do
    count =
      case column do
        :inbox -> length(inbox(hq))
        :teams -> length(hq.teams)
        :profiles -> length(hq.profiles)
        :sessions -> length(hq.sessions)
      end

    min(Map.get(hq.cursors, column, 0), max(count - 1, 0))
  end

  defp move(hq, step) do
    column = hq.column
    next = max(cursor(hq, column) + step, 0)
    hq = %{hq | cursors: Map.put(hq.cursors, column, next)}

    # Moving between teams changes what the other two columns are about.
    if column == :teams, do: reload(hq), else: hq
  end

  # The inbox is a column only while it has a line.
  defp next_column(hq, step) do
    columns =
      if inbox(hq) == [],
        do: [:teams, :profiles, :sessions],
        else: [:inbox, :teams, :profiles, :sessions]

    index = Enum.find_index(columns, &(&1 == hq.column)) || 0
    Enum.at(columns, rem(index + step + length(columns), length(columns)))
  end

  defp message(reason) when is_binary(reason), do: reason
  defp message(reason), do: inspect(reason)
end
