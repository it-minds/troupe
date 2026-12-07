// A tool's view, and an artifact that asks for the bridge, spoken to by MCP Apps
// (troupe #1350): JSON-RPC 2.0 over postMessage between the page that shows the view and
// the view's frame. The page is the host; this is its half, with no DOM of its own, so a
// client wires the frame's messages in and the frame's `postMessage` out. The frame is
// sandboxed without its own origin, so its messages are told apart by their source, the
// frame's window, and sent to it with the target `*`: nothing else holds that window.
//
// The host answers `ui/initialize` with the person's theme, locale and display mode, hands
// the view the call's input and result once it says it is ready, and relays a `tools/call`
// to the session only after the person said yes to that call. Every call is asked; no
// answer stands for the next one.
//
// Any artifact page the client frames speaks it too (troupe #1489), with or without
// `mcp-app.json`: `ui/initialize` carries the artifact's shared state in
// `hostContext.troupe.state`, `troupe/state.put` saves it compare-and-set, and every frame of
// that artifact open in this client is sent `troupe/state.changed` after a save, its own
// included, and after a read on the window's focus finds a newer one. `tools/call` stays a
// view's: a page with no `mcp-app.json` is answered -32601.

import type { ArtifactState, ArtifactStateSaved } from "./artifacts.js";

/** The MCP Apps version this host speaks. */
export const MCP_APPS_VERSION = "2026-01-26";

/** What a `tool_call_completed` carries about the call's view. */
export interface ToolView {
  id: string;
  server: string;
  /** The console's page for it. */
  link: string;
  /** What the host will not let it load, in the artifact host's words. */
  blocked: unknown[];
}

/** `view.open`'s answer: where to frame it, for how long, and what it is. */
export interface ViewOpened {
  id: string;
  kind: "server" | "artifact";
  server: string;
  tool: string | null;
  call_id: string | null;
  title: string | null;
  session_id: string;
  /** The address to frame, on the artifact host, good for `expires_in` seconds. */
  url: string;
  link: string;
  blocked: unknown[];
  expires_in: number;
  /** An artifact's view: the artifact, whose shared state it reads and saves. */
  artifact?: string | null;
}

/** A call a view asked for, as the person is asked about it and the session runs it. */
export interface ViewCallAsk {
  view: string;
  server: string;
  tool: string;
  arguments: Record<string, unknown>;
}

/** What a call answered: its text, and whether it failed. */
export interface ViewCallResult {
  text: string;
  isError: boolean;
}

/** What the host says about itself and the person's surroundings. */
export interface ViewContext {
  theme: "light" | "dark";
  locale: string;
  timeZone?: string;
  /** The stage the view sits in: no size it asks for is larger. */
  stage: { maxWidth: number; maxHeight: number };
}

// -- the editor's file methods (troupe #1351) -----------------------------------------
//
// MCP Apps has no file methods, so the code editor the client itself frames over the Files
// view is offered a few of this host's own, named under `troupe/`: it reads and saves a
// session file only through the host, which holds the session and the hash each read gave,
// and the frame holds no token. A server's view and an agent's artifact are never offered
// them: the host passes `files` only for the frame it opened as the editor, and without it
// each of these answers -32601 like any method this host does not offer.

/** Where `ui/initialize`'s `hostCapabilities` say the file methods are offered, and how. */
export const EDITOR_FILES = "troupe/files";

/** The editor's methods: two requests the frame sends, three notifications the host sends, one the frame sends. */
export const EDITOR_METHODS = {
  /** frame → host: `{path}` → `EditorFile`. */
  read: "troupe/fs.read",
  /** frame → host: `{path, content}` → `{path, hash}`, or the error `EDITOR_CONFLICT` with `{path, hash, reason}`. */
  upload: "troupe/fs.upload",
  /** host → frame: `{path}`, the person chose this file in the Files view. */
  open: "troupe/fs.open",
  /** host → frame: `{path, hash}`, the session says the file changed (`fs_changed`). */
  changed: "troupe/fs.changed",
  /** host → frame: `{path, hash, content, replace}`, the person settled a refused save beside the editor. */
  settled: "troupe/fs.settled",
  /** frame → host: `EditorKey`, a key the host's own shortcuts answer, pressed in the frame. */
  key: "troupe/key",
} as const;

/** The JSON-RPC code a save over a changed file is refused with: `fs.upload`'s own `conflict`. */
export const EDITOR_CONFLICT = -32006;
const EDITOR_FORBIDDEN = -32004;

/** One file as the editor gets it: its text, the hash it was read at, and whether it may be changed here. */
export interface EditorFile {
  path: string;
  content: string;
  hash: string;
  readOnly: boolean;
  /** Why it opens read-only, in the person's words, where it does. */
  why?: string;
}

/** What a save came to: written at `hash`, or refused because the file changed meanwhile. */
export type EditorSaved = { saved: { path: string; hash: string } } | { conflict: { path: string; hash: string | null; reason: string } };

/** A key pressed in the editor's frame that one of the host's own shortcuts answers. */
export interface EditorKey {
  key: string;
  ctrlKey: boolean;
  metaKey: boolean;
  shiftKey: boolean;
  altKey: boolean;
}

/** The host's file methods, for the editor the client opened and no other frame. */
export interface ViewFiles {
  /** The person may not change the session's files (`observe`): every file opens read-only. */
  readOnly: boolean;
  /** The app's palette (`data-theme`), so the editor is drawn in the same one. */
  palette?: string;
  /** The host's own shortcuts, as CodeMirror writes a key (`Mod-k`): pressed in the frame, they are handed back. */
  keys: string[];
  read: (path: string) => Promise<EditorFile>;
  write: (path: string, content: string) => Promise<EditorSaved>;
  key?: (key: EditorKey) => void;
}

// -- an artifact's shared state (troupe #1489) ----------------------------------------

/** Troupe's own state methods: a request the frame sends, a notification the host sends. */
export const STATE_METHODS = {
  /** frame → host: `{document, version}` → the new row, or the error `STATE_MISMATCH` with `{reason: "version_mismatch", ...row}`. */
  put: "troupe/state.put",
  /** host → frame: `{document, version, updated_by}` after a save of the artifact's state. */
  changed: "troupe/state.changed",
} as const;

/** The JSON-RPC code a save over a stale version is refused with: `artifact.state.put`'s own `conflict`. */
export const STATE_MISMATCH = -32006;

/** The shared state of the artifact a frame shows, read and saved as the person. */
export interface ViewState {
  artifact: string;
  get: () => Promise<ArtifactState>;
  put: (document: unknown, version: number) => Promise<ArtifactStateSaved>;
}

// Every bridge with a state, open in this client: a save through one is told to each of its artifact's.
const stateful = new Set<ViewBridge>();

export interface ViewBridgeOptions {
  /** The view, for a server's page or an artifact with `mcp-app.json`; none for a plain artifact's page, which calls no tool. */
  view?: Pick<ViewOpened, "id" | "server" | "tool">;
  /** The artifact's shared state, for a frame that shows an artifact's page. */
  state?: ViewState;
  /** The file methods, for the editor alone; a server's view or an artifact never has them. */
  files?: ViewFiles;
  context: ViewContext;
  /** Send a message to the view's frame. */
  post: (message: unknown) => void;
  /** The person's answer to one call: true runs it. */
  ask: (call: ViewCallAsk) => Promise<boolean>;
  /** Run a call the person approved. */
  call: (call: ViewCallAsk) => Promise<ViewCallResult>;
  /** The call that made it, for a server's view: handed over once the view is ready. */
  input?: Record<string, unknown>;
  result?: ViewCallResult;
  /** A size the view asked for, already kept within the stage. */
  resize?: (size: { width?: number; height?: number }) => void;
  /** Open a link the view asked to open; without it the host refuses. */
  openLink?: (url: string) => void;
  hostVersion?: string;
}

const DECLINED = -32001;
const NOT_OFFERED = -32601;
const BAD_PARAMS = -32602;
const FAILED = -32603;

type Message = { jsonrpc?: string; id?: string | number; method?: string; params?: Record<string, unknown> };

/** The sentence a view is answered with when the person said no. */
export const VIEW_CALL_DECLINED = "The person declined this call.";

/** How a call is put to the person: the tool, by its server, and the arguments it would run with. */
export function viewCallWords(call: ViewCallAsk): { title: string; args: string } {
  const args = Object.keys(call.arguments).length === 0 ? "no arguments" : JSON.stringify(call.arguments, null, 2);
  return { title: `The view asks to run ${call.server}'s ${call.tool}`, args };
}

/** The host's half of one view's bridge. Feed it each message from the frame with `receive`. */
export class ViewBridge {
  private ready = false;
  private closed = false;
  private asking: Promise<unknown> = Promise.resolve();
  private opening: string[] = [];
  // The newest state version this frame was given or told of.
  private told = 0;

  constructor(private readonly opts: ViewBridgeOptions) {
    if (opts.state) stateful.add(this);
  }

  /** Whether the view said `ui/notifications/initialized`. */
  get initialized(): boolean {
    return this.ready;
  }

  /** One message from the view's frame; the caller has checked it came from that frame. */
  receive(data: unknown): void {
    if (this.closed || typeof data !== "object" || data === null) return;
    const m = data as Message;
    if (m.jsonrpc !== "2.0" || typeof m.method !== "string") return;
    const params = (m.params ?? {}) as Record<string, unknown>;
    if (m.id === undefined) return this.notified(m.method, params);
    void this.request(m.id, m.method, params);
  }

  /** The person's theme or locale changed: said to a view that is ready. */
  setContext(context: ViewContext): void {
    this.opts.context = context;
    if (this.ready) this.notify("ui/notifications/host-context-changed", this.hostContext());
  }

  /** The editor: open `path`, now or as soon as it says it is ready. */
  openFile(path: string): void {
    if (!this.opts.files) return;
    if (this.ready) this.notify(EDITOR_METHODS.open, { path });
    else this.opening.push(path);
  }

  /** The editor: the session says `path` changed and now hashes to `hash`. */
  fileChanged(path: string, hash: string | null): void {
    if (this.opts.files && this.ready) this.notify(EDITOR_METHODS.changed, { path, hash });
  }

  /**
   * The editor: a refused save was settled by the person. The file now holds `content` at
   * `hash`; `replace` when that is the file's text rather than the editor's.
   */
  fileSettled(path: string, hash: string, content: string, replace: boolean): void {
    if (this.opts.files && this.ready) this.notify(EDITOR_METHODS.settled, { path, hash, content, replace });
  }

  /** The frame is going: the view is told, and nothing more is relayed. */
  close(): void {
    if (this.ready && !this.closed) this.opts.post({ jsonrpc: "2.0", id: "teardown", method: "ui/resource-teardown", params: {} });
    this.closed = true;
    stateful.delete(this);
  }

  /**
   * Read the artifact's state again, as the host does when its window comes back into focus:
   * a version newer than the frame was told of is told to every frame of the artifact.
   */
  async refreshState(): Promise<void> {
    const state = this.opts.state;
    if (!state || this.closed) return;
    try {
      stateChanged(state.artifact, await state.get());
    } catch {
      // Unreached now; the next focus reads again.
    }
  }

  /** The state moved to `row`: said to this frame unless it was told of that version already. */
  tellState(row: ArtifactState): void {
    if (row.version <= this.told) return;
    this.told = row.version;
    this.notify(STATE_METHODS.changed, { document: row.document, version: row.version, updated_by: row.updated_by });
  }

  /** The artifact this frame's state belongs to, if it has one. */
  get stateArtifact(): string | null {
    return this.opts.state?.artifact ?? null;
  }

  private notified(method: string, params: Record<string, unknown>): void {
    if (method === "ui/notifications/initialized") {
      if (this.ready) return;
      this.ready = true;
      if (this.opts.input) this.notify("ui/notifications/tool-input", { arguments: this.opts.input });
      if (this.opts.result) this.notify("ui/notifications/tool-result", resultOf(this.opts.result));
      for (const path of this.opening.splice(0)) this.notify(EDITOR_METHODS.open, { path });
    } else if (method === "ui/notifications/size-changed") {
      this.opts.resize?.(this.within(params));
    } else if (method === EDITOR_METHODS.key && this.opts.files?.key) {
      const key = keyOf(params);
      if (key) this.opts.files.key(key);
    }
  }

  private async fileRequest(id: string | number, method: string, params: Record<string, unknown>, files: ViewFiles): Promise<void> {
    const path = typeof params["path"] === "string" ? params["path"] : "";
    if (path === "") return this.fail(id, BAD_PARAMS, `${method} names a file's path.`);
    if (method === EDITOR_METHODS.read) {
      try {
        return this.answer(id, await files.read(path));
      } catch (e) {
        return this.fail(id, FAILED, e instanceof Error ? e.message : String(e));
      }
    }
    const content = params["content"];
    if (typeof content !== "string") return this.fail(id, BAD_PARAMS, `${method} carries the file's text.`);
    if (files.readOnly) return this.fail(id, EDITOR_FORBIDDEN, "You follow this session: its files are not yours to change.");
    try {
      const r = await files.write(path, content);
      if ("saved" in r) return this.answer(id, r.saved);
      return this.failWith(id, EDITOR_CONFLICT, r.conflict.reason, r.conflict);
    } catch (e) {
      return this.fail(id, FAILED, e instanceof Error ? e.message : String(e));
    }
  }

  private async stateRequest(id: string | number, params: Record<string, unknown>, state: ViewState): Promise<void> {
    const version = params["version"];
    if (!("document" in params) || params["document"] === null) return this.fail(id, BAD_PARAMS, `${STATE_METHODS.put} carries the document to keep.`);
    if (typeof version !== "number" || !Number.isInteger(version) || version < 0) {
      return this.fail(id, BAD_PARAMS, `${STATE_METHODS.put} names the version the document was made over, 0 where there was none.`);
    }
    try {
      const r = await state.put(params["document"], version);
      if ("mismatch" in r) {
        return this.failWith(id, STATE_MISMATCH, "version_mismatch", { reason: "version_mismatch", ...r.mismatch });
      }
      this.answer(id, r.saved);
      stateChanged(state.artifact, r.saved);
    } catch (e) {
      this.fail(id, FAILED, e instanceof Error ? e.message : String(e));
    }
  }

  // The state as the page is first given it: `null` where it could not be read, which leaves it out.
  private async firstState(): Promise<ArtifactState | null> {
    if (!this.opts.state) return null;
    try {
      const row = await this.opts.state.get();
      if (row.version > this.told) this.told = row.version;
      return row;
    } catch {
      return null;
    }
  }

  private async request(id: string | number, method: string, params: Record<string, unknown>): Promise<void> {
    switch (method) {
      case "ui/initialize": {
        // Only a frame with a state waits for it: any other is answered at once, as before.
        const state = this.opts.state ? await this.firstState() : null;
        return this.answer(id, {
          protocolVersion: MCP_APPS_VERSION,
          hostInfo: { name: "troupe", version: this.opts.hostVersion ?? "0" },
          hostCapabilities: {
            ...(this.opts.view ? { serverTools: {} } : {}),
            ...(this.opts.state ? { [STATE_METHODS.put]: {} } : {}),
            ...(this.opts.openLink ? { openLinks: {} } : {}),
            ...(this.opts.files
              ? { [EDITOR_FILES]: { readOnly: this.opts.files.readOnly, keys: this.opts.files.keys, ...(this.opts.files.palette ? { palette: this.opts.files.palette } : {}) } }
              : {}),
          },
          hostContext: { ...this.hostContext(), ...(state ? { troupe: { state: { document: state.document, version: state.version } } } : {}) },
        });
      }
      case "ping":
        return this.answer(id, {});
      case "ui/request-display-mode":
        return this.answer(id, { mode: "inline" });
      case "ui/open-link": {
        const url = typeof params["url"] === "string" ? params["url"] : "";
        if (!this.opts.openLink) return this.fail(id, NOT_OFFERED, "This host opens no links for a view.");
        if (!/^https?:\/\//i.test(url)) return this.fail(id, BAD_PARAMS, "A link is an http or https address.");
        this.opts.openLink(url);
        return this.answer(id, {});
      }
      case "tools/call":
        if (!this.opts.view) return this.fail(id, NOT_OFFERED, "This page calls no tools: only a view, or an artifact with mcp-app.json, does.");
        return this.toolCall(id, params);
      case STATE_METHODS.put:
        if (this.opts.state) return this.stateRequest(id, params, this.opts.state);
        return this.fail(id, NOT_OFFERED, `This host does not offer ${method}.`);
      case EDITOR_METHODS.read:
      case EDITOR_METHODS.upload:
        if (this.opts.files) return this.fileRequest(id, method, params, this.opts.files);
        return this.fail(id, NOT_OFFERED, `This host does not offer ${method}.`);
      default:
        return this.fail(id, NOT_OFFERED, `This host does not offer ${method}.`);
    }
  }

  // One call at a time: a second waits for the person's answer to the first.
  private toolCall(id: string | number, params: Record<string, unknown>): Promise<void> {
    const view = this.opts.view;
    if (!view) return Promise.resolve(this.fail(id, NOT_OFFERED, "This page calls no tools."));
    const name = typeof params["name"] === "string" ? params["name"] : "";
    const args = params["arguments"];
    if (name === "") return Promise.resolve(this.fail(id, BAD_PARAMS, "tools/call names a tool."));
    if (args !== undefined && (typeof args !== "object" || args === null || Array.isArray(args))) {
      return Promise.resolve(this.fail(id, BAD_PARAMS, "A tool's arguments are an object."));
    }
    const call: ViewCallAsk = { view: view.id, server: view.server, tool: name, arguments: (args ?? {}) as Record<string, unknown> };
    const turn = this.asking.then(async () => {
      if (this.closed) return;
      const yes = await this.opts.ask(call).catch(() => false);
      if (!yes) return this.fail(id, DECLINED, VIEW_CALL_DECLINED);
      try {
        this.answer(id, resultOf(await this.opts.call(call)));
      } catch (e) {
        this.fail(id, FAILED, e instanceof Error ? e.message : String(e));
      }
    });
    this.asking = turn;
    return turn;
  }

  private hostContext(): Record<string, unknown> {
    const { theme, locale, timeZone, stage } = this.opts.context;
    return {
      theme,
      locale,
      ...(timeZone ? { timeZone } : {}),
      displayMode: "inline",
      availableDisplayModes: ["inline"],
      containerDimensions: { maxWidth: stage.maxWidth, maxHeight: stage.maxHeight },
      platform: "web",
      ...(this.opts.view?.tool ? { toolInfo: { tool: { name: this.opts.view.tool } } } : {}),
    };
  }

  private within(params: Record<string, unknown>): { width?: number; height?: number } {
    const { maxWidth, maxHeight } = this.opts.context.stage;
    const size: { width?: number; height?: number } = {};
    const w = params["width"];
    const h = params["height"];
    if (typeof w === "number" && w > 0) size.width = Math.min(Math.ceil(w), maxWidth);
    if (typeof h === "number" && h > 0) size.height = Math.min(Math.ceil(h), maxHeight);
    return size;
  }

  private notify(method: string, params: unknown): void {
    if (!this.closed) this.opts.post({ jsonrpc: "2.0", method, params });
  }

  private answer(id: string | number, result: unknown): void {
    if (!this.closed) this.opts.post({ jsonrpc: "2.0", id, result });
  }

  private fail(id: string | number, code: number, message: string): void {
    if (!this.closed) this.opts.post({ jsonrpc: "2.0", id, error: { code, message } });
  }

  private failWith(id: string | number, code: number, message: string, data: unknown): void {
    if (!this.closed) this.opts.post({ jsonrpc: "2.0", id, error: { code, message, data } });
  }
}

/** `artifact`'s state moved to `row`: every frame of it open in this client is told. */
function stateChanged(artifact: string, row: ArtifactState): void {
  for (const b of stateful) if (b.stateArtifact === artifact) b.tellState(row);
}

function keyOf(params: Record<string, unknown>): EditorKey | null {
  if (typeof params["key"] !== "string" || params["key"] === "") return null;
  return {
    key: params["key"],
    ctrlKey: params["ctrlKey"] === true,
    metaKey: params["metaKey"] === true,
    shiftKey: params["shiftKey"] === true,
    altKey: params["altKey"] === true,
  };
}

/**
 * Whether a key pressed is one written as CodeMirror writes a binding (`Mod-k`, `Shift-Mod-p`):
 * `Mod` is Cmd on a Mac and Ctrl elsewhere. The editor uses it to hand back the host's keys.
 */
export function keyMatches(binding: string, e: EditorKey, mac: boolean): boolean {
  const parts = binding.split("-");
  const name = parts.pop();
  if (!name) return false;
  const want = { ctrl: false, meta: false, shift: false, alt: false };
  for (const p of parts) {
    if (p === "Mod") want[mac ? "meta" : "ctrl"] = true;
    else if (p === "Ctrl") want.ctrl = true;
    else if (p === "Cmd" || p === "Meta") want.meta = true;
    else if (p === "Shift") want.shift = true;
    else if (p === "Alt") want.alt = true;
    else return false;
  }
  return (
    e.key.toLowerCase() === name.toLowerCase() &&
    e.ctrlKey === want.ctrl &&
    e.metaKey === want.meta &&
    e.shiftKey === want.shift &&
    e.altKey === want.alt
  );
}

function resultOf(r: ViewCallResult): { content: Array<{ type: "text"; text: string }>; isError: boolean } {
  return { content: [{ type: "text", text: r.text }], isError: r.isError };
}

/** A `tool_call_completed`'s view, where it names one. */
export function toolViewOf(v: unknown): ToolView | undefined {
  if (typeof v !== "object" || v === null) return undefined;
  const o = v as Record<string, unknown>;
  if (typeof o["id"] !== "string" || typeof o["link"] !== "string") return undefined;
  return { id: o["id"], server: typeof o["server"] === "string" ? o["server"] : "", link: o["link"], blocked: Array.isArray(o["blocked"]) ? o["blocked"] : [] };
}

/** A view's id from a console link, `#/views/<id>`. */
export function viewIdOfLink(link: string): string | null {
  const m = /#\/views\/(vw_[A-Za-z0-9_-]+)$/.exec(link);
  return m ? m[1]! : null;
}
