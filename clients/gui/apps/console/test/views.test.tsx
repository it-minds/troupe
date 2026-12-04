// A tool's view in the console (troupe #1350): a call whose event carries a view shows it on
// asking, framed at the address `view.open` gave, sandboxed with no origin of its own, and
// spoken to by MCP Apps. ui/initialize is answered with the theme; a tools/call the view asks
// for is put to the person every time, naming the tool and its arguments, a no runs nothing
// and the view is told, a yes runs it through `view.call`. An agent's artifact with the
// bridge's manifest opens on its own page, `#/views/<id>`, and is answered the same way.

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { App } from "../src/App";
import { NodeWebSocket } from "../../../packages/client/test/support/ws.js";
import { PEOPLE, button, render, sees, signedInAs, startFake, visit, waitFor } from "./support";
import type { FakeDeployment } from "./support";

globalThis.WebSocket = NodeWebSocket as unknown as typeof WebSocket;

let fake: FakeDeployment;
let unmount: (() => void) | null = null;

beforeEach(async () => {
  fake = await startFake();
});

afterEach(async () => {
  unmount?.();
  unmount = null;
  await fake.stop();
});

const VIEW_URL = "https://artifacts.example.test/ui/signed-address/";

/** The framed view, with what the page posts to it caught, as if it had loaded. */
async function framed(): Promise<{ frame: HTMLIFrameElement; posted: any[]; say: (data: unknown) => void }> {
  const frame = await waitFor(() => document.querySelector<HTMLIFrameElement>(".view-frame iframe"), "the view's frame");
  const posted: any[] = [];
  const win = frame.contentWindow!;
  win.postMessage = ((m: unknown) => void posted.push(m)) as typeof win.postMessage;
  frame.dispatchEvent(new Event("load"));
  const say = (data: unknown): void => void globalThis.dispatchEvent(new MessageEvent("message", { data, source: win }));
  return { frame, posted, say };
}

describe("a tool's view", () => {
  it("is framed as opened, answers ui/initialize with the theme, and runs a call only on the person's yes, each time", async () => {
    const row = fake.plane.seed("ada@example.com", { id: "s-pod-view", title: "greetings" });
    fake.plane.invite(row.id, PEOPLE.carol.subject, "control", "ada@example.com", { ownerName: "Ada" });
    fake.worker.views.set("vw_1", {
      id: "vw_1",
      kind: "server",
      server: "stub",
      tool: "greet",
      call_id: "c-1",
      title: "Greeting",
      session_id: row.id,
      url: VIEW_URL,
      link: "https://plane.example.test/console#/views/vw_1",
      blocked: [],
      expires_in: 7200,
    });
    await signedInAs(fake, PEOPLE.carol);
    visit(`#/sessions/invited/${row.id}`);
    unmount = render(<App />).unmount;
    await waitFor(() => document.querySelector('[role="status"]')?.textContent?.startsWith("Idle"), "the session attached");

    const log = fake.worker.sessions.get(row.id)!.log;
    log.append("tool_call_started", { call_id: "c-1", name: "mcp.stub.greet", args: { name: "Ada" } });
    log.append("tool_call_completed", {
      call_id: "c-1",
      ok: true,
      content: "Hello, Ada!",
      view: { id: "vw_1", server: "stub", link: "https://plane.example.test/console#/views/vw_1", blocked: [] },
    });
    (await waitFor(() => button("Show its view"), "the call's view offered")).click();

    const { frame, posted, say } = await framed();
    expect(frame.getAttribute("src")).toBe(VIEW_URL);
    expect(frame.getAttribute("sandbox")).toContain("allow-scripts");
    expect(frame.getAttribute("sandbox")).not.toContain("allow-same-origin");
    expect(fake.worker.calls.find((c) => c.method === "view.open")?.params).toEqual({ id: "vw_1" });

    // A message from anywhere but the frame is not the view's.
    globalThis.dispatchEvent(new MessageEvent("message", { data: { jsonrpc: "2.0", id: 1, method: "ui/initialize", params: {} } }));
    expect(posted).toEqual([]);

    say({ jsonrpc: "2.0", id: 1, method: "ui/initialize", params: { protocolVersion: "2026-01-26" } });
    await waitFor(() => posted.length === 1, "ui/initialize answered");
    expect(posted[0].result.protocolVersion).toBe("2026-01-26");
    expect(["light", "dark"]).toContain(posted[0].result.hostContext.theme);
    expect(posted[0].result.hostContext.displayMode).toBe("inline");
    say({ jsonrpc: "2.0", method: "ui/notifications/initialized" });
    await waitFor(() => posted.length === 3, "the call's input and result handed over");
    expect(posted[2]).toEqual({ jsonrpc: "2.0", method: "ui/notifications/tool-result", params: { content: [{ type: "text", text: "Hello, Ada!" }], isError: false } });

    // No: nothing runs, and the view is told.
    say({ jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "greet", arguments: { name: "Bo" } } });
    const ask = await waitFor(() => document.querySelector<HTMLElement>('[aria-label="The view asks to run a tool"]'), "the person asked");
    expect(ask.textContent).toContain("The view asks to run stub's greet");
    expect(ask.textContent).toContain('"name": "Bo"');
    button("Don't run", ask)!.click();
    await waitFor(() => posted.some((m) => m.id === 2), "the view answered");
    expect(posted.find((m) => m.id === 2).error.code).toBe(-32001);
    expect(fake.worker.calls.some((c) => c.method === "view.call")).toBe(false);

    // The same call again is asked again; yes runs it.
    say({ jsonrpc: "2.0", id: 3, method: "tools/call", params: { name: "greet", arguments: { name: "Bo" } } });
    const again = await waitFor(() => document.querySelector<HTMLElement>('[aria-label="The view asks to run a tool"]'), "the person asked again");
    button("Run it", again)!.click();
    const ran = await waitFor(() => fake.worker.calls.find((c) => c.method === "view.call"), "the call relayed");
    expect(ran.params).toMatchObject({ session_id: row.id, view: "vw_1", server: "stub", tool: "greet", arguments: { name: "Bo" } });
    await waitFor(() => posted.some((m) => m.id === 3), "the view answered");
    expect(posted.find((m) => m.id === 3).result).toEqual({ content: [{ type: "text", text: "Hello, Bo!" }], isError: false });
  });

  it("says why a call's view was not kept", async () => {
    const row = fake.plane.seed("ada@example.com", { id: "s-pod-noview", title: "greetings" });
    fake.plane.invite(row.id, PEOPLE.carol.subject, "observe", "ada@example.com", { ownerName: "Ada" });
    await signedInAs(fake, PEOPLE.carol);
    visit(`#/sessions/invited/${row.id}`);
    unmount = render(<App />).unmount;
    await waitFor(() => document.querySelector('[role="status"]')?.textContent?.startsWith("Idle"), "the session attached");
    const log = fake.worker.sessions.get(row.id)!.log;
    log.append("tool_call_started", { call_id: "c-2", name: "mcp.stub.greet", args: { name: "Ada" } });
    log.append("tool_call_completed", { call_id: "c-2", ok: true, content: "Hello, Ada!", view_error: "the view was not kept: an administrator has switched artifacts off on this plane" });
    await sees("The view was not kept: an administrator has switched artifacts off on this plane.");
  });
});

describe("a view's own page", () => {
  it("frames an agent's artifact with the bridge's manifest and answers its ui/initialize with the theme", async () => {
    const row = fake.plane.seed(PEOPLE.alice.subject, { id: "s-pod-art", title: "a dashboard" });
    fake.plane.views.set("vw_art", {
      id: "vw_art",
      kind: "artifact",
      server: "stub",
      tool: null,
      call_id: null,
      title: "Dashboard",
      session_id: row.id,
      url: VIEW_URL,
      link: "https://plane.example.test/console#/views/vw_art",
      blocked: [],
    });
    await signedInAs(fake, PEOPLE.alice);
    visit("#/views/vw_art");
    unmount = render(<App />).unmount;

    const { frame, posted, say } = await framed();
    expect(frame.getAttribute("title")).toBe("Dashboard");
    await waitFor(() => globalThis.location.hash === "#/sessions/view/vw_art", "the address within Sessions");
    say({ jsonrpc: "2.0", id: "init", method: "ui/initialize", params: { protocolVersion: "2026-01-26" } });
    await waitFor(() => posted.length === 1, "ui/initialize answered");
    expect(["light", "dark"]).toContain(posted[0].result.hostContext.theme);
    expect(posted[0].result.hostContext.toolInfo).toBeUndefined();

    say({ jsonrpc: "2.0", method: "ui/notifications/initialized" });
    say({ jsonrpc: "2.0", id: 7, method: "tools/call", params: { name: "greet", arguments: { name: "Cy" } } });
    const ask = await waitFor(() => document.querySelector<HTMLElement>('[aria-label="The view asks to run a tool"]'), "the person asked");
    button("Run it", ask)!.click();
    const ran = await waitFor(() => fake.worker.calls.find((c) => c.method === "view.call"), "the call relayed to the session");
    expect(ran.params).toMatchObject({ session_id: row.id, view: "vw_art", server: "stub", tool: "greet", arguments: { name: "Cy" } });
    await waitFor(() => posted.some((m) => m.id === 7), "the view answered");
    expect(posted.find((m) => m.id === 7).result.content[0].text).toBe("Hello, Cy!");
  });
});
