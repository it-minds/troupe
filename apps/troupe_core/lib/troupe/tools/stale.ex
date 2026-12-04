defmodule Troupe.Tools.Stale do
  @moduledoc """
  The agent's writes held to what it read: `write_file` and `edit_file` refuse a file that
  changed since the agent last read or wrote it, as an `fs.upload` that carries the hash it
  read is refused, and say what the file holds now, so the model writes from that.

  `read_file` and each successful write record the hash of the bytes the agent saw
  (`Troupe.Session.Writers`), per agent and per file. A file the agent never read is
  written as it always was. `refuse_stale_writes: false` in the session's configuration, a
  worker profile's `refuseStaleWrites: false` on a pod, turns the check off.
  """

  alias Troupe.{Paths, Tool, Watch, Workspace}
  alias Troupe.Protocol.Digest
  alias Troupe.Session.Writers
  alias Troupe.Tools.Output

  @doc "Record that the agent read `contents` at `resolved`."
  @spec seen(Tool.Ctx.t(), Path.t(), binary()) :: :ok
  def seen(ctx, resolved, contents),
    do: Writers.read(ctx.session_id, ctx.agent_path, resolved, Digest.tagged(contents))

  @doc """
  `:ok` where `contents`, the bytes at `resolved` now, are what the agent last read there
  or it read nothing there; else `{:error, sentence}` with them, as `write/4` refuses.
  """
  @spec check(Tool.Ctx.t(), Path.t(), binary()) :: :ok | {:error, String.t()}
  def check(ctx, resolved, contents) do
    case expected(ctx, resolved, nil) do
      nil -> :ok
      expected -> if Digest.tagged(contents) == expected, do: :ok, else: {:error, changed(ctx, resolved, contents)}
    end
  end

  @doc """
  Write `content` at `resolved` unless the file changed since the agent last read it, or,
  for an edit, since `read`, the bytes the edit itself was made from. The watcher is told
  just before the bytes go to disk. `:ok`, `{:error, sentence}` with the file as it is now
  where it changed, or the `File` error.
  """
  @spec write(Tool.Ctx.t(), Path.t(), binary(), binary() | nil) :: :ok | {:error, term()}
  def write(ctx, resolved, content, read \\ nil) do
    expected = expected(ctx, resolved, read)

    case Paths.write_if(resolved, content, expected,
           write: &in_place/2,
           before: fn -> Watch.expect_write(ctx.watcher, resolved, content) end
         ) do
      {:ok, _previous} ->
        seen(ctx, resolved, content)

      {:error, {:changed, current}} ->
        {:error, changed(ctx, resolved, current)}

      {:error, _reason} = error ->
        error
    end
  end

  defp expected(%{config: %{refuse_stale_writes: false}}, _resolved, _read), do: nil

  defp expected(ctx, resolved, read) do
    Writers.last_read(ctx.session_id, ctx.agent_path, resolved) || (read && Digest.tagged(read))
  end

  # In place, so a file keeps its mode: a script stays executable after an edit.
  defp in_place(path, content) do
    with :ok <- File.mkdir_p(Path.dirname(path)), do: File.write(path, content)
  end

  # What the model is told: the file as it is now where it fits in a tool's output and is
  # text, which then counts as read; else its size and hash, and to read it again. A file
  # that is gone is forgotten, so writing it anew goes ahead.
  defp changed(ctx, resolved, nil) do
    Writers.forget(ctx.session_id, ctx.agent_path, resolved)

    "#{shown(ctx, resolved)} was removed since you last read it, so nothing was written. " <>
      "Look again before you write; write_file makes it anew."
  end

  defp changed(ctx, resolved, current) do
    head =
      "#{shown(ctx, resolved)} changed since you last read it, so nothing was written. " <>
        "It is #{byte_size(current)} bytes now (#{Digest.tagged(current)})"

    if String.valid?(current) and byte_size(current) <= Output.limit(ctx) do
      seen(ctx, resolved, current)
      head <> ", and holds:\n\n" <> current <> "\n\nWrite from this, not from what you read before."
    else
      head <> ". Read it again with read_file before you write."
    end
  end

  defp shown(ctx, resolved), do: Workspace.relative(ctx.workspace, resolved)
end
