// The code editor's page (troupe #1351): CodeMirror 6, in a frame the Troupe app's Files view
// opened, spoken to over MCP Apps and the host's own `troupe/` file methods (see
// `EDITOR_METHODS` in the client's `views.ts`). It reads and saves a file only by asking the
// host, which holds the session and the hash each read gave; the page holds no token, reaches
// no server and keeps nothing once it is closed.
//
// A save the host refuses because the file changed since it was read is not settled here: the
// host shows the file as it is now beside the editor and the person chooses there, and the
// host tells this page what they chose (`troupe/fs.settled`). A change the session announces
// (`troupe/fs.changed`) reloads a file with no unsaved edits and marks one with them.

import { closeBrackets, closeBracketsKeymap } from "@codemirror/autocomplete";
import { defaultKeymap, history, historyKeymap, indentWithTab } from "@codemirror/commands";
import { bracketMatching, indentOnInput } from "@codemirror/language";
import { gotoLine, highlightSelectionMatches, openSearchPanel, search, searchKeymap } from "@codemirror/search";
import { EditorState } from "@codemirror/state";
import type { Extension } from "@codemirror/state";
import {
  EditorView,
  crosshairCursor,
  drawSelection,
  highlightActiveLine,
  highlightActiveLineGutter,
  highlightSpecialChars,
  keymap,
  lineNumbers,
  rectangularSelection,
} from "@codemirror/view";
import { EDITOR_CONFLICT, EDITOR_FILES, EDITOR_METHODS, MCP_APPS_VERSION, keyMatches } from "@troupe/client/views";
import type { EditorFile } from "@troupe/client/views";
import { languageFor } from "./languages";
import { appTheme } from "./theme";

/** How the page reaches its host: a message out, and every message in. */
export interface HostPort {
  post: (message: unknown) => void;
  listen: (on: (message: unknown) => void) => void;
}

interface Tab {
  path: string;
  state: EditorState;
  /** The hash of the file as last read or saved, and its text then. */
  hash: string;
  saved: string;
  readOnly: boolean;
  why?: string;
  /** The session changed the file while this tab had unsaved edits. */
  changedOutside: boolean;
  /** A save was refused; the person chooses beside the editor. */
  refused: boolean;
  /** Close was pressed once over unsaved edits. */
  closing: boolean;
}

type Rpc = { id?: string | number; method?: string; params?: Record<string, unknown>; result?: unknown; error?: { code: number; message: string; data?: unknown } };

class RpcError extends Error {
  constructor(
    readonly code: number,
    message: string,
  ) {
    super(message);
  }
}

// The handshake names the app's version, which the host does not read. It is a constant, not
// the package's version: the committed build must not change when a release bumps that.
const HANDSHAKE_VERSION = "1";

const MAC = typeof navigator !== "undefined" && /Mac|iPhone|iPad/.test(navigator.platform || navigator.userAgent);

/** Start the editor in `root`, speaking to its host through `port`. */
export function startEditor(root: HTMLElement, port: HostPort, doc: Document = document): Editor {
  return new Editor(root, port, doc);
}

export class Editor {
  private readonly tabs = new Map<string, Tab>();
  private active: string | null = null;
  private next = 1;
  private readonly pending = new Map<string | number, { resolve: (v: unknown) => void; reject: (e: Error) => void }>();
  private hostKeys: string[] = [];
  private offered = false;
  private status = "";
  /** The CodeMirror view the tabs take turns in. */
  readonly view: EditorView;
  private readonly bar: HTMLElement;
  private readonly notice: HTMLElement;
  private readonly foot: HTMLElement;
  private readonly empty: HTMLElement;

  constructor(
    root: HTMLElement,
    private readonly port: HostPort,
    private readonly doc: Document,
  ) {
    root.classList.add("editor");
    this.bar = el(doc, "div", "tabs");
    this.bar.setAttribute("role", "tablist");
    this.bar.setAttribute("aria-label", "Open files");
    this.notice = el(doc, "div", "notice");
    this.notice.setAttribute("role", "status");
    const host = el(doc, "div", "cm-host");
    this.empty = el(doc, "p", "empty");
    this.empty.textContent = "Opening the editor…";
    this.foot = el(doc, "footer", "foot");
    this.foot.setAttribute("aria-live", "polite");
    root.append(this.bar, this.notice, host, this.empty, this.foot);
    this.view = new EditorView({ parent: host, state: EditorState.create({ doc: "", extensions: this.extensions(true) }) });
    host.hidden = true;
    port.listen((m) => this.receive(m));
    doc.addEventListener("keydown", (e) => this.handBack(e), true);
    void this.initialize();
  }

  // -- talking to the host -------------------------------------------------------------

  private async initialize(): Promise<void> {
    try {
      const r = (await this.request("ui/initialize", {
        protocolVersion: MCP_APPS_VERSION,
        appInfo: { name: "troupe-editor", version: HANDSHAKE_VERSION },
        appCapabilities: {},
      })) as { hostContext?: { theme?: string }; hostCapabilities?: Record<string, unknown> };
      this.applyTheme(r.hostContext?.theme);
      const files = r.hostCapabilities?.[EDITOR_FILES] as { keys?: unknown; palette?: unknown } | undefined;
      this.offered = files !== undefined;
      if (files && Array.isArray(files.keys)) this.hostKeys = files.keys.filter((k): k is string => typeof k === "string");
      if (files && typeof files.palette === "string") this.doc.documentElement.setAttribute("data-theme", files.palette);
      this.empty.textContent = this.offered ? "Choose a file in the list to open it here." : "This editor opens a session's files from the Troupe app's Files view, and nowhere else.";
      this.post({ jsonrpc: "2.0", method: "ui/notifications/initialized", params: {} });
    } catch (e) {
      this.empty.textContent = `The editor could not start: ${messageOf(e)}`;
    }
  }

  private receive(data: unknown): void {
    if (typeof data !== "object" || data === null) return;
    const m = data as Rpc;
    if (m.method === undefined && m.id !== undefined) {
      const waiting = this.pending.get(m.id);
      if (!waiting) return;
      this.pending.delete(m.id);
      if (m.error) waiting.reject(new RpcError(m.error.code, m.error.message));
      else waiting.resolve(m.result);
      return;
    }
    const p = m.params ?? {};
    const path = typeof p["path"] === "string" ? p["path"] : "";
    switch (m.method) {
      case EDITOR_METHODS.open:
        if (path && this.offered) void this.open(path);
        return;
      case EDITOR_METHODS.changed:
        if (path) void this.changed(path, typeof p["hash"] === "string" ? p["hash"] : null);
        return;
      case EDITOR_METHODS.settled:
        if (path && typeof p["hash"] === "string" && typeof p["content"] === "string") this.settled(path, p["hash"], p["content"], p["replace"] === true);
        return;
      case "ui/notifications/host-context-changed":
        this.applyTheme(p["theme"]);
        return;
      case "ui/resource-teardown":
        if (m.id !== undefined) this.post({ jsonrpc: "2.0", id: m.id, result: {} });
        return;
      default:
        if (m.id !== undefined && m.method) this.post({ jsonrpc: "2.0", id: m.id, error: { code: -32601, message: `The editor does not answer ${m.method}.` } });
    }
  }

  private request(method: string, params: Record<string, unknown>): Promise<unknown> {
    const id = `e${this.next++}`;
    return new Promise((resolve, reject) => {
      this.pending.set(id, { resolve, reject });
      this.post({ jsonrpc: "2.0", id, method, params });
    });
  }

  private post(m: unknown): void {
    this.port.post(m);
  }

  // A key the host's own shortcuts answer, pressed here, is handed back to it rather than
  // lost in the frame: the frame keeps save, find and go-to-line, and the rest of its own.
  private handBack(e: KeyboardEvent): void {
    const pressed = { key: e.key, ctrlKey: e.ctrlKey, metaKey: e.metaKey, shiftKey: e.shiftKey, altKey: e.altKey };
    if (!this.hostKeys.some((k) => keyMatches(k, pressed, MAC))) return;
    e.preventDefault();
    e.stopPropagation();
    this.post({ jsonrpc: "2.0", method: EDITOR_METHODS.key, params: pressed });
  }

  private applyTheme(theme: unknown): void {
    if (theme === "light" || theme === "dark") this.doc.documentElement.setAttribute("data-mode", theme);
  }

  // -- files -----------------------------------------------------------------------------

  /** Open `path` in a tab of its own, or bring its tab forward. */
  async open(path: string): Promise<void> {
    if (this.tabs.has(path)) return this.activate(path);
    this.say(`Opening ${path}…`);
    try {
      const file = (await this.request(EDITOR_METHODS.read, { path })) as EditorFile;
      if (this.tabs.has(file.path)) return this.activate(file.path);
      this.tabs.set(file.path, {
        path: file.path,
        state: this.stateFor(file.path, file.content, file.readOnly),
        hash: file.hash,
        saved: file.content,
        readOnly: file.readOnly,
        ...(file.why ? { why: file.why } : {}),
        changedOutside: false,
        refused: false,
        closing: false,
      });
      this.say("");
      this.activate(file.path);
    } catch (e) {
      this.say(`${path} could not be opened: ${messageOf(e)}`);
    }
  }

  /** Save the tab in front, held to the hash it was read at. */
  async save(): Promise<void> {
    const tab = this.current();
    if (!tab) return;
    if (tab.readOnly) return this.say(tab.why ?? `${tab.path} is read-only here.`);
    const content = this.text(tab);
    if (content === tab.saved && !tab.refused) return this.say("No changes to save.");
    this.say(`Saving ${tab.path}…`);
    try {
      const r = (await this.request(EDITOR_METHODS.upload, { path: tab.path, content })) as { hash: string };
      tab.hash = r.hash;
      tab.saved = content;
      tab.refused = false;
      tab.changedOutside = false;
      this.say(`Saved ${tab.path}.`);
    } catch (e) {
      if (e instanceof RpcError && e.code === EDITOR_CONFLICT) {
        tab.refused = true;
        this.say(`Not saved: ${tab.path} changed in the session since you opened it. Choose beside the editor which to keep.`);
      } else {
        this.say(`Not saved: ${messageOf(e)}`);
      }
    }
    this.render();
  }

  private async changed(path: string, hash: string | null): Promise<void> {
    const tab = this.tabs.get(path);
    if (!tab || hash === tab.hash) return;
    if (this.dirty(tab)) {
      tab.changedOutside = true;
      return this.render();
    }
    await this.reload(tab);
  }

  private async reload(tab: Tab): Promise<void> {
    try {
      const file = (await this.request(EDITOR_METHODS.read, { path: tab.path })) as EditorFile;
      tab.hash = file.hash;
      tab.saved = file.content;
      tab.changedOutside = false;
      tab.refused = false;
      this.replace(tab, file.content);
      this.say(`${tab.path} changed in the session and was reloaded.`);
    } catch (e) {
      this.say(`${tab.path} could not be reloaded: ${messageOf(e)}`);
    }
  }

  private settled(path: string, hash: string, content: string, replace: boolean): void {
    const tab = this.tabs.get(path);
    if (!tab) return;
    tab.hash = hash;
    tab.saved = content;
    tab.refused = false;
    tab.changedOutside = false;
    if (replace) this.replace(tab, content);
    this.say(replace ? `${path} now shows the file as it is in the session.` : `Saved ${path} over the session's change.`);
  }

  // -- tabs and drawing ------------------------------------------------------------------

  private stateFor(path: string, content: string, readOnly: boolean): EditorState {
    const language = languageFor(path);
    return EditorState.create({ doc: content, extensions: [...this.extensions(readOnly), ...(language ? [language] : [])] });
  }

  private extensions(readOnly: boolean): Extension[] {
    return [
      lineNumbers(),
      highlightActiveLineGutter(),
      highlightSpecialChars(),
      history(),
      drawSelection(),
      EditorState.allowMultipleSelections.of(true),
      indentOnInput(),
      bracketMatching(),
      closeBrackets(),
      rectangularSelection(),
      crosshairCursor(),
      highlightActiveLine(),
      highlightSelectionMatches(),
      search({ top: true }),
      EditorState.readOnly.of(readOnly),
      keymap.of([
        { key: "Mod-s", run: () => (void this.save(), true), preventDefault: true },
        { key: "Mod-f", run: openSearchPanel, preventDefault: true },
        { key: "Mod-g", run: gotoLine, preventDefault: true },
        ...closeBracketsKeymap,
        ...defaultKeymap,
        ...searchKeymap,
        ...historyKeymap,
        indentWithTab,
      ]),
      EditorView.updateListener.of((u) => {
        if (u.docChanged || u.selectionSet) this.renderLater();
      }),
      EditorView.contentAttributes.of({ "aria-label": "File text" }),
      appTheme(),
    ];
  }

  private activate(path: string): void {
    const tab = this.tabs.get(path);
    if (!tab) return;
    if (this.active && this.active !== path) {
      const was = this.tabs.get(this.active);
      if (was) was.state = this.view.state;
    }
    this.active = path;
    this.view.setState(tab.state);
    this.render();
    this.view.focus();
  }

  private close(path: string): void {
    const tab = this.tabs.get(path);
    if (!tab) return;
    if (this.active === path) tab.state = this.view.state;
    if (this.dirty(tab) && !tab.closing) {
      tab.closing = true;
      this.say(`${path} has changes that are not saved. Close it again to drop them.`);
      return this.render();
    }
    this.tabs.delete(path);
    if (this.active === path) {
      this.active = null;
      const left = [...this.tabs.keys()].pop();
      if (left) return this.activate(left);
    }
    this.say("");
    this.render();
  }

  private replace(tab: Tab, content: string): void {
    if (this.active === tab.path) {
      const head = Math.min(this.view.state.selection.main.head, content.length);
      this.view.dispatch({ changes: { from: 0, to: this.view.state.doc.length, insert: content }, selection: { anchor: head } });
      tab.state = this.view.state;
    } else {
      tab.state = tab.state.update({ changes: { from: 0, to: tab.state.doc.length, insert: content } }).state;
    }
    this.render();
  }

  private current(): Tab | undefined {
    return this.active ? this.tabs.get(this.active) : undefined;
  }

  private text(tab: Tab): string {
    return (this.active === tab.path ? this.view.state : tab.state).doc.toString();
  }

  private dirty(tab: Tab): boolean {
    return this.text(tab) !== tab.saved;
  }

  private say(words: string): void {
    this.status = words;
    this.render();
  }

  private scheduled = false;
  private renderLater(): void {
    if (this.scheduled) return;
    this.scheduled = true;
    queueMicrotask(() => {
      this.scheduled = false;
      this.render();
    });
  }

  private render(): void {
    const d = this.doc;
    this.bar.replaceChildren(
      ...[...this.tabs.values()].map((tab) => {
        const dirty = this.dirty(tab);
        const box = el(d, "span", "tab");
        box.dataset["active"] = String(tab.path === this.active);
        const name = el(d, "button", "tab-name");
        name.setAttribute("role", "tab");
        name.setAttribute("aria-selected", String(tab.path === this.active));
        name.title = tab.path;
        name.textContent = tab.path.split("/").pop() ?? tab.path;
        name.addEventListener("click", () => this.activate(tab.path));
        box.append(name);
        if (dirty) box.append(mark(d, "dirty", "●", "Not saved"));
        if (tab.changedOutside || tab.refused) box.append(mark(d, "outside", "changed", "Changed in the session"));
        if (tab.readOnly) box.append(mark(d, "ro", "read-only", "Read-only"));
        const shut = el(d, "button", "tab-close");
        shut.setAttribute("aria-label", `Close ${tab.path}`);
        shut.textContent = "×";
        shut.addEventListener("click", () => this.close(tab.path));
        box.append(shut);
        return box;
      }),
    );

    const tab = this.current();
    const host = this.view.dom.parentElement;
    if (host) host.hidden = !tab;
    this.empty.hidden = Boolean(tab);
    this.notice.replaceChildren();
    if (tab?.changedOutside && !tab.refused) {
      const p = el(d, "p", "");
      p.textContent = `${tab.path} changed in the session while you were editing it. `;
      const reload = el(d, "button", "");
      reload.textContent = "Reload it, dropping your changes";
      reload.addEventListener("click", () => void this.reload(tab));
      p.append(reload);
      this.notice.append(p);
    } else if (tab?.readOnly && tab.why) {
      const p = el(d, "p", "");
      p.textContent = tab.why;
      this.notice.append(p);
    }
    this.notice.hidden = this.notice.childElementCount === 0;

    if (tab) {
      const pos = this.view.state.selection.main.head;
      const line = this.view.state.doc.lineAt(pos);
      const where = `Line ${line.number}, column ${pos - line.from + 1}`;
      const state = tab.readOnly ? "Read-only" : this.dirty(tab) ? "Not saved" : "Saved";
      this.foot.textContent = [this.status || state, where, tab.path].join(" · ");
    } else {
      this.foot.textContent = this.status;
    }
  }
}

function el<K extends keyof HTMLElementTagNameMap>(d: Document, tag: K, cls: string): HTMLElementTagNameMap[K] {
  const e = d.createElement(tag);
  if (cls) e.className = cls;
  if (e instanceof HTMLButtonElement) e.type = "button";
  return e;
}

function mark(d: Document, cls: string, text: string, label: string): HTMLElement {
  const m = el(d, "span", `mark ${cls}`);
  m.textContent = text;
  m.title = label;
  m.setAttribute("aria-label", label);
  return m;
}

function messageOf(e: unknown): string {
  return e instanceof Error ? e.message : String(e);
}
