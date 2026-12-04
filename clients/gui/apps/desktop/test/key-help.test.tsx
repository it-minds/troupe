// Where a key comes from, in the organisation's words, beside the key field on This
// computer: an address as a link, a sentence as it was written, nothing where the plane
// says nothing; and "Use my organisation" says when the organisation hands a key out.

import { afterAll, afterEach, beforeAll, describe, expect, it } from "vitest";
import { WebSocket as NodeWebSocket } from "ws";
import { App } from "../src/App";
import { FakeDaemon } from "../../../packages/client/test/support/daemon.js";
import { startHarness } from "../../../packages/client/test/support/harness.js";
import type { Harness } from "../../../packages/client/test/support/harness.js";
import { GATEWAY_DEFAULTS } from "../../../packages/client/test/support/plane.js";
import { button, nav, render, says, sees, waitFor } from "./support";

Element.prototype.scrollIntoView = function scrollIntoView() {};
globalThis.WebSocket = NodeWebSocket as unknown as typeof WebSocket;

let harness: Harness | null = null;
let daemon: FakeDaemon | null = null;
let unmount: (() => void) | null = null;

const code = (): HTMLElement | null => document.querySelector<HTMLElement>(".usercode");
const keyHelp = (): HTMLElement | null => document.querySelector<HTMLElement>('[data-testid="key-help"]');

// The plane, its sign-in and the daemon are started and signed in to once for the file: the
// walk through the sign-in screen is the cost, and what each test varies is only what the
// plane says about where a key comes from. The refresh token stays in `localStorage`, so
// every test's app starts signed in and has only the Models panel to reach.
beforeAll(async () => {
  harness = await startHarness({ plane: { clientDefaults: GATEWAY_DEFAULTS } });
  daemon = new FakeDaemon({ osUser: "ada" });
  await daemon.start();
  const found = async () => ({ transport: "ws" as const, port: daemon!.port, token: daemon!.token });
  window.troupe = { name: "Test shell", version: "0", signInFlow: "device", findDaemon: found, readDaemon: found };
  localStorage.setItem("troupe.pref.planeUrl", harness.plane.baseUrl);
  localStorage.setItem("troupe.pref.start", "sessions");
  localStorage.setItem("troupe.pref.appearance.chosen.ada@example.com", "yes");
  const first = render(<App />);
  (await waitFor(() => button("Sign in"), "the sign-in screen")).click();
  await waitFor(code, "the code to enter");
  harness.idp.approve("ada@example.com", "Ada");
  await waitFor(() => nav("This computer"), "the rail");
  // The daemon handed the sign-in: from here every test's app finds it linked at its first
  // answer, and never remounts the screen under a test for a link that came later.
  await waitFor(() => daemon!.linked?.subject === "ada@example.com", "the daemon linked to Ada");
  first.unmount();
});

afterAll(async () => {
  delete window.troupe;
  await daemon?.stop();
  daemon = null;
  await harness?.stop();
  harness = null;
  localStorage.clear();
});

afterEach(() => {
  unmount?.();
  unmount = null;
});

/** The Models panel of a signed-in app, for a plane whose `me.client_defaults` is `defaults`. */
async function modelsWith(defaults: Record<string, unknown>): Promise<void> {
  harness!.plane.setClientDefaults(defaults);
  unmount = render(<App />).unmount;
  // The app remounts a screen entered before its daemon was linked once the link is in,
  // and the remount takes back a fill nobody typed: This computer is entered after the
  // daemon answered, linked, as the rail says once it has.
  await waitFor(() => document.querySelector('button[aria-label="This computer: Connected"]'), "the daemon answering");
  (await waitFor(() => nav("This computer"), "the rail")).click();
  await waitFor(() => says("Models"), "the Models panel");
}

describe("where a key comes from, in the organisation's words", () => {
  it("is a link beside the key field when it is an address", async () => {
    await modelsWith({ ...GATEWAY_DEFAULTS, key_help: "https://llm-gw.example/keys" });
    const help = await waitFor(keyHelp, "the organisation's word on the key");
    await sees("Where a key comes from, says your organisation");
    const link = help.querySelector("a");
    expect(link?.getAttribute("href")).toBe("https://llm-gw.example/keys");
    expect(link?.textContent).toBe("https://llm-gw.example/keys");
  });

  it("is said as written when it is a sentence, and the organisation's key is said when it hands one out", async () => {
    await modelsWith({ ...GATEWAY_DEFAULTS, key_help: "open a ticket at the helpdesk", defaults: { provider: "openai", api_key: "sk-everybody" } });
    await sees("open a ticket at the helpdesk");
    expect(keyHelp()?.querySelector("a")).toBeNull();

    (await waitFor(() => button("Use organisation defaults"), "the organisation's fill")).click();
    await sees("which hands out a key: save, and sessions use it unless you paste your own");
  });

  it("says nothing where the plane says nothing", async () => {
    await modelsWith(GATEWAY_DEFAULTS);
    await waitFor(() => button("Use organisation defaults"), "the organisation's fill");
    expect(keyHelp()).toBeNull();
  });
});
