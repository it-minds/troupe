// A tool's view in the desktop app's web build (troupe #1350): under a call whose event
// carries a view, "Show its view" frames it at the address `view.open` gave, sandboxed with
// no origin of its own; ui/initialize is answered with the theme; a tools/call it asks for is
// put to the person every time, naming the tool and its arguments, a no runs nothing and the
// view is told, a yes runs it through `view.call`. A view that was not kept says why. The
// app rendered, the fakes on real sockets.

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { WebSocket as NodeWebSocket } from "ws";
import { webTokenStore } from "@troupe/client";
import { App } from "../src/App";
import { castingTiming } from "../src/views/StartSession";
import { FakeDaemon } from "../../../packages/client/test/support/daemon.js";
import { startHarness } from "../../../packages/client/test/support/harness.js";
import type { Harness } from "../../../packages/client/test/support/harness.js";
import { button, render, startOnTheList, waitFor } from "./support";

Element.prototype.scrollIntoView = function scrollIntoView() {};
globalThis.WebSocket = NodeWebSocket as unknown as typeof WebSocket;

const ME = "alice@example.com";
const VIEW_URL = "https://artifacts.example.test/ui/signed-address/";
let harness: Harness | null = null;
let daemon: FakeDaemon;
let unmount: (() => void) | null = null;

async function signedIn(): Promise<Harness> {
  harness = await startHarness({ plane: { profiles: ["dev"] } });
  await harness.signIn({ store: webTokenStore() });
  localStorage.setItem("troupe.pref.planeUrl", harness.plane.baseUrl);
  localStorage.setItem(`troupe.pref.appearance.chosen.${ME}`, "yes");
  return harness;
}

beforeEach(async () => {
  localStorage.clear();
  startOnTheList();
  castingTiming.firstTurnMs = 200;
  daemon = new FakeDaemon({ osUser: "alice" });
  await daemon.start();
  location.hash = `#daemon=${daemon.port}:${daemon.token}`;
});

afterEach(async () => {
  unmount?.();
  unmount = null;
  location.hash = "";
  history.replaceState(null, "", location.pathname);
  await harness?.stop();
  harness = null;
  await daemon.stop();
});

const entry = (title: string): HTMLLIElement | undefined =>
  [...document.querySelectorAll<HTMLLIElement>("ul.rows > li")].find((li) => li.querySelector(".title")?.textContent === title);

/** The turn's working, opened from its one-line strip, where its calls are. */
async function openTurn(): Promise<void> {
  (await waitFor(() => document.querySelector<HTMLButtonElement>("button.strip"), "the turn's strip")).click();
}

async function openSession(title: string): Promise<void> {
  unmount = render(<App />).unmount;
  (await waitFor(() => entry(title)?.querySelector<HTMLButtonElement>("button.row"), `the row for ${title}`)).click();
  await waitFor(() => document.querySelector<HTMLElement>(".session-head"), "the session");
}

describe("a tool's view in the web build", () => {
  it("is framed as opened, answers ui/initialize with the theme, and runs a call only on the person's yes, each time", async () => {
    const h = await signedIn();
    const row = h.plane.seed(ME, { title: "Greetings" });
    h.worker.views.set("vw_1", {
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
    await openSession("Greetings");
    const log = h.worker.sessions.get(row.id)!.log;
    log.append("tool_call_started", { call_id: "c-1", name: "mcp.stub.greet", args: { name: "Ada" } });
    log.append("tool_call_completed", {
      call_id: "c-1",
      ok: true,
      content: "Hello, Ada!",
      view: { id: "vw_1", server: "stub", link: "https://plane.example.test/console#/views/vw_1", blocked: [] },
    });
    await openTurn();
    (await waitFor(() => button("Show its view"), "the call's view offered")).click();

    const frame = await waitFor(() => document.querySelector<HTMLIFrameElement>(".view-frame iframe"), "the view's frame");
    expect(frame.getAttribute("src")).toBe(VIEW_URL);
    expect(frame.getAttribute("sandbox")).not.toContain("allow-same-origin");
    const posted: any[] = [];
    const win = frame.contentWindow!;
    win.postMessage = ((m: unknown) => void posted.push(m)) as typeof win.postMessage;
    frame.dispatchEvent(new Event("load"));
    const say = (data: unknown): void => void globalThis.dispatchEvent(new MessageEvent("message", { data, source: win }));

    say({ jsonrpc: "2.0", id: 1, method: "ui/initialize", params: { protocolVersion: "2026-01-26" } });
    await waitFor(() => posted.length === 1, "ui/initialize answered");
    expect(["light", "dark"]).toContain(posted[0].result.hostContext.theme);
    say({ jsonrpc: "2.0", method: "ui/notifications/initialized" });
    await waitFor(() => posted.length === 3, "the call's input and result handed over");

    say({ jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "greet", arguments: { name: "Bo" } } });
    const ask = await waitFor(() => document.querySelector<HTMLElement>('[aria-label="The view asks to run a tool"]'), "the person asked");
    expect(ask.textContent).toContain("The view asks to run stub's greet");
    button("Don't run", ask)!.click();
    await waitFor(() => posted.some((m) => m.id === 2), "the view answered");
    expect(posted.find((m) => m.id === 2).error.code).toBe(-32001);
    expect(h.worker.calls.some((c) => c.method === "view.call")).toBe(false);

    say({ jsonrpc: "2.0", id: 3, method: "tools/call", params: { name: "greet", arguments: { name: "Bo" } } });
    button("Run it", await waitFor(() => document.querySelector<HTMLElement>('[aria-label="The view asks to run a tool"]'), "the person asked again"))!.click();
    const ran = await waitFor(() => h.worker.calls.find((c) => c.method === "view.call"), "the call relayed");
    expect(ran.params).toMatchObject({ session_id: row.id, view: "vw_1", server: "stub", tool: "greet", arguments: { name: "Bo" } });
    await waitFor(() => posted.some((m) => m.id === 3), "the view answered");
    expect(posted.find((m) => m.id === 3).result.content[0].text).toBe("Hello, Bo!");
  });

  it("says why a call's view was not kept", async () => {
    const h = await signedIn();
    const row = h.plane.seed(ME, { title: "No view" });
    await openSession("No view");
    const log = h.worker.sessions.get(row.id)!.log;
    log.append("tool_call_started", { call_id: "c-2", name: "mcp.stub.greet", args: { name: "Ada" } });
    log.append("tool_call_completed", { call_id: "c-2", ok: true, content: "Hello, Ada!", view_error: "the view was not kept: an administrator has switched artifacts off on this plane" });
    await openTurn();
    const said = await waitFor(() => document.querySelector<HTMLElement>(".view-error"), "the reason");
    expect(said.textContent).toBe("The view was not kept: an administrator has switched artifacts off on this plane.");
  });
});
