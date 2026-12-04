# Item 4: replace block n of a Y.XmlFragment (the shape y-prosemirror writes) with new
# Markdown, in Elixir, with no Node process. Writes three updates for scripts/verify.mjs:
#
#     mix run --no-start scripts/block_edit.exs <outdir>
#
#   initial.bin  the document as a ProseMirror client would have written it
#   replace.bin  block 1 replaced by the Markdown below, as a diff
#   invalid.bin  a block whose tag the schema does not know, as a diff

[out] = System.argv()
File.mkdir_p!(out)
Application.ensure_all_started(:y_ex)

alias Yex.{XmlElementPrelim, XmlTextPrelim, XmlFragment}

defmodule MiniMarkdown do
  @moduledoc """
  Just enough Markdown to ProseMirror-shaped Y prelims for the spike: ATX headings,
  `- ` bullet items, paragraphs; `**strong**`, `*em*` and `` `code` `` inline.
  Node and mark names are prosemirror-schema-basic's plus prosemirror-schema-list's.
  A real schema layer would derive these from the editor's schema, not hard-code them.
  """
  def blocks(md) do
    md
    |> String.split(~r/\n\s*\n/, trim: true)
    |> Enum.flat_map(&block/1)
  end

  defp block("#" <> _ = s) do
    [_, hashes, rest] = Regex.run(~r/^(#+)\s+(.*)$/s, s)
    [XmlElementPrelim.new("heading", [inline(rest)], %{"level" => String.length(hashes)})]
  end

  defp block("- " <> _ = s) do
    items =
      s
      |> String.split("\n", trim: true)
      |> Enum.map(fn "- " <> item ->
        XmlElementPrelim.new("list_item", [XmlElementPrelim.new("paragraph", [inline(item)])])
      end)

    [XmlElementPrelim.new("bullet_list", items)]
  end

  defp block(s), do: [XmlElementPrelim.new("paragraph", [inline(String.replace(s, "\n", " "))])]

  defp inline(s) do
    ~r/(\*\*[^*]+\*\*|\*[^*]+\*|`[^`]+`)/
    |> Regex.split(s, include_captures: true, trim: true)
    |> Enum.map(fn
      "**" <> rest -> %{insert: String.trim_trailing(rest, "**"), attributes: %{"strong" => %{}}}
      "`" <> rest -> %{insert: String.trim_trailing(rest, "`"), attributes: %{"code" => %{}}}
      "*" <> rest -> %{insert: String.trim_trailing(rest, "*"), attributes: %{"em" => %{}}}
      plain -> %{insert: plain}
    end)
    |> XmlTextPrelim.from()
  end
end

doc = Yex.Doc.with_options(%Yex.Doc.Options{client_id: 7})
frag = Yex.Doc.get_xml_fragment(doc, "prosemirror")

initial = """
# Plan

The first paragraph.

The second paragraph, with **bold** in it.

- one
- two
"""

Yex.Doc.transaction(doc, "seed", fn ->
  initial
  |> MiniMarkdown.blocks()
  |> Enum.with_index()
  |> Enum.each(fn {b, i} -> XmlFragment.insert(frag, i, b) end)
end)

{:ok, initial_update} = Yex.encode_state_as_update(doc)
File.write!(Path.join(out, "initial.bin"), initial_update)
IO.puts("before: " <> XmlFragment.to_string(frag))

# The agent's edit: replace block n with new Markdown, as one transaction.
replace = fn doc, frag, n, md ->
  {:ok, sv} = Yex.encode_state_vector(doc)
  t0 = System.monotonic_time(:microsecond)

  Yex.Doc.transaction(doc, "agent:root", fn ->
    XmlFragment.delete(frag, n, 1)

    md
    |> MiniMarkdown.blocks()
    |> Enum.with_index()
    |> Enum.each(fn {b, i} -> XmlFragment.insert(frag, n + i, b) end)
  end)

  us = System.monotonic_time(:microsecond) - t0
  {:ok, diff} = Yex.encode_state_as_update(doc, sv)
  {diff, us}
end

{diff, us} =
  replace.(doc, frag, 1, """
  ## A new heading

  A paragraph with **strong**, *em* and `code`.

  - three
  """)

File.write!(Path.join(out, "replace.bin"), diff)
IO.puts("after:  " <> XmlFragment.to_string(frag))
IO.puts("replace block 1: #{us} us, diff #{byte_size(diff)} bytes")

{:ok, sv} = Yex.encode_state_vector(doc)

Yex.Doc.transaction(doc, "agent:root", fn ->
  XmlFragment.insert(
    frag,
    0,
    XmlElementPrelim.new("callout", [XmlTextPrelim.from("Not in the schema")])
  )
end)

{:ok, invalid} = Yex.encode_state_as_update(doc, sv)
File.write!(Path.join(out, "invalid.bin"), invalid)
IO.puts("invalid: " <> XmlFragment.to_string(frag))
