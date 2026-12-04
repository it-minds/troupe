defmodule Troupe.UI.TUI.SchedulesPage do
  @moduledoc """
  `/schedules`: the schedules on this computer, read from this machine's daemon
  (`Troupe.Client.Schedules`), in a frame drawn as `/notifications` draws its own.

  Each schedule is its lines: on or off and when it runs next, where it works and what it
  may do unasked, what a run may spend, and how its last run ended with its session. Where
  the daemon does not start at login, the last line says a schedule fires only while the
  daemon is up and how to turn starting at login on.

  ↑↓ choose a schedule; Enter opens the session of its last run; `r` reads them again; Esc
  or `q` closes. They are changed with `troupe schedule` or on the desktop's Schedules page.
  """

  alias ExRatatui.Layout
  alias ExRatatui.Layout.Rect
  alias ExRatatui.Text.{Line, Span}
  alias ExRatatui.Widgets.{Block, Paragraph}
  alias Troupe.Client.Schedules
  alias Troupe.UI.TUI.Theme

  @type t :: %{
          listed: map() | nil,
          error: String.t() | nil,
          cursor: non_neg_integer(),
          status: String.t() | nil,
          call: Schedules.call()
        }

  @doc "The page, read now from this machine's daemon."
  @spec open(Schedules.call()) :: t()
  def open(call \\ &Troupe.Client.Daemon.Link.call/2),
    do: load(%{listed: nil, error: nil, cursor: 0, status: nil, call: call})

  @doc "Reads the schedules again."
  @spec load(t()) :: t()
  def load(page) do
    case Schedules.list(page.call) do
      {:ok, listed} ->
        %{page | listed: listed, error: nil, cursor: min(page.cursor, max(count(listed) - 1, 0))}

      {:error, reason} ->
        %{page | listed: nil, error: "could not list the schedules: " <> reason}
    end
  end

  defp count(%{"schedules" => schedules}), do: length(schedules)
  defp count(_listed), do: 0

  ## Keys

  @doc "Answers a key: `{:ok, page}`, `{:open, session_id}` for Enter, or `:close`."
  @spec key(t(), map()) :: {:ok, t()} | {:open, String.t()} | :close
  def key(_page, %{code: code}) when code in ["esc", "q"], do: :close
  def key(page, %{code: "r"}), do: {:ok, %{load(page) | status: "read again"}}

  def key(%{listed: %{"schedules" => [_ | _] = schedules}} = page, %{code: "enter"}) do
    name = Enum.at(schedules, page.cursor)["name"]

    case Schedules.last_session(page.listed, name) do
      {:ok, sid} -> {:open, sid}
      {:error, sentence} -> {:ok, %{page | status: sentence}}
    end
  end

  def key(page, %{code: code}) when code in ["up", "k"], do: {:ok, move(page, -1)}
  def key(page, %{code: code}) when code in ["down", "j"], do: {:ok, move(page, 1)}
  def key(page, _key), do: {:ok, page}

  @doc "Moves the choice by `step`, within the list."
  @spec move(t(), integer()) :: t()
  def move(page, step),
    do: %{page | cursor: (page.cursor + step) |> min(count(page.listed) - 1) |> max(0), status: nil}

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
    do: " schedules — ↑↓ choose · Enter opens its last run · r reads again · Esc or q closes "

  @title " schedules on this computer "

  defp body(%{error: error}, _rect) when is_binary(error),
    do: %Paragraph{text: error, wrap: true, block: block()}

  defp body(page, rect) do
    {lines, chosen_at} = lines(page, DateTime.utc_now())
    height = max(rect.height - 2, 1)
    top = max(chosen_at + 4 - height, 0)
    %Paragraph{text: lines, scroll: {top, 0}, block: block()}
  end

  defp block, do: %Block{title: @title, borders: [:all], border_type: :double}

  @doc "The page's lines, the chosen schedule's marked, and the row its first line is on."
  @spec lines(t(), DateTime.t()) :: {[Line.t()], non_neg_integer()}
  def lines(%{listed: %{"schedules" => []} = listed}, now),
    do: {Enum.map(Schedules.lines(listed, now), &plain/1), 0}

  def lines(%{listed: %{"schedules" => schedules} = listed} = page, now) do
    {rows, chosen_at} =
      schedules
      |> Enum.with_index()
      |> Enum.reduce({[], 0}, fn {schedule, i}, {rows, at} ->
        [first | rest] = Schedules.schedule_lines(schedule, now)
        chosen? = i == page.cursor
        head = if chosen?, do: chosen("› " <> first), else: plain("  " <> first)

        {rows ++ [head | Enum.map(rest, &plain("  " <> &1))],
         if(chosen?, do: length(rows), else: at)}
      end)

    {rows ++ Enum.map(Schedules.up_line(listed), &muted/1), chosen_at}
  end

  def lines(_page, _now), do: {[], 0}

  defp plain(text), do: Line.new([Span.new(text)])
  defp muted(text), do: Line.new([Span.new(text, style: Theme.style(:muted))])
  defp chosen(text), do: Line.new([Span.new(text, style: Theme.style(:accent, [:bold]))])
end
