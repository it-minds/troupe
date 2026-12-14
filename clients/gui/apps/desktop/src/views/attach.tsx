// What a message carries besides its words, shared by the session's composer and the
// new-session screen (troupe #1595): a picked or dropped file read into an attachment, the
// window-wide drop, the list of what is attached, and the upload of each file into the
// session's workspace before the message goes, in `/upload`'s words.

import { useCallback, useEffect, useState } from "react";
import type { JSX } from "react";
import { UPLOAD_BYTES, base64Of, bytes, errorText } from "@troupe/client";
import type { SessionView } from "@troupe/client";

/** A file, an artifact's file or a folder, attached to the message being written. */
export interface Attachment {
  id: string;
  /** `artifact`: one the server puts into the workspace itself, fetching it from the plane (troupe #920). */
  kind: "file" | "folder" | "artifact";
  /** The name it lands under, `session:/<name>`, the folder's path, or the artifact's title. */
  name: string;
  /** Its text, for a file that is text. */
  content?: string;
  /** The base64 of its bytes, for a file that is not text (troupe #1594). */
  bytes?: string;
  /** The artifact and its version, for an `artifact`. */
  artifact?: { id: string; version: number | undefined };
  /** What it is, in a few words: its size, or the artifact it came from. */
  about: string;
}

let attached = 0;

/** An id for one more attachment, unique for the app's lifetime. */
export function nextAttachmentId(): string {
  return `a${++attached}`;
}

/** What a message carries around a file, the method, the path and the hash: kept clear of the server's limit. */
export const FRAME_BYTES = 4096;

/** What the server the file goes to takes: its message ceiling, and whether it takes `bytes`. */
export interface UploadRoom {
  /** `limits.max_message_bytes`; undefined where the server is not known yet. */
  max: number | undefined;
  /** The server named `fs_upload_bytes` (troupe #1594); true where it is not known yet, and its own refusal says. */
  bytesTaken: boolean;
}

/** The room a view's server gives an upload; with no view yet, any file is read, and the server says. */
export function uploadRoom(view: SessionView | null | undefined): UploadRoom {
  return { max: view?.maxMessageBytes, bytesTaken: view ? view.capabilities[UPLOAD_BYTES] === true : true };
}

/** The room before there is a server: the start screen's, whose session is not made yet (troupe #1595). */
export const anyRoom = (): UploadRoom => ({ max: undefined, bytesTaken: true });

/**
 * What a session made from the start screen with files attached opens with (troupe #1595):
 * the files go into its workspace first, as the chat's do, and the instruction follows as
 * its first input with the lines saying where each landed. The create carried no prompt,
 * since the first turn would start inside it, before the files were there.
 */
export interface Opening {
  files: Attachment[];
  instruction: string;
}

/**
 * A picked or dropped file: its text where it is UTF-8, else the base64 of its bytes, as the
 * terminal client's `/upload` sends them, where the server takes `bytes` (troupe #1594); a
 * server from before it has no spelling for them, and the file is refused. One larger than
 * the server takes in a message is refused unread. Base64 is a third larger than the file, so
 * a file that is not text fits in three quarters of the message's room, and the refusal says
 * that, the file's limit, not the message's.
 */
export async function readAttachment(file: File, { max, bytesTaken }: UploadRoom): Promise<Attachment> {
  const room = max === undefined ? undefined : max - FRAME_BYTES;
  if (room !== undefined && file.size > room) throw new Error(`${file.name} is larger than this session takes in one message (${bytes(max)})`);
  const data = new Uint8Array(await file.arrayBuffer());
  const id = nextAttachmentId();
  const name = baseName(file.name);
  try {
    const content = new TextDecoder("utf-8", { fatal: true }).decode(data);
    return { id, kind: "file", name, content, about: bytes(file.size) };
  } catch {
    if (!bytesTaken) throw new Error(`${file.name} is not UTF-8 text; an upload carries text only`);
    const limit = room === undefined ? undefined : Math.floor((room * 3) / 4);
    if (limit !== undefined && data.length > limit) throw new Error(`${file.name} is larger than this session takes in one upload (${bytes(limit)} for a file that is not text)`);
    return { id, kind: "file", name, bytes: base64Of(data), about: bytes(file.size) };
  }
}

export function baseName(path: string): string {
  return path.split(/[\\/]/).pop() || path;
}

/**
 * The files attached to a message: `attach` reads a picked or dropped list, each refused one
 * said in `error`, and files dragged anywhere onto the window attach while the screen is
 * up, `dragging` while they are over it. `room` is what the server gives an upload, asked
 * when the files are read, since the session's server may not be known when the screen opens.
 */
export function useAttachments(room: () => UploadRoom): {
  files: Attachment[];
  setFiles: (update: (had: Attachment[]) => Attachment[]) => void;
  error: string | null;
  setError: (e: string | null) => void;
  attach: (list: FileList | File[]) => Promise<void>;
  remove: (id: string) => void;
  dragging: boolean;
} {
  const [files, setFiles] = useState<Attachment[]>([]);
  const [error, setError] = useState<string | null>(null);
  const attach = useCallback(
    async (list: FileList | File[]): Promise<void> => {
      setError(null);
      const limits = room();
      const read = await Promise.allSettled([...list].map((f) => readAttachment(f, limits)));
      const ok = read.flatMap((r) => (r.status === "fulfilled" ? [r.value] : []));
      const refused = read.flatMap((r) => (r.status === "rejected" ? [errorText(r.reason)] : []));
      if (ok.length > 0) setFiles((had) => [...had, ...ok]);
      if (refused.length > 0) setError(refused.join("; "));
    },
    [room],
  );
  const dragging = useDropFiles(attach);
  const remove = useCallback((id: string) => setFiles((had) => had.filter((x) => x.id !== id)), []);
  return { files, setFiles, error, setError, attach, remove, dragging };
}

/** Files dragged anywhere onto the window go to `attach`; true while some are over it. */
export function useDropFiles(attach: (list: FileList) => void): boolean {
  const [dragging, setDragging] = useState(false);
  useEffect(() => {
    let depth = 0;
    const carriesFiles = (e: DragEvent): boolean => Boolean(e.dataTransfer && [...e.dataTransfer.types].includes("Files"));
    const enter = (e: DragEvent): void => {
      if (!carriesFiles(e)) return;
      depth += 1;
      setDragging(true);
    };
    const leave = (): void => {
      depth = Math.max(0, depth - 1);
      if (depth === 0) setDragging(false);
    };
    const over = (e: DragEvent): void => {
      if (carriesFiles(e)) e.preventDefault();
    };
    const drop = (e: DragEvent): void => {
      if (!carriesFiles(e)) return;
      e.preventDefault();
      depth = 0;
      setDragging(false);
      if (e.dataTransfer?.files.length) attach(e.dataTransfer.files);
    };
    globalThis.addEventListener("dragenter", enter);
    globalThis.addEventListener("dragleave", leave);
    globalThis.addEventListener("dragover", over);
    globalThis.addEventListener("drop", drop);
    return () => {
      globalThis.removeEventListener("dragenter", enter);
      globalThis.removeEventListener("dragleave", leave);
      globalThis.removeEventListener("dragover", over);
      globalThis.removeEventListener("drop", drop);
    };
  }, [attach]);
  return dragging;
}

/** What is attached, as tags: each its name, what it is, and a button that takes it off. */
export function AttachedFiles({ files, onRemove }: { files: Attachment[]; onRemove: (id: string) => void }): JSX.Element | null {
  if (files.length === 0) return null;
  return (
    <div className="att" aria-label="Attached">
      {files.map((f) => (
        <span key={f.id} className="file">
          <span className="glyph" aria-hidden="true">
            {f.kind === "folder" ? "▣" : "▤"}
          </span>
          <span className="n" title={f.name}>
            {f.name}
          </span>
          <span className="s">{f.about}</span>
          <button type="button" aria-label={`Remove ${f.name}`} onClick={() => onRemove(f.id)}>
            ✕
          </button>
        </span>
      ))}
    </div>
  );
}

/** The sheet over the window while files are dragged over it. */
export function DropOverlay(): JSX.Element {
  return (
    <div className="drop" aria-hidden="true">
      <div>Drop files to hand them to the troupe</div>
    </div>
  );
}

/**
 * Each file into the workspace, where `/upload` puts it, and the lines the message then
 * says, in `/upload`'s words: where each landed, a file that is not text with its size, and
 * a folder by its path. The server fetches an artifact's files from the plane itself.
 */
export async function uploadLines(view: SessionView, files: Attachment[]): Promise<string[]> {
  const lines: string[] = [];
  for (const f of files) {
    if (f.kind === "folder") {
      lines.push(`the folder ${f.name} on this computer`);
      continue;
    }
    if (f.kind === "artifact" && f.artifact) {
      const put = await view.fsUploadArtifact(f.artifact.id, f.artifact.version === undefined ? {} : { version: f.artifact.version });
      for (const p of put.files) lines.push(`uploaded ${p.path} to session:/${p.path}`);
      continue;
    }
    const target = `session:/${f.name}`;
    if (f.bytes !== undefined) {
      await view.fsUpload(target, { bytes: f.bytes });
      lines.push(`uploaded ${f.name} (${f.about}) to ${target}`);
      continue;
    }
    await view.fsUpload(target, { content: f.content ?? "" });
    lines.push(`uploaded ${f.name} to ${target}`);
  }
  return lines;
}

/** The message as it goes: the words, then what was uploaded, a blank line between. */
export function messageWith(words: string, lines: string[]): string {
  return [words, lines.join("\n")].filter(Boolean).join("\n\n");
}
