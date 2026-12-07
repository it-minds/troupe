// A view's bridge (troupe #1350): ui/initialize is answered with the person's theme, locale
// and display mode; the call's input and result go only once the view says it is ready; a
// tools/call is asked each time and runs only on a yes; a size is kept within the stage.

import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { EDITOR_CONFLICT, ErrorCodes, STATE_METHODS, STATE_MISMATCH, TroupeRpcError, savedState, EDITOR_FILES, EDITOR_METHODS, MCP_APPS_VERSION, VIEW_CALL_DECLINED, ViewBridge, keyMatches, toolViewOf, viewCallWords, viewIdOfLink } from "../src/index.js";
import type { ArtifactState, ArtifactStateSaved, ViewState, EditorKey, EditorSaved, ViewBridgeOptions, ViewCallAsk, ViewFiles } from "../src/index.js";

const settle = () => new Promise((r) => setTimeout(r, 0));

function bridge(over: Partial<ViewBridgeOptions> = {}) {
  const sent: any[] = [];
  const asked: ViewCallAsk[] = [];
  const ran: ViewCallAsk[] = [];
  const sizes: Array<{ width?: number; height?: number }> = [];
  let answer = true;
  const b = new ViewBridge({
    view: { id: "vw_1", server: "stub", tool: "greet" },
    context: { theme: "dark", locale: "en-GB", stage: { maxWidth: 800, maxHeight: 600 } },
    post: (m) => sent.push(m),
    ask: async (c) => (asked.push(c), answer),
    call: async (c) => (ran.push(c), { text: `Hello, ${String(c.arguments["name"])}!`, isError: false }),
    input: { name: "Ada" },
    result: { text: "Hello, Ada!", isError: false },
    resize: (s) => sizes.push(s),
    ...over,
  });
  return { b, sent, asked, ran, sizes, say: (yes: boolean) => (answer = yes) };
}

describe("a view's bridge", () => {
  it("answers ui/initialize with the theme, locale and display mode, and hands over the call once the view is ready", async () => {
    const { b, sent } = bridge();
    b.receive({ jsonrpc: "2.0", id: 1, method: "ui/initialize", params: { protocolVersion: MCP_APPS_VERSION } });
    await settle();
    assert.equal(sent.length, 1);
    const init = sent[0].result;
    assert.equal(sent[0].id, 1);
    assert.equal(init.protocolVersion, "2026-01-26");
    assert.deepEqual(
      { theme: init.hostContext.theme, locale: init.hostContext.locale, displayMode: init.hostContext.displayMode },
      { theme: "dark", locale: "en-GB", displayMode: "inline" },
    );
    assert.deepEqual(init.hostContext.containerDimensions, { maxWidth: 800, maxHeight: 600 });
    assert.ok(init.hostCapabilities.serverTools);

    // Nothing more until the view says it is ready.
    assert.equal(b.initialized, false);
    b.receive({ jsonrpc: "2.0", method: "ui/notifications/initialized" });
    assert.equal(b.initialized, true);
    assert.deepEqual(sent.slice(1), [
      { jsonrpc: "2.0", method: "ui/notifications/tool-input", params: { arguments: { name: "Ada" } } },
      { jsonrpc: "2.0", method: "ui/notifications/tool-result", params: { content: [{ type: "text", text: "Hello, Ada!" }], isError: false } },
    ]);

    b.setContext({ theme: "light", locale: "en-GB", stage: { maxWidth: 800, maxHeight: 600 } });
    assert.equal(sent.at(-1).method, "ui/notifications/host-context-changed");
    assert.equal(sent.at(-1).params.theme, "light");
  });

  it("asks the person about each call: a yes runs it, a no does not and the view is told", async () => {
    const { b, sent, asked, ran, say } = bridge();
    b.receive({ jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "greet", arguments: { name: "Bo" } } });
    await settle();
    assert.deepEqual(asked, [{ view: "vw_1", server: "stub", tool: "greet", arguments: { name: "Bo" } }]);
    assert.equal(ran.length, 1);
    assert.deepEqual(sent.at(-1), { jsonrpc: "2.0", id: 2, result: { content: [{ type: "text", text: "Hello, Bo!" }], isError: false } });

    // The same call again is asked again: no answer stands for the next one.
    say(false);
    b.receive({ jsonrpc: "2.0", id: 3, method: "tools/call", params: { name: "greet", arguments: { name: "Bo" } } });
    await settle();
    assert.equal(asked.length, 2);
    assert.equal(ran.length, 1);
    assert.deepEqual(sent.at(-1), { jsonrpc: "2.0", id: 3, error: { code: -32001, message: VIEW_CALL_DECLINED } });
  });

  it("puts one call to the person at a time", async () => {
    let release: (yes: boolean) => void = () => undefined;
    const asked: string[] = [];
    const { b } = bridge({ ask: (c) => (asked.push(String(c.arguments["name"])), new Promise((r) => (release = r))) });
    b.receive({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "greet", arguments: { name: "A" } } });
    b.receive({ jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "greet", arguments: { name: "B" } } });
    await settle();
    assert.deepEqual(asked, ["A"]);
    release(false);
    await settle();
    assert.deepEqual(asked, ["A", "B"]);
  });

  it("refuses a call with no tool or arguments that are not an object, and a method it does not offer", async () => {
    const { b, sent, asked } = bridge();
    b.receive({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { arguments: {} } });
    b.receive({ jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "greet", arguments: [1] } });
    b.receive({ jsonrpc: "2.0", id: 3, method: "ui/message", params: {} });
    b.receive({ jsonrpc: "2.0", id: 4, method: "ui/open-link", params: { url: "https://example.test" } });
    await settle();
    assert.equal(asked.length, 0);
    assert.deepEqual(sent.map((m) => m.error.code), [-32602, -32602, -32601, -32601]);
  });

  it("keeps a size the view asks for within the stage, and ignores what is not JSON-RPC", () => {
    const { b, sizes, sent } = bridge();
    b.receive({ jsonrpc: "2.0", method: "ui/notifications/size-changed", params: { width: 2000, height: 240.2 } });
    assert.deepEqual(sizes, [{ width: 800, height: 241 }]);
    b.receive("hello");
    b.receive({ method: "tools/call", id: 9 });
    assert.equal(sent.length, 0);
  });

  it("relays nothing once closed", async () => {
    const { b, sent, asked } = bridge();
    b.receive({ jsonrpc: "2.0", method: "ui/notifications/initialized" });
    b.close();
    const before = sent.length;
    assert.equal(sent.at(-1).method, "ui/resource-teardown");
    b.receive({ jsonrpc: "2.0", id: 5, method: "tools/call", params: { name: "greet" } });
    await settle();
    assert.equal(asked.length, 0);
    assert.equal(sent.length, before);
  });
});

// The code editor's file methods (troupe #1351): offered only to the frame the client opened
// as the editor, answered through the host's own reads and saves, a refused save answered
// with fs.upload's own conflict code.
function editor(over: Partial<ViewFiles> = {}) {
  const sent: any[] = [];
  const writes: Array<{ path: string; content: string }> = [];
  const keys: EditorKey[] = [];
  let next: EditorSaved = { saved: { path: "notes.md", hash: "sha256:2" } };
  const files: ViewFiles = {
    readOnly: false,
    keys: ["Mod-k"],
    palette: "signal",
    read: async (path) => ({ path, content: "one\n", hash: "sha256:1", readOnly: false }),
    write: async (path, content) => (writes.push({ path, content }), next),
    key: (k) => keys.push(k),
    ...over,
  };
  const b = new ViewBridge({
    view: { id: "editor", server: "", tool: null },
    context: { theme: "light", locale: "en", stage: { maxWidth: 800, maxHeight: 600 } },
    post: (m) => sent.push(m),
    ask: async () => false,
    call: async () => ({ text: "", isError: true }),
    files,
  });
  return { b, sent, writes, keys, refuseNext: (hash: string) => (next = { conflict: { path: "notes.md", hash, reason: "notes.md changed since it was read; nothing was written" } }) };
}

describe("the editor's file methods", () => {
  it("are said at ui/initialize, with whether the person may write, the palette and the host's keys", async () => {
    const { b, sent } = editor({ readOnly: true });
    b.receive({ jsonrpc: "2.0", id: 1, method: "ui/initialize", params: {} });
    await settle();
    assert.deepEqual(sent[0].result.hostCapabilities[EDITOR_FILES], { readOnly: true, keys: ["Mod-k"], palette: "signal" });
  });

  it("reads and saves through the host, and a refused save carries the file's hash under fs.upload's conflict code", async () => {
    const { b, sent, writes, refuseNext } = editor();
    b.receive({ jsonrpc: "2.0", id: "r1", method: EDITOR_METHODS.read, params: { path: "notes.md" } });
    await settle();
    assert.deepEqual(sent.at(-1), { jsonrpc: "2.0", id: "r1", result: { path: "notes.md", content: "one\n", hash: "sha256:1", readOnly: false } });

    b.receive({ jsonrpc: "2.0", id: "w1", method: EDITOR_METHODS.upload, params: { path: "notes.md", content: "two\n" } });
    await settle();
    assert.deepEqual(writes, [{ path: "notes.md", content: "two\n" }]);
    assert.deepEqual(sent.at(-1), { jsonrpc: "2.0", id: "w1", result: { path: "notes.md", hash: "sha256:2" } });

    refuseNext("sha256:9");
    b.receive({ jsonrpc: "2.0", id: "w2", method: EDITOR_METHODS.upload, params: { path: "notes.md", content: "three\n" } });
    await settle();
    assert.equal(sent.at(-1).error.code, EDITOR_CONFLICT);
    assert.equal(EDITOR_CONFLICT, -32006);
    assert.equal(sent.at(-1).error.data.hash, "sha256:9");
  });

  it("refuses a save from a follower without asking the host to write", async () => {
    const { b, sent, writes } = editor({ readOnly: true });
    b.receive({ jsonrpc: "2.0", id: "w1", method: EDITOR_METHODS.upload, params: { path: "notes.md", content: "x" } });
    await settle();
    assert.equal(writes.length, 0);
    assert.equal(sent.at(-1).error.code, -32004);
  });

  it("are not offered to a server's view or an artifact: each answers as a method this host does not have", async () => {
    const { b, sent } = bridge();
    b.receive({ jsonrpc: "2.0", id: 1, method: "ui/initialize", params: {} });
    b.receive({ jsonrpc: "2.0", id: 2, method: EDITOR_METHODS.read, params: { path: "secrets.env" } });
    b.receive({ jsonrpc: "2.0", id: 3, method: EDITOR_METHODS.upload, params: { path: "notes.md", content: "x" } });
    await settle();
    assert.equal(sent[0].result.hostCapabilities[EDITOR_FILES], undefined);
    assert.deepEqual(
      sent.filter((m) => m.id === 2 || m.id === 3).map((m) => m.error.code),
      [-32601, -32601],
    );
    b.openFile("notes.md");
    b.fileChanged("notes.md", "sha256:1");
    assert.equal(sent.filter((m) => typeof m.method === "string" && m.method.startsWith("troupe/")).length, 0);
  });

  it("opens a file chosen before the editor was ready once it is, and tells it of changes and settled saves after", async () => {
    const { b, sent } = editor();
    b.openFile("notes.md");
    b.fileChanged("notes.md", "sha256:1");
    assert.equal(sent.length, 0);
    b.receive({ jsonrpc: "2.0", method: "ui/notifications/initialized" });
    assert.deepEqual(sent, [{ jsonrpc: "2.0", method: EDITOR_METHODS.open, params: { path: "notes.md" } }]);
    b.fileChanged("notes.md", "sha256:3");
    b.fileSettled("notes.md", "sha256:4", "mine\n", false);
    assert.deepEqual(sent.slice(1), [
      { jsonrpc: "2.0", method: EDITOR_METHODS.changed, params: { path: "notes.md", hash: "sha256:3" } },
      { jsonrpc: "2.0", method: EDITOR_METHODS.settled, params: { path: "notes.md", hash: "sha256:4", content: "mine\n", replace: false } },
    ]);
  });

  it("hands a key the host answers back to it, and matches a binding as CodeMirror writes one", () => {
    const { b, keys } = editor();
    b.receive({ jsonrpc: "2.0", method: EDITOR_METHODS.key, params: { key: "k", ctrlKey: true } });
    assert.deepEqual(keys, [{ key: "k", ctrlKey: true, metaKey: false, shiftKey: false, altKey: false }]);
    const press = (k: Partial<EditorKey>): EditorKey => ({ key: "k", ctrlKey: false, metaKey: false, shiftKey: false, altKey: false, ...k });
    assert.equal(keyMatches("Mod-k", press({ ctrlKey: true }), false), true);
    assert.equal(keyMatches("Mod-k", press({ metaKey: true }), true), true);
    assert.equal(keyMatches("Mod-k", press({ metaKey: true }), false), false);
    assert.equal(keyMatches("Mod-k", press({ ctrlKey: true, shiftKey: true }), false), false);
    assert.equal(keyMatches("Mod-k", press({ key: "K", ctrlKey: true }), false), true);
  });
});

describe("a view's words and links", () => {
  it("names the tool, its server and its arguments", () => {
    assert.deepEqual(viewCallWords({ view: "vw_1", server: "stub", tool: "greet", arguments: {} }), {
      title: "The view asks to run stub's greet",
      args: "no arguments",
    });
  });

  it("reads a call's view and a link's id", () => {
    assert.deepEqual(toolViewOf({ id: "vw_1", server: "stub", link: "https://p.example.test/console#/views/vw_1", blocked: [] }), {
      id: "vw_1",
      server: "stub",
      link: "https://p.example.test/console#/views/vw_1",
      blocked: [],
    });
    assert.equal(toolViewOf({ id: "vw_1" }), undefined);
    assert.equal(viewIdOfLink("https://p.example.test/console#/views/vw_Ab-9_"), "vw_Ab-9_");
    assert.equal(viewIdOfLink("https://p.example.test/console#/views/x"), null);
  });
});

// An artifact's shared state (troupe #1489): a plain page is given the state at ui/initialize
// and saves it compare-and-set; a save is told to every frame of that artifact in this client.
describe("an artifact page's shared state", () => {
  function store(start: { document: unknown; version: number } = { document: null, version: 0 }) {
    let row: ArtifactState = { artifact: "art_1", document: start.document, version: start.version, updated_by: null, updated_at: null };
    const state: ViewState = {
      artifact: "art_1",
      get: async () => row,
      put: async (document, version): Promise<ArtifactStateSaved> => {
        if (version !== row.version) return { mismatch: row };
        row = { ...row, document, version: row.version + 1, updated_by: { subject: "ada" }, updated_at: "2026-12-07T10:00:00Z" };
        return { saved: row };
      },
    };
    return { state, set: (r: Partial<ArtifactState>) => (row = { ...row, ...r }) };
  }

  function page(state: ViewState) {
    const sent: any[] = [];
    const b = new ViewBridge({ context: { theme: "dark", locale: "en-GB", stage: { maxWidth: 800, maxHeight: 600 } }, post: (m) => sent.push(m), ask: async () => true, call: async () => ({ text: "", isError: false }), state });
    return { b, sent };
  }

  it("gives a plain page its state at ui/initialize, with no server tools", async () => {
    const { state } = store({ document: { todo: ["milk"] }, version: 3 });
    const { b, sent } = page(state);
    b.receive({ jsonrpc: "2.0", id: 1, method: "ui/initialize", params: { protocolVersion: MCP_APPS_VERSION } });
    await settle();
    const init = sent[0].result;
    assert.deepEqual(init.hostContext.troupe, { state: { document: { todo: ["milk"] }, version: 3 } });
    assert.equal(init.hostCapabilities.serverTools, undefined);
    assert.ok(init.hostCapabilities[STATE_METHODS.put]);

    b.receive({ jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "greet", arguments: {} } });
    await settle();
    assert.equal(sent.at(-1).error.code, -32601);
    b.close();
  });

  it("saves over the version it was made from, and refuses a stale one with the row as it is now", async () => {
    const { state } = store();
    const { b, sent } = page(state);
    b.receive({ jsonrpc: "2.0", id: 1, method: STATE_METHODS.put, params: { document: { n: 1 }, version: 0 } });
    await settle();
    const saved = sent.find((m) => m.id === 1);
    assert.equal(saved.result.version, 1);
    assert.deepEqual(saved.result.document, { n: 1 });

    b.receive({ jsonrpc: "2.0", id: 2, method: STATE_METHODS.put, params: { document: { n: 2 }, version: 0 } });
    await settle();
    const refused = sent.find((m) => m.id === 2);
    assert.equal(refused.error.code, STATE_MISMATCH);
    assert.equal(refused.error.data.reason, "version_mismatch");
    assert.equal(refused.error.data.version, 1);
    assert.deepEqual(refused.error.data.document, { n: 1 });

    b.receive({ jsonrpc: "2.0", id: 3, method: STATE_METHODS.put, params: { document: { n: 3 } } });
    await settle();
    assert.equal(sent.find((m) => m.id === 3).error.code, -32602);
    b.close();
  });

  it("tells every frame of the artifact of a save, and of a newer version read on focus", async () => {
    const { state, set } = store();
    const one = page(state);
    const two = page(state);
    one.b.receive({ jsonrpc: "2.0", id: 1, method: STATE_METHODS.put, params: { document: { n: 1 }, version: 0 } });
    await settle();
    const changed = (sent: any[]) => sent.filter((m) => m.method === STATE_METHODS.changed);
    assert.deepEqual(changed(two.sent).map((m) => m.params.version), [1]);
    assert.equal(changed(two.sent)[0].params.updated_by.subject, "ada");

    // Somebody elsewhere saved: the next read finds version 5, told once to each frame.
    set({ document: { n: 9 }, version: 5 });
    await two.b.refreshState();
    await two.b.refreshState();
    assert.deepEqual(changed(one.sent).map((m) => m.params.version), [1, 5]);
    assert.deepEqual(changed(two.sent).map((m) => m.params.version), [1, 5]);

    // A closed frame is told nothing more.
    two.b.close();
    set({ version: 6 });
    await one.b.refreshState();
    assert.deepEqual(changed(two.sent).map((m) => m.params.version), [1, 5]);
    assert.deepEqual(changed(one.sent).map((m) => m.params.version), [1, 5, 6]);
    one.b.close();
  });

  it("reads a refused save's row out of the plane's conflict", async () => {
    const row = { artifact: "art_1", document: { n: 1 }, version: 4, updated_by: { subject: "bo" }, updated_at: "2026-12-07T10:00:00Z" };
    const refused = await savedState(Promise.reject(new TroupeRpcError("artifact.state.put", { code: ErrorCodes.conflict, message: "version_mismatch", data: { reason: "version_mismatch", ...row } })));
    assert.deepEqual(refused, { mismatch: row });
    assert.deepEqual(await savedState(Promise.resolve(row)), { saved: row });
    await assert.rejects(savedState(Promise.reject(new TroupeRpcError("artifact.state.put", { code: ErrorCodes.conflict, message: "other", data: { reason: "other" } }))));
  });
});
