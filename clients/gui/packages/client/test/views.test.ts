// A view's bridge (troupe #1350): ui/initialize is answered with the person's theme, locale
// and display mode; the call's input and result go only once the view says it is ready; a
// tools/call is asked each time and runs only on a yes; a size is kept within the stage.

import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { MCP_APPS_VERSION, VIEW_CALL_DECLINED, ViewBridge, toolViewOf, viewCallWords, viewIdOfLink } from "../src/index.js";
import type { ViewBridgeOptions, ViewCallAsk } from "../src/index.js";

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
