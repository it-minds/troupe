defmodule Troupe.UI.TUI.ConnectionsPage do
  @moduledoc """
  `/connections`: every server on the person's profiles that acts as them, whether it is
  connected and since when, and which of their triggers use it, read from the plane
  (`Troupe.Client.connections/0`).

  ↑↓ choose a server; `x` twice removes its connection, every version of it; `r` reads
  again; Esc or `q` closes. A value is never shown, here or anywhere. Servers this computer
  runs keep their own values in its keychain, and `/mcp` is for those.
  """

  alias ExRatatui.Layout
  alias ExRatatui.Layout.Rect
  alias ExRatatui.Text.{Line, Span}
  alias ExRatatui.Widgets.{Block, Paragraph}
  alias Troupe.Client
  alias Troupe.UI.TUI.Theme

  @pointer "The servers on your platform profiles that act as you. /mcp is for the servers this computer runs."

  @type t :: %{
          rows: [map()] | nil,
          error: String.t() | nil,
          cursor: non_neg_integer(),
          armed: String.t() | nil,
          status: String.t() | nil
        }

  @doc "The page, read now from the plane this machine is signed in to."
  @spec open() :: t()
  def open, do: load(%{rows: nil, error: nil, cursor: 0, armed: nil, status: nil})

  @doc "Reads the connections again."
  @spec load(t()) :: t()
  def load(page) do
    case Client.connections() do
      {:ok, rows} ->
        cursor = min(page.cursor, max(length(rows) - 1, 0))
        %{page | rows: rows, error: nil, cursor: cursor, armed: nil}

      {:error, reason} ->
        %{page | rows: nil, error: Client.connection_refusal(reason), armed: nil}
    end
  end

  @doc "Answers a key: `{:ok, page}`, or `:close` for Esc or `q`."
  @spec key(t(), map()) :: {:ok, t()} | :close
  def key(_page, %{code: code}) when code in ["esc", "q"], do: :close
  def key(page, %{code: "r"}), do: {:ok, %{load(page) | status: "read again"}}
  def key(page, %{code: code}) when code in ["up", "k"], do: {:ok, move(page, -1)}
  def key(page, %{code: code}) when code in ["down", "j"], do: {:ok, move(page, 1)}
  def key(page, %{code: "x"}), do: {:ok, remove(page, chosen(page))}
  def key(page, _key), do: {:ok, %{page | armed: nil, status: nil}}

  @doc "Moves the cursor by `step` rows."
  @spec move(t(), integer()) :: t()
  def move(page, step) do
    last = max(length(page.rows || []) - 1, 0)
    %{page | cursor: page.cursor |> Kernel.+(step) |> max(0) |> min(last), armed: nil, status: nil}
  end

  defp chosen(page), do: Enum.at(page.rows || [], page.cursor)

  defp remove(page, %{connected: true} = row) do
    if page.armed == row.slot,
      do: removed(page, row),
      else: %{page | armed: row.slot, status: confirm(row)}
  end

  defp remove(page, _not_connected), do: %{page | armed: nil, status: "nothing to remove"}

  defp removed(page, row) do
    case Client.remove_connection(row.slot) do
      :ok -> %{load(page) | status: "removed your #{row.server} connection"}
      {:error, reason} -> %{page | armed: nil, status: Client.connection_refusal(reason)}
    end
  end

  defp confirm(%{triggers: []} = row),
    do: "x again removes your #{row.server} connection, every version of it"

  defp confirm(row),
    do:
      "x again removes your #{row.server} connection; #{Enum.join(row.triggers, ", ")} will run without it"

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
    do: " connections · ↑↓ choose · x twice removes · r reads again · Esc or q closes "

  defp body(%{error: error}, _rect) when is_binary(error),
    do: %Paragraph{text: error, wrap: true, block: block()}

  defp body(page, rect) do
    height = max(rect.height - 2, 1)
    {lines, at} = lines(page)
    %Paragraph{text: lines, wrap: true, scroll: {max(at - height + 3, 0), 0}, block: block()}
  end

  defp block,
    do: %Block{
      title: " connections — read from your platform ",
      borders: [:all],
      border_type: :double
    }

  # The page's lines, and the line the chosen row starts on.
  defp lines(%{rows: []}),
    do:
      {[
         muted(@pointer),
         Line.new([]),
         Line.new([
           Span.new("No server on your profiles acts as you, so there is nothing to connect.")
         ])
       ], 0}

  defp lines(%{rows: rows, cursor: cursor}) do
    head = [muted(@pointer), Line.new([])]

    {lines, at} =
      rows
      |> Enum.with_index()
      |> Enum.reduce({head, 0}, fn {row, i}, {lines, at} ->
        at = if i == cursor, do: length(lines), else: at
        {lines ++ row_lines(row, i == cursor), at}
      end)

    {lines, at}
  end

  defp row_lines(row, chosen?) do
    state =
      cond do
        not row.connected -> "not connected"
        row.since -> "connected since " <> row.since
        true -> "connected"
      end

    used =
      if row.triggers == [],
        do: "no trigger of yours uses it",
        else: "used by " <> Enum.join(row.triggers, ", ")

    host = if row.host, do: "  " <> row.host, else: ""
    style = if chosen?, do: Theme.style(:accent, [:bold]), else: Theme.style(:accent)

    [
      Line.new([
        Span.new(if(chosen?, do: "▸ ", else: "  ")),
        Span.new(row.server, style: style),
        Span.new(host, style: Theme.style(:muted))
      ]),
      Line.new([Span.new("    #{state} · on #{Enum.join(row.profiles, ", ")} · #{used}")])
    ]
  end

  defp muted(text), do: Line.new([Span.new(text, style: Theme.style(:muted))])
end
