// The Files view frames the code editor (troupe #1351) and answers its file methods over the
// bridge: a file chosen in the list opens in the viewer, whose Edit opens it in the frame,
// read with `fs.read`; a save goes with
// the hash that read gave; a save over the agent's change is refused, and the file as it is
// now is shown beside the editor with Keep mine, Take the file's and Copy mine; an `fs_changed`
// is passed on; a follower's files open read-only. No page loads in jsdom's frame, so the
// test speaks the editor's half itself, posting from the frame's window as the page would.

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { WebSocket as NodeWebSocket } from "ws";
import { DaemonClient, EDITOR_FILES, EDITOR_METHODS } from "@troupe/client";
import type { SessionView } from "@troupe/client";
import { EDITOR_SANDBOX, Files, readOnlyWhy } from "../src/views/Files";
import { FakeDaemon } from "../../../packages/client/test/support/daemon.js";
import { agentHash } from "../../../packages/client/test/support/agents.js";
import { button, render, sees, waitFor } from "./support";

globalThis.WebSocket = NodeWebSocket as unknown as typeof WebSocket;

let daemon: FakeDaemon;
let client: DaemonClient;
let unmount: (() => void) | null = null;
const copied: string[] = [];

beforeEach(async () => {
  daemon = new FakeDaemon({ osUser: "ada" });
  await daemon.start();
  client = new DaemonClient({ transport: "ws", port: daemon.port, token: daemon.token });
  Object.defineProperty(navigator, "clipboard", { value: { writeText: async (t: string) => void copied.push(t) }, configurable: true });
});

afterEach(async () => {
  unmount?.();
  unmount = null;
  copied.length = 0;
  client.disconnect();
  await daemon.stop();
});

type Session = ReturnType<FakeDaemon["seed"]>;

async function open(): Promise<{ view: SessionView; session: Session }> {
  const session = daemon.seed("/home/ada/repo");
  daemon.files.set("notes.md", "as read\n");
  const view = await client.open(session.id, {}, () => undefined);
  // The fake daemon lists nothing; the list is not what this is about.
  view.fsList = async () => ({ path: ".", entries: [{ path: "notes.md", name: "notes.md", kind: "file", size: 8 }] });
  return { view, session };
}

// The editor's half: what the frame posts, and what it is sent.
async function frame(into = "Edit"): Promise<{ win: Window; got: any[]; ask: (method: string, params: Record<string, unknown>) => Promise<any>; notify: (method: string, params?: Record<string, unknown>) => void }> {
  (await waitFor(() => button("notes.md"), "the file in the list")).click();
  const viewer = await waitFor(() => document.querySelector<HTMLElement>("[role=dialog]"), "the file's viewer");
  (await waitFor(() => button(into, viewer), `${into} at the viewer's head`)).click();
  await waitFor(() => !document.querySelector("[role=dialog]"), "the viewer closed for the editor");
  const el = await waitFor(() => document.querySelector<HTMLIFrameElement>("iframe.file-editor"), "the editor's frame");
  expect(el.getAttribute("sandbox")).toBe(EDITOR_SANDBOX);
  expect(el.getAttribute("src")).toMatch(/editor\/index\.html$/);
  const win = el.contentWindow!;
  const got: any[] = [];
  win.addEventListener("message", (e) => got.push(e.data));
  el.dispatchEvent(new Event("load"));
  let n = 0;
  const post = (data: unknown) => window.dispatchEvent(new MessageEvent("message", { data, source: win }));
  const ask = async (method: string, params: Record<string, unknown>) => {
    const id = `t${++n}`;
    post({ jsonrpc: "2.0", id, method, params });
    return waitFor(() => got.find((m) => m.id === id), `the answer to ${method}`);
  };
  return { win, got, ask, notify: (method, params = {}) => post({ jsonrpc: "2.0", method, params }) };
}

describe("the Files view's editor", () => {
  it("opens the chosen file in the frame, saves with the hash it read, and shows the agent's change beside it when a save is refused", async () => {
    const { view } = await open();
    unmount = render(<Files view={view} readOnly={false} />).unmount;
    await sees("Choose a file to read it; Edit at its head opens it in the editor.");
    const f = await frame();

    const init = await f.ask("ui/initialize", {});
    expect(init.result.hostCapabilities[EDITOR_FILES]).toMatchObject({ readOnly: false, keys: ["Mod-k"] });
    f.notify("ui/notifications/initialized");
    await waitFor(() => f.got.find((m) => m.method === EDITOR_METHODS.open && m.params.path === "notes.md"), "the file the person chose");

    const read = await f.ask(EDITOR_METHODS.read, { path: "notes.md" });
    expect(read.result).toEqual({ path: "notes.md", content: "as read\n", hash: agentHash("as read\n"), readOnly: false });

    const saved = await f.ask(EDITOR_METHODS.upload, { path: "notes.md", content: "mine\n" });
    expect(saved.result.hash).toBe(agentHash("mine\n"));
    expect(daemon.files.get("notes.md")).toBe("mine\n");
    expect(daemon.calls.filter((c) => c.method === "fs.upload").at(-1)?.params["expected_hash"]).toBe(agentHash("as read\n"));

    // The agent writes while the person edits on.
    daemon.files.set("notes.md", "the agent's\n");
    const refused = await f.ask(EDITOR_METHODS.upload, { path: "notes.md", content: "mine, more\n" });
    expect(refused.error.code).toBe(-32006);
    expect(daemon.files.get("notes.md")).toBe("the agent's\n");
    const panel = await waitFor(() => document.querySelector<HTMLElement>(".file-refused"), "the refused save's choice");
    expect(panel.textContent).toContain("notes.md changed in the session since you opened it");
    expect(panel.querySelector("pre")?.textContent).toBe("the agent's\n");

    button("Copy mine", panel)!.click();
    await waitFor(() => copied.includes("mine, more\n"), "the person's version on the clipboard");
    await sees("Your version is on the clipboard.");

    button("Keep mine", panel)!.click();
    const settled = await waitFor(() => f.got.find((m) => m.method === EDITOR_METHODS.settled), "the settled save");
    expect(settled.params).toEqual({ path: "notes.md", hash: agentHash("mine, more\n"), content: "mine, more\n", replace: false });
    expect(daemon.files.get("notes.md")).toBe("mine, more\n");
    await waitFor(() => !document.querySelector(".file-refused"), "the choice gone");
  });

  it("takes the file's when the person chooses it, and passes the session's changes on", async () => {
    const { view, session } = await open();
    unmount = render(<Files view={view} readOnly={false} />).unmount;
    const f = await frame();
    await f.ask("ui/initialize", {});
    f.notify("ui/notifications/initialized");
    await f.ask(EDITOR_METHODS.read, { path: "notes.md" });

    daemon.files.set("notes.md", "the agent's\n");
    session.log.append("fs_changed", { path: "notes.md", hash: agentHash("the agent's\n"), size: 12 }, { kind: "session" });
    const changed = await waitFor(() => f.got.find((m) => m.method === EDITOR_METHODS.changed), "the change passed on");
    expect(changed.params).toEqual({ path: "notes.md", hash: agentHash("the agent's\n") });

    await f.ask(EDITOR_METHODS.upload, { path: "notes.md", content: "mine\n" });
    const panel = await waitFor(() => document.querySelector<HTMLElement>(".file-refused"), "the refused save's choice");
    button("Take the file's", panel)!.click();
    const settled = await waitFor(() => f.got.find((m) => m.method === EDITOR_METHODS.settled), "the settled save");
    expect(settled.params).toEqual({ path: "notes.md", hash: agentHash("the agent's\n"), content: "the agent's\n", replace: true });
    expect(daemon.files.get("notes.md")).toBe("the agent's\n");

    // What it read again is what the next save is held to.
    const next = await f.ask(EDITOR_METHODS.upload, { path: "notes.md", content: "the agent's\nand mine\n" });
    expect(next.result.hash).toBe(agentHash("the agent's\nand mine\n"));
  });

  it("opens a follower's files read-only and refuses their save without sending it", async () => {
    const { view } = await open();
    unmount = render(<Files view={view} readOnly={true} />).unmount;
    await sees("Choose a file to read it. You follow this session, so its files open read-only.");
    const f = await frame("Open in the editor");
    const init = await f.ask("ui/initialize", {});
    expect(init.result.hostCapabilities[EDITOR_FILES].readOnly).toBe(true);
    const read = await f.ask(EDITOR_METHODS.read, { path: "notes.md" });
    expect(read.result).toMatchObject({ readOnly: true, why: "You follow this session, so its files open read-only." });
    const save = await f.ask(EDITOR_METHODS.upload, { path: "notes.md", content: "x" });
    expect(save.error.code).toBe(-32004);
    expect(daemon.calls.some((c) => c.method === "fs.upload")).toBe(false);
  });

  it("hands a key the app answers, pressed in the editor, back to the app's window", async () => {
    const { view } = await open();
    unmount = render(<Files view={view} readOnly={false} />).unmount;
    const f = await frame();
    await f.ask("ui/initialize", {});
    const pressed: string[] = [];
    const on = (e: KeyboardEvent) => pressed.push(`${e.ctrlKey ? "Ctrl-" : ""}${e.key}`);
    window.addEventListener("keydown", on);
    f.notify(EDITOR_METHODS.key, { key: "k", ctrlKey: true });
    await waitFor(() => pressed.length > 0, "the key handed back");
    window.removeEventListener("keydown", on);
    expect(pressed).toEqual(["Ctrl-k"]);
  });
});

describe("which files open read-only", () => {
  const text = { path: "notes.md", content: "text\n", size: 5 };
  it("a follower's, a server that does not check a save, the scratchpad, past 1 MiB, and what is not text", () => {
    expect(readOnlyWhy(text, false, true)).toBeNull();
    expect(readOnlyWhy(text, true, true)).toContain("You follow this session");
    expect(readOnlyWhy(text, false, false)).toContain("does not hold a save to what was read");
    expect(readOnlyWhy({ ...text, path: "scratch:/plan" }, false, true)).toContain("scratchpad");
    expect(readOnlyWhy({ ...text, size: 1_048_577 }, false, true)).toContain("Past 1 MiB");
    expect(readOnlyWhy({ ...text, content: "a\u0000b" }, false, true)).toContain("not text");
  });
});
