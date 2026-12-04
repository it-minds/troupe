// The connection rows open their connection's details (issue #1201): a panel beside the
// rail that repeats the row's dot and word, says the connection's facts label then value,
// says the last error in full while the side is down, and carries the actions that side
// already had at its foot. Escape and a click outside shut it, and the focus goes back to
// the row. The panels on their own for the states the fakes do not reach at once, then the
// app against the fake plane and daemon.

import { afterEach, describe, expect, it } from "vitest";
import { WebSocket as NodeWebSocket } from "ws";
import { webTokenStore } from "@troupe/client";
import type { PlaneCredential } from "@troupe/client";
import { App } from "../src/App";
import { LocalConnection, PlaneConnection, untilWords } from "../src/views/Connection";
import type { DaemonState } from "../src/views/Local";
import { localSide, planeSide } from "../src/views/Rail";
import { FakeDaemon } from "../../../packages/client/test/support/daemon.js";
import { startHarness } from "../../../packages/client/test/support/harness.js";
import type { Harness } from "../../../packages/client/test/support/harness.js";
import { button, render, sees, startOnTheList, waitFor } from "./support";

Element.prototype.scrollIntoView = function scrollIntoView() {};
globalThis.WebSocket = NodeWebSocket as unknown as typeof WebSocket;

let unmount: (() => void) | null = null;
let harness: Harness | null = null;
let daemon: FakeDaemon | null = null;

afterEach(async () => {
  unmount?.();
  unmount = null;
  location.hash = "";
  await harness?.stop();
  harness = null;
  await daemon?.stop();
  daemon = null;
});

const panel = (): HTMLElement | null => document.querySelector<HTMLElement>(".dialog.conn-panel");
/** The panel's facts, label then value. */
const facts = (at: HTMLElement): Record<string, string> => {
  const out: Record<string, string> = {};
  for (const dt of at.querySelectorAll("dt")) out[dt.textContent ?? ""] = dt.nextElementSibling?.textContent ?? "";
  return out;
};
const actions = (at: HTMLElement): string[] => [...at.querySelectorAll(".actions button")].map((b) => b.textContent ?? "");
const row = (label: string): HTMLButtonElement | null => document.querySelector<HTMLButtonElement>(`.conn button[aria-label="${label}"]`);
const escape = (at: HTMLElement): void => {
  (document.activeElement ?? at).dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
};

function daemonState(over: Partial<DaemonState>): DaemonState {
  return {
    client: null,
    endpoint: null,
    status: "error",
    identity: null,
    user: null,
    error: null,
    version: null,
    since: null,
    canFind: true,
    connectTo: () => undefined,
    forget: () => undefined,
    find: () => undefined,
    link: async () => undefined,
    unlink: async () => undefined,
    ...over,
  };
}

describe("a connection's details on their own", () => {
  it("say this computer's last error in full while its daemon is not running, with Find and Open This computer", async () => {
    const error = "connect ECONNREFUSED 127.0.0.1:51837: the daemon published this port at 09:14 and nothing is listening there now";
    const did: string[] = [];
    const d = daemonState({ status: "error", error, endpoint: { transport: "ws", port: 51837, token: "t" }, find: () => did.push("find") });
    ({ unmount } = render(<LocalConnection side={localSide(d)} daemon={d} onOpenLocal={() => did.push("open")} onClose={() => did.push("close")} />));
    const at = await waitFor(panel, "the panel");
    expect(at.querySelector(".conn-side")?.className).toBe("conn-side down");
    expect(at.querySelector(".conn-side")?.textContent).toBe("This computerNot running");
    expect(facts(at)).toEqual({ "Reached at": "ws://127.0.0.1:51837/v1/socket", "Last error": error });
    expect(actions(at)).toEqual(["Find it, and start it if it is not running", "Open This computer"]);
    button("Find it, and start it if it is not running", at)!.click();
    button("Open This computer", at)!.click();
    expect(did).toEqual(["find", "close", "open"]);
  });

  it("say why this computer is down where there is no error to give", async () => {
    const d = daemonState({ status: "absent" });
    ({ unmount } = render(<LocalConnection side={localSide(d)} daemon={d} onOpenLocal={() => undefined} onClose={() => undefined} />));
    const at = await waitFor(panel, "the panel");
    expect(facts(at)).toEqual({ Why: "No daemon is running on this computer." });
  });

  it("say the platform's last failed ask in full while reconnecting, with who is signed in, and Sign out and Local only", async () => {
    const me: PlaneCredential = { token: "t", expires_at: Math.floor(Date.now() / 1000) + 14 * 60 + 30, subject: "oidc|alice", display_name: "Alice", teams: ["core", "web"], profiles: [] };
    const listError = "session.list: unavailable (-32010): the plane's database did not answer within 5000 ms";
    const did: string[] = [];
    ({ unmount } = render(
      <PlaneConnection
        side={planeSide({ signedIn: true, listError, offline: false, expired: false, refused: false })}
        planeUrl="https://plane.example.test"
        version="0.56.0-beta"
        me={me}
        listError={listError}
        onSignIn={null}
        onSignOut={() => did.push("sign out")}
        onLocalOnly={() => did.push("local only")}
        onClose={() => did.push("close")}
      />,
    ));
    const at = await waitFor(panel, "the panel");
    expect(at.querySelector(".conn-side")?.className).toBe("conn-side busy");
    expect(at.querySelector(".conn-side")?.textContent).toBe("PlatformReconnecting…");
    expect(facts(at)).toEqual({
      Address: "https://plane.example.test",
      Version: "0.56.0-beta",
      "Signed in as": "Alice oidc|alice",
      Teams: "core, web",
      "Token ends": "in 15 min",
      "Last failed ask": listError,
    });
    expect(at.querySelector("time")?.getAttribute("title")).toBe(new Date(me.expires_at * 1000).toLocaleString());
    expect(actions(at)).toEqual(["Sign out", "Turn on Local only"]);
    button("Sign out", at)!.click();
    expect(did).toEqual(["close", "sign out"]);
  });

  it("say why the platform is offline, with Sign in and Local only and nobody named", async () => {
    const did: string[] = [];
    ({ unmount } = render(
      <PlaneConnection
        side={planeSide({ signedIn: false, listError: null, offline: true, expired: false, refused: false })}
        planeUrl="https://plane.example.test"
        version={null}
        me={null}
        listError={null}
        onSignIn={() => did.push("sign in")}
        onSignOut={null}
        onLocalOnly={() => did.push("local only")}
        onClose={() => did.push("close")}
      />,
    ));
    const at = await waitFor(panel, "the panel");
    expect(facts(at)).toEqual({ Address: "https://plane.example.test", Why: "The platform is not answering." });
    expect(actions(at)).toEqual(["Sign in", "Turn on Local only"]);
    button("Turn on Local only", at)!.click();
    expect(did).toEqual(["close", "local only"]);
  });

  it("say a token's end to the minute, and ended once past", () => {
    expect(untilWords(1_000_000 + 30_000, 1_000_000)).toBe("in 1 min");
    expect(untilWords(1_000_000 + 65 * 60_000, 1_000_000)).toBe("in 1 h 5 min");
    expect(untilWords(1_000_000, 1_000_000)).toBe("ended");
  });
});

describe("the app's connection rows", () => {
  async function bothSides(): Promise<void> {
    localStorage.clear();
    startOnTheList();
    harness = await startHarness();
    await harness.signIn({ store: webTokenStore() });
    localStorage.setItem("troupe.pref.planeUrl", harness.plane.baseUrl);
    localStorage.setItem("troupe.pref.appearance.chosen.alice@example.com", "yes");
    daemon = new FakeDaemon({ osUser: "alice" });
    await daemon.start();
    location.hash = `#daemon=${daemon.port}:${daemon.token}`;
    unmount = render(<App />).unmount;
    await waitFor(() => row("This computer: Connected") && row("Platform: Connected"), "both sides connected");
  }

  it("open this computer's details from its row, and give the focus back to the row on Escape", async () => {
    await bothSides();
    const opener = row("This computer: Connected")!;
    opener.focus();
    opener.click();
    const at = await waitFor(panel, "this computer's details");
    expect(at.getAttribute("aria-label")).toBe("This computer: details");
    expect(at.querySelector(".conn-side")?.className).toBe("conn-side ok");
    await waitFor(() => facts(at)["Version"] === "0.0.1", "the daemon's version");
    const said = facts(at);
    expect(said["Reached at"]).toBe(`ws://127.0.0.1:${daemon!.port}/v1/socket`);
    expect(said["Reached"]).toBe("just now");
    expect(said["Runs as"]).toBeTruthy();
    expect(Object.keys(said)).toEqual(["Version", "Reached at", "Runs as", "Reached"]);
    expect(actions(at)).toEqual(["Disconnect", "Open This computer"]);
    // The way out has the focus first, never an action.
    expect(document.activeElement?.textContent).toBe("Close");
    escape(at);
    await waitFor(() => !panel(), "the panel shut");
    expect(document.activeElement).toBe(opener);
  });

  it("Disconnect there lets the daemon go, and the panel says so as the row does", async () => {
    await bothSides();
    row("This computer: Connected")!.click();
    const at = await waitFor(panel, "this computer's details");
    button("Disconnect", at)!.click();
    await waitFor(() => row("This computer: Not running"), "this computer down");
    await waitFor(() => panel()?.querySelector(".conn-side.down"), "the panel down too");
    expect(actions(panel()!)).not.toContain("Disconnect");
  });

  it("Open This computer goes to the page the row used to open, and shuts the panel", async () => {
    await bothSides();
    row("This computer: Connected")!.click();
    button("Open This computer", await waitFor(panel, "this computer's details"))!.click();
    await waitFor(() => !panel(), "the panel shut");
    await sees("Who it records");
  });

  it("open the platform's details: its address and version, who is signed in, teams and the token's end; a click outside shuts it", async () => {
    await bothSides();
    const opener = row("Platform: Connected")!;
    opener.focus();
    opener.click();
    const at = await waitFor(panel, "the platform's details");
    await waitFor(() => facts(at)["Version"] === "test", "the plane's version");
    const said = facts(at);
    expect(said["Address"]).toBe(harness!.plane.baseUrl.replace(/\/+$/, ""));
    expect(said["Signed in as"]).toMatch(/^Alice /);
    expect(said["Teams"]).toBe("core");
    expect(said["Token ends"]).toMatch(/^in \d+ min$/);
    expect(said["Last failed ask"]).toBeUndefined();
    expect(actions(at)).toEqual(["Sign out", "Turn on Local only"]);
    (at.parentElement as HTMLElement).click();
    await waitFor(() => !panel(), "the panel shut");
    expect(document.activeElement).toBe(opener);
  });

  it("Sign out there signs out, as the signed-in block's did", async () => {
    await bothSides();
    row("Platform: Connected")!.click();
    button("Sign out", await waitFor(panel, "the platform's details"))!.click();
    await waitFor(() => !document.querySelector(".rail"), "the sign-in screen");
  });
});
