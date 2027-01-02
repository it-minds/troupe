defmodule Troupe.Tools.SaveAnswer do
  @moduledoc """
  An MCP tool's answer saved to a workspace file instead of handed to the model (#1626).

  Every `mcp.<server>.<tool>` is offered one more optional argument, `save_answer_to`, added
  as a request is built and taken out before the server is called. A server whose own schema
  has an argument of that name keeps it. The call is judged as the MCP tool's and as
  `write_file`'s for the path (`Troupe.Tools`), and what the server answered is written as
  sent: its one file, else its text, else its structured value as JSON. The model is given
  the path, the size and the first lines, and the log keeps those and `saved`, never the
  answer.
  """

  alias Troupe.Agent.Definition
  alias Troupe.MCP
  alias Troupe.Protocol.{Digest, Text, Words}
  alias Troupe.Session.Writers
  alias Troupe.Tool.Ctx
  alias Troupe.Tools.{Output, Stale}
  alias Troupe.Workspace

  @argument "save_answer_to"
  @description "Save the answer to this workspace file; you get its size and first lines " <>
                 "instead. For data you would only copy to a file."
  # The most one file of an artifact may hold and the most a client can open: a larger file
  # would be one nobody could look at or publish.
  @limit 16 * 1024 * 1024
  @preview_lines 20
  @preview_bytes 2_048
  @uri_bytes 200

  @typedoc "Where a call's answer goes: what `Ctx.save_to` holds."
  @type save_to :: %{
          path: String.t(),
          resolved: Path.t(),
          tool: String.t(),
          outside: boolean()
        }

  @doc "The argument a model names the file in."
  @spec argument() :: String.t()
  def argument, do: @argument

  @doc """
  A tool's schema as the provider is sent it: with `save_answer_to` added for an MCP tool,
  and as it was for any other tool, for an agent that may not write files, and for a server
  that has an argument of that name. It goes by the tool's name, so a tool held across a
  restart gives the same bytes as a live one.
  """
  @spec schema(String.t(), map(), Definition.t()) :: map()
  def schema(name, schema, %Definition{} = definition) do
    if MCP.server_of(name) && Definition.permission(definition, "write_file", :ask) != :deny &&
         room?(schema) do
      property = %{"type" => "string", "description" => @description}

      schema
      |> Map.put_new("type", "object")
      |> Map.update("properties", %{@argument => property}, &Map.put(&1, @argument, property))
    else
      schema
    end
  end

  # Room for ours: the schema's `properties` absent, or a map without the name.
  defp room?(%{"properties" => %{} = properties}), do: not Map.has_key?(properties, @argument)
  defp room?(%{"properties" => _other}), do: false
  defp room?(%{}), do: true
  defp room?(_schema), do: false

  # The server's own argument of the name, which goes to it untouched.
  defp owns?(%{"properties" => %{} = properties}), do: Map.has_key?(properties, @argument)
  defp owns?(_schema), do: false

  @doc """
  The path `args` ask an MCP tool's answer to be saved to, or `nil` where they ask for none
  that can be judged: not an MCP tool, the server's own argument, or a value that is no path.
  """
  @spec path(Troupe.Tool.handle(), map()) :: String.t() | nil
  def path(%MCP.Tool{schema: schema}, %{@argument => path})
      when is_binary(path) and path != "" do
    if owns?(schema), do: nil, else: path
  end

  def path(_tool, _args), do: nil

  @doc """
  A call's arguments without ours and, where it asks for a save, where the answer goes, or
  why it cannot go there. The path is resolved as `write_file` resolves it, and a file that
  changed since the agent read it is refused, before anybody is asked or the server called.
  """
  @spec take(Troupe.Tool.handle(), map(), Ctx.t()) ::
          {:ok, map(), save_to() | nil} | {:error, term()}
  def take(%MCP.Tool{} = tool, %{@argument => _} = args, %Ctx{} = ctx) do
    if owns?(tool.schema),
      do: {:ok, args, nil},
      else: taken(tool, Map.pop(args, @argument), ctx)
  end

  def take(_tool, args, _ctx), do: {:ok, args, nil}

  defp taken(_tool, {nil, rest}, _ctx), do: {:ok, rest, nil}

  defp taken(tool, {path, rest}, ctx) when is_binary(path) and path != "" do
    with {:ok, save_to} <- destination(tool, path, ctx), do: {:ok, rest, save_to}
  end

  defp taken(_tool, _other, _ctx),
    do: {:error, {:invalid_args, "#{@argument} is a workspace path"}}

  defp destination(tool, path, ctx) do
    with {:ok, resolved} <- Workspace.resolve(ctx.workspace, path, :write),
         :ok <- writable(path, resolved, ctx) do
      relative = ctx.workspace |> Workspace.relative(resolved) |> String.replace("\\", "/")
      {:ok, %{path: relative, resolved: resolved, tool: tool.name, outside: tool.outside}}
    end
  end

  defp writable(path, resolved, ctx) do
    if File.dir?(resolved),
      do: {:error, "#{path} is a directory, not a file."},
      else: unchanged(resolved, ctx)
  end

  # A file there now is one the agent may write over only as it last read it.
  defp unchanged(resolved, ctx) do
    case File.read(resolved) do
      {:ok, contents} -> Stale.check(ctx, resolved, contents)
      {:error, _none} -> :ok
    end
  end

  @doc """
  What a call with a save answers, from the raw result of the server: the file written and
  what the model is told, or why nothing was written. A failed call, one the server answered
  with `isError`, and one Troupe answered for the server itself write nothing.
  """
  @spec deliver({:ok, term()} | {:said, String.t()} | {:error, String.t()}, Ctx.t()) ::
          Troupe.Tool.result()
  def deliver({:said, text}, ctx), do: Output.cap_result({:ok, text}, ctx)
  def deliver({:error, text}, ctx), do: Output.cap_result({:error, text}, ctx)

  def deliver({:ok, %{"isError" => true} = result}, ctx),
    do: Output.cap_result({:error, MCP.Tool.failure_text(result)}, ctx)

  def deliver({:ok, result}, %Ctx{save_to: save_to} = ctx) do
    case answer(result, save_to) do
      {:ok, bytes, said} -> write(bytes, said, ctx)
      {:error, sentence} -> {:error, {:not_saved, sentence}}
    end
  end

  # -- what is written ---------------------------------------------------------------

  # The bytes to write and what was said beside them, or why there are none.
  defp answer(result, save_to) do
    blocks =
      case result do
        %{"content" => blocks} when is_list(blocks) -> blocks
        _none -> []
      end

    texts = for %{"type" => "text", "text" => text} when is_binary(text) <- blocks, do: text

    case Enum.flat_map(blocks, &file/1) do
      [] -> from_text(result, texts, blocks, save_to)
      [one] -> from_file(one, texts, save_to)
      several -> {:error, several(save_to, length(several))}
    end
  end

  # A block that holds a file of its own: its text, or its base64.
  defp file(%{"type" => "resource", "resource" => %{"text" => text}}) when is_binary(text),
    do: [{:text, text}]

  defp file(%{"type" => "resource", "resource" => %{"blob" => blob}}), do: [{:base64, blob}]

  defp file(%{"type" => type, "data" => data}) when type in ["image", "audio"],
    do: [{:base64, data}]

  defp file(_block), do: []

  defp from_text(result, [], blocks, save_to) do
    case result do
      %{"structuredContent" => value} when not is_nil(value) ->
        within(Jason.encode!(value), "", save_to)

      _none ->
        {:error, nothing(blocks, save_to)}
    end
  end

  # The protocol has a server send the same data in `structuredContent` too: the text wins.
  defp from_text(_result, texts, _blocks, save_to),
    do: within(Enum.join(texts, "\n"), "", save_to)

  defp from_file({:text, text}, texts, save_to), do: within(text, Enum.join(texts, "\n"), save_to)

  defp from_file({:base64, data}, texts, save_to) when is_binary(data) do
    # The size is worked out from the encoded length before anything is decoded.
    case decoded_size(data) do
      size when size > @limit ->
        {:error, too_large(save_to, size)}

      _fits ->
        case Base.decode64(data, ignore: :whitespace, padding: false) do
          {:ok, bytes} -> within(bytes, Enum.join(texts, "\n"), save_to)
          :error -> {:error, undecodable(save_to)}
        end
    end
  end

  defp from_file({:base64, _not_text}, _texts, save_to), do: {:error, undecodable(save_to)}

  defp decoded_size(data) do
    size = byte_size(data)

    padding =
      cond do
        String.ends_with?(data, "==") -> 2
        String.ends_with?(data, "=") -> 1
        true -> 0
      end

    div(size * 3, 4) - padding
  end

  defp within(bytes, said, save_to) do
    if byte_size(bytes) > @limit,
      do: {:error, too_large(save_to, byte_size(bytes))},
      else: {:ok, bytes, said}
  end

  # -- the refusals -------------------------------------------------------------------

  defp too_large(%{tool: tool, path: path}, size),
    do:
      "#{tool} answered #{Words.size(size)}, more than the #{Words.size(@limit)} a call may " <>
        "save, so nothing was written to #{path}. The call ran. Ask the tool for less: a " <>
        "filter, a page or fewer fields."

  defp several(%{tool: tool, path: path}, count),
    do:
      "#{tool} answered with #{count} files and a call saves one, so nothing was written to " <>
        "#{path}. The call ran. Ask for one at a time."

  defp undecodable(%{tool: tool, path: path}),
    do:
      "#{tool} answered with a file that could not be decoded, so nothing was written to " <>
        "#{path}. The call ran."

  defp nothing(blocks, %{tool: tool, path: path, outside: outside?}) do
    base =
      "#{tool} answered with nothing to save, so nothing was written to #{path}. The call ran."

    # The link is the server's text, so a tool marked as returning outside text keeps it out.
    case Enum.find(
           blocks,
           &match?(%{"type" => "resource_link", "uri" => uri} when is_binary(uri), &1)
         ) do
      %{"uri" => uri} when not outside? ->
        base <> " It named #{Text.cut(uri, @uri_bytes)} instead."

      _none ->
        base
    end
  end

  # -- writing it ----------------------------------------------------------------------

  defp write(bytes, said, %Ctx{save_to: save_to} = ctx) do
    hash = Digest.tagged(bytes)

    # Before the bytes are there to be read, so no read can fall between.
    if save_to.outside, do: :ok = Writers.saved(ctx.session_id, hash, save_to.tool)

    case Stale.write(ctx, save_to.resolved, bytes) do
      :ok ->
        lines = if String.valid?(bytes), do: lines(bytes)

        {:ok, told(save_to.path, bytes, lines, said, ctx),
         %{fields: %{"saved" => saved(save_to, bytes, hash, lines)}}}

      {:error, reason} ->
        reason = if is_binary(reason), do: reason, else: to_string(:file.format_error(reason))

        {:error,
         {:not_saved, "#{save_to.tool} answered, and the answer was not saved: #{reason}"}}
    end
  end

  defp saved(save_to, bytes, hash, lines) do
    %{"path" => save_to.path, "bytes" => byte_size(bytes), "hash" => hash}
    |> then(&if(lines, do: Map.put(&1, "lines", length(lines)), else: &1))
    |> then(&if(save_to.outside, do: Map.put(&1, "outside", true), else: &1))
  end

  # The lines of the file, without the empty one after a final newline.
  defp lines(""), do: []

  defp lines(text) do
    all = String.split(text, "\n")
    if String.ends_with?(text, "\n"), do: Enum.drop(all, -1), else: all
  end

  defp told(path, bytes, nil, said, ctx),
    do: also("Saved the answer to #{path}: #{Words.size(byte_size(bytes))}.", said, ctx)

  defp told(path, bytes, lines, said, ctx) do
    count = length(lines)

    head =
      "Saved the answer to #{path}: #{Words.thousands(count)} #{Words.plural(count, "line")}, " <>
        "#{Words.size(byte_size(bytes))}."

    also(head <> preview(lines), said, ctx)
  end

  defp preview([]), do: ""

  defp preview(lines) do
    whole = Enum.join(lines, "\n")

    shown =
      lines
      |> Enum.take(@preview_lines)
      |> Enum.join("\n")
      |> Text.cut(@preview_bytes)

    rest = if shown == whole, do: "", else: "\n\nThe rest is in the file."
    " It begins:\n\n" <> shown <> rest
  end

  defp also(told, "", _ctx), do: told

  defp also(told, said, ctx),
    do: told <> "\n\nThe tool also said:\n\n" <> Output.cap(said, Output.limit(ctx), ctx)
end
