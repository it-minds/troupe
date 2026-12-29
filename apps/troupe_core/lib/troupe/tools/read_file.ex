defmodule Troupe.Tools.ReadFile do
  @moduledoc """
  Read a file, optionally a line range, with the output capped.

  `scratch:/<name>` is a document on the session's scratchpad, read-only, which is how an
  agent reads back a document a compaction left out for a pointer (Decision 878). The
  description does not say so: the pointer does, where it is needed, and the tools are
  the same on every call.
  """

  @behaviour Troupe.Tool

  alias Troupe.{Config, Scratch, Tool, Workspace}
  alias Troupe.Protocol.{Digest, Words}
  alias Troupe.Session.Writers
  alias Troupe.Tools.{Output, OutsideText, Stale}

  @default_limit 2_000

  @impl Troupe.Tool
  def name, do: "read_file"

  @impl Troupe.Tool
  def description do
    """
    Read a file from the workspace. Returns the contents with 1-based line numbers.
    Use `offset` and `limit` for a range; large files are truncated and say so.
    """
  end

  @impl Troupe.Tool
  def schema do
    %{
      "type" => "object",
      "properties" => %{
        "path" => %{"type" => "string", "description" => "Path relative to the workspace root."},
        "offset" => %{"type" => "integer", "description" => "1-based first line to read."},
        "limit" => %{"type" => "integer", "description" => "How many lines to read."}
      },
      "required" => ["path"]
    }
  end

  @impl Troupe.Tool
  def default_permission, do: :auto

  @impl Troupe.Tool
  def run(args, ctx) do
    with {:ok, path} <- Tool.fetch_string(args, "path"),
         {:ok, resolved} <- resolve(path, ctx),
         {:ok, contents} <- read(resolved) do
      # What the agent's next write of the file is held to, a range read as much as a whole.
      :ok = Stale.seen(ctx, resolved, contents)

      # A file that is not text has no lines to number, and its bytes drawn as characters are
      # nothing the model can read: it is named with its size, and the shell works on it.
      if String.valid?(contents) do
        offset = max(Tool.fetch_int(args, "offset", 1), 1)
        limit = max(Tool.fetch_int(args, "limit", @default_limit), 1)
        {:ok, marked(ctx, contents, render(contents, offset, limit, ctx.config))}
      else
        said = "#{path} is not text: #{Words.count(byte_size(contents), "byte")}; use the shell to work on it"
        {:ok, marked(ctx, contents, said)}
      end
    end
  end

  # Bytes this session saved from a tool that returns outside text are read behind the line
  # that says so, under whatever name they are now. It goes on after the cut.
  defp marked(ctx, contents, said) do
    case Writers.outside(ctx.session_id, Digest.tagged(contents)) do
      nil -> said
      tool -> OutsideText.saved_line(tool) <> "\n" <> said
    end
  end

  defp resolve("scratch:" <> _ = path, ctx), do: Scratch.readable(ctx.session_id, path)

  defp resolve(path, ctx),
    do: Workspace.resolve_readable(ctx.workspace, path, Workspace.read_roots(ctx))

  defp read(path) do
    case File.read(path) do
      {:ok, contents} -> {:ok, contents}
      {:error, :enoent} -> {:error, {:enoent, path}}
      {:error, :eisdir} -> {:error, "#{path} is a directory, not a file."}
      {:error, reason} -> {:error, "Could not read #{path}: #{:file.format_error(reason)}"}
    end
  end

  defp render(contents, offset, limit, config) do
    lines = String.split(contents, ~r/\r?\n/)
    total = length(lines)

    selected =
      lines
      |> Enum.drop(offset - 1)
      |> Enum.take(limit)
      |> Enum.with_index(offset)
      |> Enum.map_join("\n", fn {line, number} -> "#{number}\t#{line}" end)

    body = Output.cap(selected, cap(config))
    shown_to = min(offset + limit - 1, total)

    if offset > 1 or shown_to < total do
      "(lines #{offset}-#{shown_to} of #{total})\n" <> body
    else
      body
    end
  end

  defp cap(nil), do: %Config{}.tool_output_limit
  defp cap(config), do: config.tool_output_limit
end
