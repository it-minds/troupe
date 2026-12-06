// A session's file, read in a dialog that takes the stage rather than the backstage's
// slot, read-only. Its head is the path, the size and when it last changed; its body the
// file as the chat would show it: Markdown rendered, source highlighted with its line
// numbers (the grammars a code frame in the chat is highlighted from), a CSV or TSV as
// written in monospace, any other text as text, and a file that is not text said so. Past
// 1 MiB the first 1 MiB is shown and a line says so. Changing a file is the code editor's,
// beside the list, which Edit in the head opens where there is one.

import { useEffect, useState } from "react";
import type { JSX } from "react";
import { bytes, errorText } from "@troupe/client";
import type { FsEntry, SessionView } from "@troupe/client";
import { Dialog, Loading, When } from "./bits";
import { Markdown, Numbered, extensionOf } from "./Frames";

/** Past this much of a file the viewer shows only the start. */
export const SHOWN_BYTES = 1_048_576;

/** Whether what `fs.read` gave is not text: it holds a NUL, or bytes that did not read as UTF-8. */
export function notText(content: string): boolean {
  return content.includes("\u0000") || content.includes("�");
}

/** How the body is drawn, by the file's name: Markdown, a grammar's source, a table's text as written, or text. */
export type Shown = { as: "markdown" } | { as: "code"; language: string } | { as: "table" } | { as: "text" };

/** The way a file is shown, `grammarOf` naming the chat's grammar for an extension or null for none. */
export function shownAs(path: string, grammarOf: (word: string) => string | null): Shown {
  const ext = (extensionOf(path) ?? "").toLowerCase();
  if (ext === "md" || ext === "markdown") return { as: "markdown" };
  if (ext === "csv" || ext === "tsv") return { as: "table" };
  const language = ext ? grammarOf(ext) : null;
  return language ? { as: "code", language: ext } : { as: "text" };
}

/** The first `limit` bytes of `text` as UTF-8, never a character cut in two. */
function firstBytes(text: string, limit: number): string {
  const encoded = new TextEncoder().encode(text);
  if (encoded.length <= limit) return text;
  return new TextDecoder("utf-8", { fatal: false }).decode(encoded.subarray(0, limit)).replace(/�$/, "");
}

type Read = { content: string; size: number; shown: Shown } | { error: string };

export function FileViewer({
  view,
  entry,
  edit,
  onClose,
}: {
  view: SessionView;
  entry: FsEntry;
  /** Open the file in the code editor instead, where there is one: its word, and what it does. */
  edit?: { label: string; open: () => void } | undefined;
  onClose: () => void;
}): JSX.Element {
  const [read, setRead] = useState<Read | null>(null);
  const isFile = entry.kind === "file";

  useEffect(() => {
    if (!isFile) return;
    let live = true;
    setRead(null);
    Promise.all([view.fsRead(entry.path), import("../grammars")]).then(
      ([file, grammars]) => live && setRead({ content: file.content, size: file.size, shown: shownAs(file.path, grammars.grammarOf) }),
      (e: unknown) => live && setRead({ error: errorText(e) }),
    );
    return () => {
      live = false;
    };
  }, [view, entry.path, isFile]);

  const size = read && "size" in read ? read.size : entry.size;
  const modified = typeof entry.modified === "string" ? entry.modified : null;

  return (
    <Dialog label={entry.name} onClose={onClose} className="file-viewer" scrimClassName="on-stage">
      <header className="file-viewer-head">
        <code className="path" title={entry.path}>
          {entry.path}
        </code>
        <span className="fact">{bytes(size)}</span>
        {modified && <When iso={modified} />}
        {edit && (
          <button type="button" onClick={edit.open}>
            {edit.label}
          </button>
        )}
        <button type="button" onClick={onClose}>
          Close
        </button>
      </header>
      <Body entry={entry} read={read} isFile={isFile} />
    </Dialog>
  );
}

function Body({ entry, read, isFile }: { entry: FsEntry; read: Read | null; isFile: boolean }): JSX.Element {
  if (!isFile) return <NotText size={entry.size} />;
  if (!read) return <Loading what={`Reading ${entry.name}…`} />;
  if ("error" in read) return <p className="note error">{entry.name} could not be read: {read.error}</p>;
  if (notText(read.content)) return <NotText size={read.size} />;
  const cut = read.size > SHOWN_BYTES;
  const text = cut ? firstBytes(read.content, SHOWN_BYTES) : read.content;
  return (
    <div className="file-viewer-body">
      {cut && <p className="note">This file is {bytes(read.size)}: its first 1 MiB is shown.</p>}
      <Drawn text={text} shown={read.shown} />
    </div>
  );
}

function NotText({ size }: { size: number }): JSX.Element {
  return (
    <p className="note">
      This is not a text file. It is {bytes(size)}.
    </p>
  );
}

function Drawn({ text, shown }: { text: string; shown: Shown }): JSX.Element {
  switch (shown.as) {
    case "markdown":
      return (
        <div className="frame prose">
          <Markdown text={text} full />
        </div>
      );
    case "code": {
      const lines = text.replace(/\n$/, "").split("\n").map((line, i): [string, string] => [String(i + 1), line]);
      return (
        <div className="frame">
          <Numbered lines={lines} language={shown.language} full />
        </div>
      );
    }
    default:
      return (
        <div className="frame">
          <pre>{text}</pre>
        </div>
      );
  }
}
