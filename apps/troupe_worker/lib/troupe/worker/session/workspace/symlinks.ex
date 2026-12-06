defmodule Troupe.Worker.Session.Workspace.Symlinks do
  @moduledoc """
  The symlinks in a workspace archive, taken out so the restore can make them itself.

  `:erl_tar.extract/2` refuses a symlink whose target is not a relative path that stays
  below the directory it extracts into, judged from that directory rather than from the
  link's own: `node_modules/.bin/esbuild -> ../esbuild/bin/esbuild`, which npm writes and
  which stays inside the workspace, is refused, and so is every absolute target.
  `:erl_tar.create/2` writes them without a word. So an archive the worker made could not
  be unpacked, and the session it held could not wake.

  `take/1` reads the headers of the tar once, as `:erl_tar` reads them (ustar names with
  their prefix, pax and GNU long names, a pax size), and answers each symlink's name and
  its target as written, with the same tar in which those entries are marked as a type
  `:erl_tar` passes over. Everything else, files, directories, modes, is left for
  `:erl_tar` to unpack as before, in one pass; the links are then made by the caller,
  which decides which of them stay inside the root.

  A tar it cannot read the same way, a header whose checksum is wrong or a size that runs
  past the end, is `:unreadable`, and the caller unpacks it as it is, so `:erl_tar` says
  what is wrong with it.
  """

  import Bitwise

  @block 512
  @end_of_archive <<0::size(@block * 8)>>

  # The type a symlink's header is given so `:erl_tar` passes over it. Not one it knows:
  # an unknown type is not written, and it is not one of the types that carry a name or
  # attributes for the entry after it.
  @passed_over ?Z

  @type link :: {name :: String.t(), target :: String.t()}

  @spec take(binary()) :: {:ok, [link()], binary()} | :unreadable
  def take(tar) when is_binary(tar) do
    case walk(tar, 0, %{}, []) do
      {:ok, []} ->
        {:ok, [], tar}

      {:ok, found} ->
        found = Enum.reverse(found)
        {:ok, Enum.map(found, &elem(&1, 1)), pass_over(tar, found)}

      :unreadable ->
        :unreadable
    end
  rescue
    _malformed in [ArgumentError, MatchError] -> :unreadable
  end

  defp walk(tar, offset, _extra, found) when offset == byte_size(tar), do: {:ok, found}

  defp walk(tar, offset, extra, found) when offset + @block <= byte_size(tar) do
    case binary_part(tar, offset, @block) do
      @end_of_archive ->
        {:ok, found}

      header ->
        case entry(tar, offset, header, extra, found) do
          {:next, next, extra, found} -> walk(tar, next, extra, found)
          :unreadable -> :unreadable
        end
    end
  end

  defp walk(_tar, _offset, _extra, _found), do: :unreadable

  defp entry(tar, offset, header, extra, found) do
    type = :binary.at(header, 156)
    size = size(header, type, extra)
    data_at = offset + @block

    if checksum_ok?(header) and data_at + size <= byte_size(tar) do
      next = data_at + padded(size)
      data = binary_part(tar, data_at, size)

      case type do
        ?x -> {:next, next, Map.merge(extra, pax(data, %{})), found}
        ?L -> {:next, next, Map.put(extra, "path", cstring(data)), found}
        ?K -> {:next, next, Map.put(extra, "linkpath", cstring(data)), found}
        ?2 -> {:next, next, %{}, [{offset, {name(header, extra), target(header, extra)}} | found]}
        _other -> {:next, next, %{}, found}
      end
    else
      :unreadable
    end
  end

  # A pax size counts for the entry it precedes, never for a header that only carries
  # names or attributes.
  defp size(header, type, extra) do
    case extra do
      %{"size" => size} when type not in [?x, ?g, ?L, ?K] -> String.to_integer(size)
      _ -> numeric(binary_part(header, 124, 12))
    end
  end

  defp name(_header, %{"path" => path}), do: path
  defp name(header, _extra), do: join(prefix(header), cstring(binary_part(header, 0, 100)))

  defp target(_header, %{"linkpath" => path}), do: path
  defp target(header, _extra), do: cstring(binary_part(header, 157, 100))

  # Only the POSIX ustar format has a prefix, 131 bytes long in star's variant of it; a
  # GNU header keeps other things in those bytes.
  defp prefix(header) do
    case {binary_part(header, 257, 6), binary_part(header, 508, 4)} do
      {"ustar\0", "tar\0"} -> cstring(binary_part(header, 345, 131))
      {"ustar\0", _} -> cstring(binary_part(header, 345, 155))
      _other -> ""
    end
  end

  defp join("", name), do: name
  defp join(prefix, name), do: prefix <> "/" <> name

  # "<length> <key>=<value>\n", over and over.
  defp pax(<<>>, acc), do: acc

  defp pax(data, acc) do
    [length, _] = String.split(data, " ", parts: 2)
    length = String.to_integer(length)
    <<record::binary-size(^length), rest::binary>> = data
    [_length, pair] = record |> String.trim_trailing("\n") |> String.split(" ", parts: 2)
    [key, value] = String.split(pair, "=", parts: 2)
    pax(rest, Map.put(acc, key, value))
  end

  defp cstring(field), do: field |> :binary.split(<<0>>) |> hd()

  # Octal digits padded with spaces or NULs, or base-256 when the top bit is set.
  defp numeric(<<first, _::binary>> = field) when (first &&& 0x80) != 0 do
    bits = bit_size(field) - 1
    <<_flag::1, value::size(^bits)>> = field
    value
  end

  defp numeric(field) do
    case field |> String.replace(<<0>>, "") |> String.trim() do
      "" -> 0
      digits -> String.to_integer(digits, 8)
    end
  end

  defp padded(size), do: div(size + @block - 1, @block) * @block

  defp checksum_ok?(header) do
    stored = numeric(binary_part(header, 148, 8))
    stored == checksum(header, :unsigned) or stored == checksum(header, :signed)
  end

  defp checksum(header, kind) do
    <<before::binary-148, _field::binary-8, rest::binary>> = header

    for <<byte <- before <> "        " <> rest>>, reduce: 0 do
      sum when kind == :signed and byte > 127 -> sum + byte - 256
      sum -> sum + byte
    end
  end

  # One copy of the tar, whatever the number of links: the pieces between the marked
  # headers are taken as they are and joined once.
  defp pass_over(tar, found) do
    {pieces, from} =
      Enum.reduce(found, {[], 0}, fn {offset, _link}, {pieces, from} ->
        header = binary_part(tar, offset, @block)
        <<head::binary-156, _type, tail::binary>> = header
        marked = with_checksum(<<head::binary, @passed_over, tail::binary>>)
        {[marked, binary_part(tar, from, offset - from) | pieces], offset + @block}
      end)

    [binary_part(tar, from, byte_size(tar) - from) | pieces]
    |> Enum.reverse()
    |> IO.iodata_to_binary()
  end

  defp with_checksum(header) do
    digits = header |> checksum(:unsigned) |> Integer.to_string(8) |> String.pad_leading(6, "0")
    <<before::binary-148, _field::binary-8, rest::binary>> = header
    <<before::binary, digits::binary, 0, ?\s, rest::binary>>
  end
end
