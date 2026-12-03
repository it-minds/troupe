defmodule Troupe.UI.TUI.NotificationsPage do
  @moduledoc """
  `/notifications`: what the person chose to be told of and where, read from the plane
  (`Troupe.Client.notification_choices/1`), in a frame drawn as `/profiles` draws its own.

  First the line that says where it is changed: the Notifications page of the desktop app
  or the web app, which keeps it with the account. Then the matrix: one row per event, one
  column per channel the person may choose, each `on` or `off`. Where the columns do not fit
  the frame, each channel is a block of its own with its five events under it, so nothing
  is cut. Last, each channel in words: an app, the browsers, a chat channel of the
  organisation's or a team's, or one of the person's own with its host, and `gone` where it
  is.

  Read-only: no key changes a choice. ↑↓, PgUp/PgDn, Home/End and the wheel scroll; `r`
  reads it again; Esc or `q` closes. Local only, no sign-in and a plane from before
  `me.notifications` are each a sentence in the frame.
  """

  alias ExRatatui.Layout
  alias ExRatatui.Layout.Rect
  alias ExRatatui.Text.{Line, Span}
  alias ExRatatui.Widgets.{Block, Paragraph}
  alias Troupe.Client
  alias Troupe.UI.TUI.Theme

  @pointer "Read here. You change it on the Notifications page of the Troupe desktop app or " <>
             "web app, which keeps it with your account; this terminal tells nobody anything " <>
             "with Troupe closed."

  @type t :: %{
          choices: map() | nil,
          error: String.t() | nil,
          scroll: non_neg_integer(),
          status: String.t() | nil
        }

  @doc "The page, read now from the plane this machine is signed in to."
  @spec open() :: t()
  def open, do: load(%{choices: nil, error: nil, scroll: 0, status: nil})

  @doc "Reads the choices again."
  @spec load(t()) :: t()
  def load(page) do
    case Client.notification_choices() do
      {:ok, choices} -> %{page | choices: choices, error: nil}
      {:error, reason} -> %{page | choices: nil, error: Client.notification_refusal(reason)}
    end
  end

  ## Keys

  @doc "Answers a key: `{:ok, page}`, or `:close` for Esc or `q`."
  @spec key(t(), map()) :: {:ok, t()} | :close
  def key(_page, %{code: code}) when code in ["esc", "q"], do: :close
  def key(page, %{code: "r"}), do: {:ok, %{load(page) | status: "read again"}}
  def key(page, %{code: code}), do: {:ok, scroll(page, step(code))}

  @doc "Scrolls by `step` rows, never above the top."
  @spec scroll(t(), integer()) :: t()
  def scroll(page, step), do: %{page | scroll: max(page.scroll + step, 0)}

  defp step(code) when code in ["up", "k"], do: -1
  defp step(code) when code in ["down", "j"], do: 1
  defp step("page_up"), do: -20
  defp step("page_down"), do: 20
  defp step("home"), do: -1_000_000
  defp step("end"), do: 1_000_000
  defp step(_code), do: 0

  ## Rendering

  @doc "The page in `rect`."
  @spec render(t(), Rect.t(), map()) :: [{term(), Rect.t()}]
  def render(page, rect, _state) do
    [body_rect, status_rect] = Layout.split(rect, :vertical, [{:fill, 1}, {:length, 1}])

    [
      {body(page, body_rect), body_rect},
      {%Paragraph{text: page.status || "", style: Theme.style(:muted)}, status_rect}
    ]
  end

  @doc "The line under the page that says what the keys do."
  @spec footer(t()) :: String.t()
  def footer(_page),
    do: " notifications — read-only · ↑↓ PgUp PgDn scroll · r reads again · Esc or q closes "

  @title " notifications — read from your platform "

  defp body(%{error: error}, _rect) when is_binary(error),
    do: %Paragraph{text: error, wrap: true, block: block()}

  defp body(%{choices: choices} = page, rect) do
    width = max(rect.width - 2, 1)
    lines = lines(choices, width)
    top = min(page.scroll, max(length(lines) - max(rect.height - 2, 1), 0))
    %Paragraph{text: lines, scroll: {top, 0}, block: block()}
  end

  defp block, do: %Block{title: @title, borders: [:all], border_type: :double}

  @doc "The page's lines for `width` columns: the pointer, the matrix, the channels."
  @spec lines(map(), pos_integer()) :: [Line.t()]
  def lines(choices, width) do
    pointer = for row <- fold(@pointer, width), do: muted(row)

    pointer ++
      [Line.new([])] ++ matrix(choices, width) ++ [Line.new([])] ++ channels(choices, width)
  end

  # Events by channels where every column fits; else a block per channel.
  defp matrix(%{channels: channels, on: on}, width) do
    first =
      Client.notification_events()
      |> Enum.map(&String.length(Client.notification_event_words(&1)))
      |> Enum.max()

    columns = Enum.map(channels, &max(String.length(&1.label), 3))

    if first + Enum.sum(Enum.map(columns, &(&1 + 2))) <= width do
      head =
        Line.new([
          Span.new(String.pad_trailing("", first)),
          Span.new(
            Enum.map_join(
              Enum.zip(channels, columns),
              &("  " <> String.pad_trailing(elem(&1, 0).label, elem(&1, 1)))
            ),
            style: Theme.style(:accent, [:bold])
          )
        ])

      rows =
        for event <- Client.notification_events() do
          Line.new([
            Span.new(String.pad_trailing(Client.notification_event_words(event), first))
            | for {channel, w} <- Enum.zip(channels, columns) do
                cell(Map.get(on, {event, channel.name}), w)
              end
          ])
        end

      [head | rows]
    else
      Enum.flat_map(channels, fn channel ->
        [Line.new([Span.new(channel.label, style: Theme.style(:accent, [:bold]))])] ++
          for event <- Client.notification_events() do
            Line.new([
              Span.new("  " <> String.pad_trailing(Client.notification_event_words(event), first)),
              cell(Map.get(on, {event, channel.name}), 3)
            ])
          end
      end)
    end
  end

  defp cell(true, w),
    do: Span.new("  " <> String.pad_trailing("on", w), style: Theme.style(:accent))

  defp cell(false, w),
    do: Span.new("  " <> String.pad_trailing("off", w), style: Theme.style(:muted))

  defp cell(nil, w),
    do: Span.new("  " <> String.pad_trailing("—", w), style: Theme.style(:muted, [:dim]))

  defp channels(%{channels: channels}, width) do
    [Line.new([Span.new("Channels", style: Theme.style(:accent, [:bold]))])] ++
      Enum.flat_map(channels, fn channel ->
        gone =
          if channel.state == "gone",
            do: " · gone: nothing is posted to it until it has a new address",
            else: ""

        # Folded with room for the deeper indent its rows after the first take.
        [first | rest] = fold("#{channel.label}  #{channel.where}#{gone}", max(width - 4, 1))
        Enum.map(["  " <> first | Enum.map(rest, &("    " <> &1))], &Line.new([Span.new(&1)]))
      end)
  end

  defp muted(text), do: Line.new([Span.new(text, style: Theme.style(:muted))])

  # A sentence folded at spaces to `width`.
  defp fold(text, width) do
    text
    |> String.split(" ")
    |> Enum.reduce([], fn
      word, [] ->
        [word]

      word, [row | rows] ->
        if String.length(row) + 1 + String.length(word) > width,
          do: [word, row | rows],
          else: [row <> " " <> word | rows]
    end)
    |> Enum.reverse()
  end
end
