// The session's files. `fs.list`, `fs.read` and `fs.upload` go through the session's mount
// table, so this is confined to exactly what the agent can see: there is no separate file
// API and no way to climb out of a mount.
//
// Above the list, what the session published: its artifacts on the plane, from
// `artifact.list` narrowed to the session, asked again as the session publishes one. The
// list says each entry's size and when it last changed. A file chosen in it opens to read
// in a dialog that takes the stage (`FileViewer`), read-only. Under an artifact whose page
// kept a shared state (troupe #1489), that document: its size, version and who saved it last,
// opening in the same viewer as JSON.
//
// Edit at the viewer's head opens it in the code editor (troupe #1351), a page of its own
// framed beside the list: served by the plane's artifacts host in a browser, and from the
// app's own files in its window, sandboxed either way and granted nothing but its scripts. It reads and saves only
// by asking this view over the bridge (`ViewBridge` with `files`), which reads with
// `fs.read` and saves with `fs.upload` held to the hash that read gave, so the frame never
// holds a token. A save over a change made in the session meanwhile is refused, and the
// file as it is now is shown here beside the editor, where the person keeps theirs, takes
// the file's, or copies theirs; nothing is merged. Where there is no editor to frame, the
// viewer is all there is.
//
// The listing refreshes on `fs_changed`, which is the same feed the transcript folds, and
// the editor is told of each, so a file open in it with no unsaved edits reloads and one
// with them is marked.

import { useCallback, useEffect, useRef, useState } from "react";
import type { JSX } from "react";
import { ViewBridge, bytes, errorText, uploadConflict } from "@troupe/client";
import type { Artifact, ArtifactState, EditorFile, EditorKey, EditorSaved, FsConflict, FsEntry, FsFile, OwnPlane, SessionView } from "@troupe/client";
import { copyText } from "../clipboard";
import { show } from "./Artifacts";
import { Loading, When } from "./bits";
import { FileViewer, notText } from "./FileViewer";
import { inTheApp } from "./ViewFrame";

/** Past this a file opens read-only: a refused save's answer carries no more of the file's text. */
export const EDITABLE_BYTES = 1_048_576;

/** The flags the editor runs under: its own scripts, and nothing else. */
export const EDITOR_SANDBOX = "allow-scripts";

/** The host's own shortcuts, handed back when pressed in the editor: the command palette. */
const HOST_KEYS = ["Mod-k"];

/** Why a file opens read-only in the editor, or null where it may be changed. */
export function readOnlyWhy(file: { path: string; content: string; size: number }, follower: boolean, checked: boolean): string | null {
  if (follower) return "You follow this session, so its files open read-only.";
  if (!checked) return "This session's server does not hold a save to what was read, so its files open read-only here.";
  if (file.path.startsWith("scratch:/")) return "The scratchpad is written by the agents' show, so it opens read-only.";
  if (file.size > EDITABLE_BYTES) return "Past 1 MiB a file opens read-only: a change made to it in the session meanwhile could not be shown beside yours.";
  if (notText(file.content)) return "This file is not text, so it opens read-only.";
  return null;
}

/** The editor's address: the app's own copy in its window and in development, else the plane's artifacts host's. */
function editorAddress(view: SessionView): Promise<string> {
  if (inTheApp() || import.meta.env.DEV) return Promise.resolve(`${import.meta.env.BASE_URL}editor/index.html`);
  return view.openEditor();
}

function shownTheme(): "light" | "dark" {
  const mode = globalThis.document?.documentElement.getAttribute("data-mode");
  if (mode === "light" || mode === "dark") return mode;
  return globalThis.matchMedia?.("(prefers-color-scheme: light)").matches ? "light" : "dark";
}

type Refused = FsConflict & { mine: string };
type Editor = { url: string } | { none: string } | null;

export function Files({
  view,
  readOnly = false,
  artifacts = null,
}: {
  view: SessionView | null;
  readOnly?: boolean;
  /** Where the person's artifacts are listed from: the plane, or this computer's daemon; null for neither. */
  artifacts?: OwnPlane | null;
}): JSX.Element {
  const [path, setPath] = useState(".");
  const [entries, setEntries] = useState<FsEntry[]>([]);
  const [viewing, setViewing] = useState<FsEntry | null>(null);
  const [published, setPublished] = useState<Artifact[]>([]);
  const [states, setStates] = useState<Record<string, ArtifactState>>({});
  const [stateViewing, setStateViewing] = useState<ArtifactState | null>(null);
  const [publishedAsked, setPublishedAsked] = useState(0);
  const [notOpened, setNotOpened] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [loading, setLoading] = useState(false);
  const [editor, setEditor] = useState<Editor>(null);
  const [framed, setFramed] = useState(false);
  const [refused, setRefused] = useState<Refused | null>(null);
  const [said, setSaid] = useState<string | null>(null);
  const frame = useRef<HTMLIFrameElement | null>(null);
  const bridge = useRef<ViewBridge | null>(null);
  const waiting = useRef<string[]>([]);
  const now = useRef({ view, readOnly });
  now.current = { view, readOnly };

  const list = useCallback(
    async (at: string) => {
      if (!view) return;
      setLoading(true);
      setError(null);
      try {
        const r = await view.fsList(at);
        setPath(r.path);
        setEntries([...r.entries].sort(byKindThenName));
      } catch (e) {
        setError(errorText(e));
      } finally {
        setLoading(false);
      }
    },
    [view],
  );

  useEffect(() => {
    void list(".");
  }, [list]);

  useEffect(() => {
    if (!view) return;
    let live = true;
    setEditor(null);
    editorAddress(view).then(
      (url) => live && setEditor({ url }),
      (e: unknown) => live && setEditor({ none: errorText(e) }),
    );
    return () => {
      live = false;
    };
  }, [view]);

  // A file the agent wrote should not need a manual refresh to appear, and one open in the
  // editor is reloaded or marked there.
  useEffect(() => {
    if (!view) return;
    return view.listen((e) => {
      if (e.type !== "fs_changed") return;
      void list(path);
      const d = (e as { data?: Record<string, unknown> }).data ?? {};
      if (typeof d["path"] === "string") bridge.current?.fileChanged(d["path"], typeof d["hash"] === "string" ? d["hash"] : null);
    });
  }, [view, list, path]);

  // What the session published, asked at mount and again each time it publishes one. A
  // server that cannot say (signed in to no plane, Local only) leaves the section out.
  useEffect(() => {
    if (!view || !artifacts) {
      setPublished([]);
      return;
    }
    let live = true;
    const session = view.sessionId;
    artifacts.artifacts({ session_id: session }).then(
      (l) => {
        const mine = l.artifacts.filter((a) => a.origin?.session_id === session);
        if (!live) return;
        setPublished(mine);
        // Each one's shared state, where its page kept one; one that cannot be read is left out.
        void Promise.all(mine.map((a) => artifacts.artifactState(a.id).catch(() => null))).then((rows) => {
          if (!live) return;
          const kept: Record<string, ArtifactState> = {};
          for (const r of rows) if (r && r.version > 0) kept[r.artifact] = r;
          setStates(kept);
        });
      },
      () => live && setPublished([]),
    );
    return () => {
      live = false;
    };
  }, [view, artifacts, publishedAsked]);

  useEffect(() => {
    if (!view) return;
    return view.listen((e) => {
      const d = (e as { data?: Record<string, unknown> }).data;
      if (e.type === "tool_call_completed" && d?.["artifact"]) setPublishedAsked((n) => n + 1);
    });
  }, [view]);

  // The frame's messages, taken only from its window.
  useEffect(() => {
    const on = (e: MessageEvent): void => {
      if (e.source !== null && e.source === frame.current?.contentWindow) bridge.current?.receive(e.data);
    };
    globalThis.addEventListener("message", on);
    return () => {
      globalThis.removeEventListener("message", on);
      bridge.current?.close();
      bridge.current = null;
    };
  }, []);

  const files = {
    read: async (p: string): Promise<EditorFile> => {
      const v = now.current.view;
      if (!v) throw new Error("The session is not attached.");
      const f = await v.fsRead(p);
      const why = readOnlyWhy(f, now.current.readOnly, v.uploadsChecked);
      return { path: f.path, content: f.content, hash: f.hash, readOnly: why !== null, ...(why ? { why } : {}) };
    },
    write: async (p: string, content: string): Promise<EditorSaved> => {
      const v = now.current.view;
      if (!v) throw new Error("The session is not attached.");
      try {
        const w = await v.fsUpload(p, { content });
        setRefused((r) => (r?.path === w.path ? null : r));
        return { saved: { path: w.path, hash: w.hash ?? "" } };
      } catch (e) {
        const c = uploadConflict(e);
        if (!c) throw e;
        setSaid(null);
        setRefused({ ...c, mine: content });
        return { conflict: { path: c.path, hash: c.hash, reason: c.reason } };
      }
    },
    key: (k: EditorKey) => {
      globalThis.dispatchEvent(new KeyboardEvent("keydown", { ...k, bubbles: true, cancelable: true }));
    },
  };

  // A bridge for each page the frame loads: the editor loaded again starts again.
  const start = (): void => {
    bridge.current?.close();
    bridge.current = new ViewBridge({
      view: { id: "editor", server: "", tool: null },
      context: { theme: shownTheme(), locale: globalThis.navigator?.language || "en", stage: { maxWidth: 4096, maxHeight: 4096 } },
      post: (m) => frame.current?.contentWindow?.postMessage(m, "*"),
      ask: () => Promise.resolve(false),
      call: () => Promise.reject(new Error("The editor runs no tools.")),
      files: {
        readOnly,
        keys: HOST_KEYS,
        ...(globalThis.document?.documentElement.getAttribute("data-theme") ? { palette: globalThis.document.documentElement.getAttribute("data-theme")! } : {}),
        read: (p) => files.read(p),
        write: (p, c) => files.write(p, c),
        key: (k) => files.key(k),
      },
      hostVersion: __TROUPE_VERSION__,
    });
    for (const p of waiting.current.splice(0)) bridge.current.openFile(p);
  };

  const edit = (entry: FsEntry): void => {
    setError(null);
    setViewing(null);
    setFramed(true);
    if (bridge.current) bridge.current.openFile(entry.path);
    else waiting.current.push(entry.path);
  };

  const openPublished = (a: Artifact): void => {
    if (!artifacts) return;
    setNotOpened(null);
    show(artifacts, a).catch((e: unknown) => setNotOpened(`${a.title} did not open: ${errorText(e)}`));
  };

  const keepMine = async (r: Refused): Promise<void> => {
    if (!view) return;
    try {
      const w = await view.fsUpload(r.path, { content: r.mine }, { over: r.hash });
      bridge.current?.fileSettled(w.path, w.hash ?? "", r.mine, false);
      setRefused(null);
      setSaid(`Saved your version of ${w.path} over the session's change.`);
    } catch (e) {
      const c = uploadConflict(e);
      if (c) setRefused({ ...c, mine: r.mine });
      else setSaid(`Not saved: ${errorText(e)}`);
    }
  };

  const takeTheirs = async (r: Refused): Promise<void> => {
    if (!view) return;
    try {
      const f = await view.fsRead(r.path);
      bridge.current?.fileSettled(f.path, f.hash, f.content, true);
      setRefused(null);
      setSaid(`The editor shows ${f.path} as it is in the session; your version was dropped.`);
    } catch (e) {
      setSaid(`${r.path} could not be read: ${errorText(e)}`);
    }
  };

  const copyMine = async (r: Refused): Promise<void> => {
    try {
      await copyText(r.mine);
      setSaid("Your version is on the clipboard.");
    } catch (e) {
      setSaid(`It could not be copied: ${errorText(e)}`);
    }
  };

  const up = path === "." || path === "" ? null : path.split("/").slice(0, -1).join("/") || ".";
  const canEdit = editor !== null && "url" in editor;

  return (
    <div className="files">
      {published.length > 0 && (
        <section className="published" aria-label="Published">
          <h4>Published</h4>
          <ul>
            {published.map((a) => (
              <li key={a.id}>
                <a
                  href={a.url}
                  onClick={(e) => {
                    e.preventDefault();
                    openPublished(a);
                  }}
                >
                  {a.title}
                </a>
                <span className="fact">version {a.version}</span>
                <When iso={a.published_at} />
                {states[a.id] && <StateLine state={states[a.id]!} open={() => setStateViewing(states[a.id]!)} />}
              </li>
            ))}
          </ul>
          {notOpened && <p className="note error">{notOpened}</p>}
        </section>
      )}
      <div className="tree">
        <header className="crumbs">
          <code>{path === "." ? "/" : path}</code>
          {up !== null && (
            <button className="link" onClick={() => void list(up)}>
              up
            </button>
          )}
          <button className="link" onClick={() => void list(path)}>
            refresh
          </button>
        </header>
        {loading && <Loading what="Reading the files…" />}
        {error && <p className="note error">{error}</p>}
        <ul>
          {entries.map((e) => (
            <li key={e.path}>
              <button className={`entry ${e.kind}`} onClick={() => (e.kind === "directory" ? void list(e.path) : setViewing(e))}>
                <span className="name">{e.name}</span>
                {e.kind === "file" && <span className="size">{bytes(e.size)}</span>}
                {typeof e.modified === "string" && <When iso={e.modified} />}
              </button>
            </li>
          ))}
        </ul>
        {!loading && entries.length === 0 && <p className="note">Nothing here.</p>}
      </div>

      <div className="viewer">
        {canEdit && framed ? (
          <>
            <iframe ref={frame} className="file-editor" title="Editor" src={editor.url} sandbox={EDITOR_SANDBOX} referrerPolicy="no-referrer" onLoad={start} />
            {refused && (
              <section className="file-refused" aria-label="Your save was refused">
                <h4>{refused.path} changed in the session since you opened it</h4>
                <p className="micro muted">Nothing was saved. Your version stays in the editor; the file as it is now is below.</p>
                {refused.content !== undefined ? (
                  <pre>{refused.content}</pre>
                ) : (
                  <p className="micro muted">{refused.hash === null ? "The file is gone from the session now." : "It is too large to show here: Take the file's opens it in the editor."}</p>
                )}
                <div className="answers">
                  <button type="button" className="primary" onClick={() => void keepMine(refused)}>
                    Keep mine
                  </button>
                  {refused.hash !== null && (
                    <button type="button" onClick={() => void takeTheirs(refused)}>
                      Take the file's
                    </button>
                  )}
                  <button type="button" onClick={() => void copyMine(refused)}>
                    Copy mine
                  </button>
                </div>
              </section>
            )}
            {said && (
              <p className="micro muted said" role="status">
                {said}
              </p>
            )}
          </>
        ) : (
          <p className="note">
            {!view
              ? "The session is not attached, so its files cannot be opened."
              : canEdit
                ? readOnly
                  ? "Choose a file to read it. You follow this session, so its files open read-only."
                  : "Choose a file to read it; Edit at its head opens it in the editor."
                : "Choose a file to read it. It opens read-only here."}
          </p>
        )}
      </div>
      {viewing && view && (
        <FileViewer
          view={view}
          entry={viewing}
          edit={canEdit && viewing.kind === "file" ? { label: readOnly ? "Open in the editor" : "Edit", open: () => edit(viewing) } : undefined}
          onClose={() => setViewing(null)}
        />
      )}
      {stateViewing && view && <FileViewer view={stateView(view, stateViewing)} entry={stateEntry(stateViewing)} onClose={() => setStateViewing(null)} />}
    </div>
  );
}

/** An artifact's state as the viewer is given it: pretty JSON, under the name the agent finds it by. */
function stateText(state: ArtifactState): string {
  return JSON.stringify(state.document, null, 2);
}

function stateEntry(state: ArtifactState): FsEntry {
  const path = `.troupe/artifacts/${state.artifact}/state.json`;
  return { path, name: "state.json", kind: "file", size: new TextEncoder().encode(stateText(state)).length, modified: state.updated_at };
}

// The viewer reads through its session; for the state it is handed the document instead.
function stateView(view: SessionView, state: ArtifactState): SessionView {
  const entry = stateEntry(state);
  const read = (): Promise<FsFile> => Promise.resolve({ path: entry.path, content: stateText(state), size: entry.size, hash: "" });
  return Object.assign(Object.create(view) as SessionView, { fsRead: read });
}

function StateLine({ state, open }: { state: ArtifactState; open: () => void }): JSX.Element {
  const who = state.updated_by ? state.updated_by.display_name || state.updated_by.subject : null;
  return (
    <span className="artifact-state">
      <button type="button" className="link" onClick={open}>
        state.json
      </button>
      <span className="fact">{bytes(stateEntry(state).size)}</span>
      <span className="fact">version {state.version}</span>
      {who && <span className="fact">saved by {who}</span>}
    </span>
  );
}

function byKindThenName(a: FsEntry, b: FsEntry): number {
  if (a.kind !== b.kind) return a.kind === "directory" ? -1 : 1;
  return a.name.localeCompare(b.name);
}
