// The code editor's page (troupe #1351), spoken to by the host's own half of the bridge
// (`ViewBridge` with `files`) over a pair of queues, as the Files view speaks to it: a file
// opens, is edited and saved with the hash it was read at; a save over the session's change
// is refused and settled by the host; a change the session announces reloads a clean file and
// marks a dirty one; a follower's file is read-only; the host's own key is handed back.

import { afterEach, describe, expect, it } from "vitest";
import { ViewBridge } from "@troupe/client/views";
import type { EditorKey, EditorSaved, ViewFiles } from "@troupe/client/views";
import { startEditor } from "../src/editor";
import type { Editor } from "../src/editor";

const tick = () => new Promise((r) => setTimeout(r, 0));
async function settle(): Promise<void> {
  for (let i = 0; i < 10; i++) await tick();
}

// The session's files as the host sees them: text and a hash that moves with each write.
class Session {
  files = new Map<string, string>();
  hashes = new Map<string, string>();
  private n = 0;
  write(path: string, text: string): string {
    this.files.set(path, text);
    const hash = `sha256:${++this.n}`;
    this.hashes.set(path, hash);
    return hash;
  }
}

function setUp(opts: { readOnly?: boolean } = {}) {
  const session = new Session();
  const read = new Map<string, string>();
  const refusals: Array<{ path: string; hash: string | null; mine: string }> = [];
  const keys: EditorKey[] = [];
  let toFrame: (m: unknown) => void = () => undefined;
  const files: ViewFiles = {
    readOnly: opts.readOnly ?? false,
    keys: ["Mod-k"],
    palette: "signal",
    read: async (path) => {
      const content = session.files.get(path);
      if (content === undefined) throw new Error(`${path}: not found`);
      const hash = session.hashes.get(path)!;
      read.set(path, hash);
      return opts.readOnly ? { path, content, hash, readOnly: true, why: "You follow this session, so its files open read-only." } : { path, content, hash, readOnly: false };
    },
    write: async (path, content): Promise<EditorSaved> => {
      const now = session.hashes.get(path) ?? null;
      if (now !== read.get(path)) {
        refusals.push({ path, hash: now, mine: content });
        return { conflict: { path, hash: now, reason: `${path} changed since it was read; nothing was written` } };
      }
      const hash = session.write(path, content);
      read.set(path, hash);
      return { saved: { path, hash } };
    },
    key: (k) => keys.push(k),
  };
  const host = new ViewBridge({
    view: { id: "editor", server: "", tool: null },
    context: { theme: "light", locale: "en", stage: { maxWidth: 800, maxHeight: 600 } },
    post: (m) => queueMicrotask(() => toFrame(m)),
    ask: async () => false,
    call: async () => ({ text: "", isError: true }),
    files,
  });
  document.body.innerHTML = '<main id="editor"></main>';
  const root = document.getElementById("editor")!;
  const editor = startEditor(root, {
    post: (m) => queueMicrotask(() => host.receive(m)),
    listen: (on) => {
      toFrame = on;
    },
  });
  // What the host does when the person keeps theirs or takes the file's beside the editor.
  const keepMine = (path: string) => {
    const r = refusals.at(-1)!;
    const hash = session.write(path, r.mine);
    read.set(path, hash);
    host.fileSettled(path, hash, r.mine, false);
  };
  const takeTheirs = (path: string) => {
    const hash = session.hashes.get(path)!;
    read.set(path, hash);
    host.fileSettled(path, hash, session.files.get(path)!, true);
  };
  return { session, host, editor, root, refusals, keys, keepMine, takeTheirs };
}

function type(editor: Editor, text: string): void {
  editor.view.dispatch({ changes: { from: editor.view.state.doc.length, insert: text } });
}

function foot(root: HTMLElement): string {
  return root.querySelector(".foot")?.textContent ?? "";
}

afterEach(() => {
  document.body.innerHTML = "";
});

describe("the code editor", () => {
  it("opens a file the host chose, in the palette and mode it said, and saves an edit the session then holds", async () => {
    const { session, host, editor, root } = setUp();
    session.write("lib/a.ex", "defmodule A do\nend\n");
    host.openFile("lib/a.ex");
    await settle();
    expect(document.documentElement.getAttribute("data-theme")).toBe("signal");
    expect(document.documentElement.getAttribute("data-mode")).toBe("light");
    expect(editor.view.state.doc.toString()).toBe("defmodule A do\nend\n");
    expect(root.querySelector(".tab-name")?.textContent).toBe("a.ex");

    type(editor, "# more\n");
    await settle();
    expect(root.querySelector(".mark.dirty")).not.toBeNull();
    expect(foot(root)).toContain("Not saved");

    await editor.save();
    expect(session.files.get("lib/a.ex")).toBe("defmodule A do\nend\n# more\n");
    expect(root.querySelector(".mark.dirty")).toBeNull();
    expect(foot(root)).toContain("Saved lib/a.ex.");
  });

  it("is refused a save over the session's change, keeps the person's text, and takes what the host settled", async () => {
    const { session, host, editor, root, refusals, keepMine } = setUp();
    session.write("notes.md", "one\n");
    host.openFile("notes.md");
    await settle();
    type(editor, "mine\n");
    session.write("notes.md", "the agent's\n");

    await editor.save();
    expect(refusals).toHaveLength(1);
    expect(session.files.get("notes.md")).toBe("the agent's\n");
    expect(editor.view.state.doc.toString()).toBe("one\nmine\n");
    expect(foot(root)).toContain("Choose beside the editor");

    keepMine("notes.md");
    await settle();
    expect(session.files.get("notes.md")).toBe("one\nmine\n");
    expect(root.querySelector(".mark.dirty")).toBeNull();
    // The next save is held to what was kept, so it goes.
    type(editor, "more\n");
    await editor.save();
    expect(session.files.get("notes.md")).toBe("one\nmine\nmore\n");
  });

  it("takes the file's text when the person chose it beside the editor", async () => {
    const { session, host, editor, takeTheirs } = setUp();
    session.write("notes.md", "one\n");
    host.openFile("notes.md");
    await settle();
    type(editor, "mine\n");
    session.write("notes.md", "the agent's\n");
    await editor.save();
    takeTheirs("notes.md");
    await settle();
    expect(editor.view.state.doc.toString()).toBe("the agent's\n");
    type(editor, "and mine\n");
    await editor.save();
    expect(session.files.get("notes.md")).toBe("the agent's\nand mine\n");
  });

  it("reloads a clean file the session changed, and marks a dirty one with a reload that drops the edits", async () => {
    const { session, host, editor, root } = setUp();
    session.write("a.txt", "a\n");
    session.write("b.txt", "b\n");
    host.openFile("a.txt");
    await settle();
    host.fileChanged("a.txt", session.write("a.txt", "a, by the agent\n"));
    await settle();
    expect(editor.view.state.doc.toString()).toBe("a, by the agent\n");
    expect(foot(root)).toContain("reloaded");

    type(editor, "mine\n");
    host.fileChanged("a.txt", session.write("a.txt", "a, again\n"));
    await settle();
    expect(editor.view.state.doc.toString()).toBe("a, by the agent\nmine\n");
    expect(root.querySelector(".mark.outside")).not.toBeNull();
    const reload = [...root.querySelectorAll<HTMLButtonElement>(".notice button")].find((b) => b.textContent?.startsWith("Reload"));
    expect(reload).toBeDefined();
    reload!.click();
    await settle();
    expect(editor.view.state.doc.toString()).toBe("a, again\n");

    // A change it made itself, announced back, changes nothing.
    type(editor, "x");
    await editor.save();
    host.fileChanged("a.txt", session.hashes.get("a.txt")!);
    await settle();
    expect(editor.view.state.doc.toString()).toBe("a, again\nx");
  });

  it("opens a follower's files read-only, says why, and sends no save", async () => {
    const { session, host, editor, root } = setUp({ readOnly: true });
    session.write("notes.md", "one\n");
    host.openFile("notes.md");
    await settle();
    expect(editor.view.state.readOnly).toBe(true);
    expect(root.querySelector(".mark.ro")).not.toBeNull();
    expect(root.querySelector(".notice")?.textContent).toContain("You follow this session");
    await editor.save();
    expect(session.files.get("notes.md")).toBe("one\n");
  });

  it("keeps several files in tabs, each with its own text, and asks twice before closing one with unsaved edits", async () => {
    const { session, host, editor, root } = setUp();
    session.write("a.txt", "a\n");
    session.write("b.txt", "b\n");
    host.openFile("a.txt");
    await settle();
    type(editor, "edit\n");
    host.openFile("b.txt");
    await settle();
    expect(editor.view.state.doc.toString()).toBe("b\n");
    const tabs = () => [...root.querySelectorAll<HTMLElement>(".tab")];
    expect(tabs()).toHaveLength(2);
    tabs()[0]!.querySelector<HTMLButtonElement>(".tab-name")!.click();
    expect(editor.view.state.doc.toString()).toBe("a\nedit\n");
    tabs()[0]!.querySelector<HTMLButtonElement>(".tab-close")!.click();
    expect(tabs()).toHaveLength(2);
    expect(foot(root)).toContain("Close it again");
    tabs()[0]!.querySelector<HTMLButtonElement>(".tab-close")!.click();
    expect(tabs()).toHaveLength(1);
    expect(editor.view.state.doc.toString()).toBe("b\n");
  });

  it("hands the host's own shortcut back to it, and keeps save for itself", async () => {
    const { session, host, keys } = setUp();
    session.write("a.txt", "a\n");
    host.openFile("a.txt");
    await settle();
    document.dispatchEvent(new KeyboardEvent("keydown", { key: "k", ctrlKey: true, bubbles: true }));
    document.dispatchEvent(new KeyboardEvent("keydown", { key: "s", ctrlKey: true, bubbles: true }));
    await settle();
    expect(keys).toEqual([{ key: "k", ctrlKey: true, metaKey: false, shiftKey: false, altKey: false }]);
  });

  it("says where it opens from when its host offers no files", async () => {
    document.body.innerHTML = '<main id="editor"></main>';
    const root = document.getElementById("editor")!;
    let toFrame: (m: unknown) => void = () => undefined;
    const host = new ViewBridge({
      view: { id: "vw_1", server: "notes", tool: null },
      context: { theme: "dark", locale: "en", stage: { maxWidth: 800, maxHeight: 600 } },
      post: (m) => queueMicrotask(() => toFrame(m)),
      ask: async () => false,
      call: async () => ({ text: "", isError: true }),
    });
    startEditor(root, { post: (m) => queueMicrotask(() => host.receive(m)), listen: (on) => (toFrame = on) });
    await settle();
    expect(root.querySelector(".empty")?.textContent).toContain("Files view");
  });
});
