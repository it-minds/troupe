// A team session says what is in force in it on its pod (troupe #655's follow-up): its
// Configuration pane asks the pod `config.get` naming the session, over the session's own
// connection, and lists each key something set and each rule with where it came from — the
// worker profile, the platform, the session's terms, the repository's file — and offers
// nothing to change. A session on this computer has no such pane: its settings are the
// computer's, which the settings screens show.

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { WebSocket as NodeWebSocket } from "ws";
import { webTokenStore } from "@troupe/client";
import type { ConfigKey, SessionConfig, SessionView } from "@troupe/client";
import { App } from "../src/App";
import { PodConfig } from "../src/views/PodConfig";
import { FakeDaemon } from "../../../packages/client/test/support/daemon.js";
import { startHarness } from "../../../packages/client/test/support/harness.js";
import type { Harness } from "../../../packages/client/test/support/harness.js";
import { button, render, sees, sessionCard, showBackstage, startOnTheList, waitFor } from "./support";

Element.prototype.scrollIntoView = function scrollIntoView() {};
globalThis.WebSocket = NodeWebSocket as unknown as typeof WebSocket;

let harness: Harness;
let daemon: FakeDaemon;
let unmount: (() => void) | null = null;

beforeEach(async () => {
  localStorage.clear();
  startOnTheList();
  daemon = new FakeDaemon({ osUser: "alice" });
  await daemon.start();
  location.hash = `#daemon=${daemon.port}:${daemon.token}`;
  harness = await startHarness();
});

afterEach(async () => {
  unmount?.();
  unmount = null;
  location.hash = "";
  await harness.stop();
  await daemon.stop();
});

const backstage = (): HTMLElement => document.querySelector<HTMLElement>(".backstage")!;

describe("a team session's settings", () => {
  it("are what is in force on its pod, each with where it came from, and nothing to change", async () => {
    const plane = harness.plane;
    plane.seed("alice@example.com", { id: "team-1", title: "Plan the release", profile: "dev" });
    await harness.signIn({ store: webTokenStore() });
    localStorage.setItem("troupe.pref.planeUrl", plane.baseUrl);
    localStorage.setItem("troupe.pref.appearance.chosen.alice@example.com", "yes");

    unmount = render(<App />).unmount;
    const row = await waitFor(
      () => [...document.querySelectorAll<HTMLButtonElement>("button.row")].find((b) => b.textContent?.includes("Plan the release")),
      "the team session's row",
    );
    row.click();
    (await showBackstage(), await waitFor(() => button("Configuration", backstage()), "the Configuration tab")).click();

    await sees("In force in this session on the platform");
    const pane = (): HTMLElement => backstage();
    // The pod names its layer in the reader's words, and the pane shows it as it came.
    await sees("the profile dev (TROUPE_MODEL)");
    expect(pane().textContent).not.toMatch(/worker profile|\bpod\b/i);
    await sees("the session's terms");
    await sees("set by your organisation");
    await sees("this project's .troupe/config.yaml");
    await sees("shell(curl)");
    await sees("the profile");
    // The owner may steer it, so the pod says what it runs on.
    await sees("http://llm.example.test/v1");

    // What nobody set is the default, and not listed.
    expect(pane().textContent).not.toContain("max_depth");
    // Nothing on it changes anything.
    expect(pane().querySelectorAll("input, select, textarea")).toHaveLength(0);
  });
});

describe("a team session's settings, for someone who may only watch it", () => {
  it("say what the session runs on was set by the profile, as the pod answers, and not what it is", async () => {
    const withheld: ConfigKey = {
      key: "base_url", value: "set by the profile", layer: "profile", source: "the profile dev (TROUPE_BASE_URL)",
      default: null, scopes: [], secret: false, label: null, doc: null, withheld: true,
    };
    const config: SessionConfig = {
      session_id: "team-1", pod: true, workspace: "<state directory>/workspaces/team-1", trusted: false,
      keys: [withheld, { ...withheld, key: "max_turns", value: 7, layer: "session", source: "the session's terms", withheld: false }],
      files: [], permissions: [], warnings: [], errors: [],
    };
    const view = { config: () => Promise.resolve(config) } as unknown as SessionView;

    unmount = render(<PodConfig view={view} />).unmount;
    await sees("set by the profile");
    await sees("the profile dev (TROUPE_BASE_URL)");
    const cell = [...document.querySelectorAll("td span.muted")].find((s) => s.textContent === "set by the profile");
    expect(cell?.getAttribute("title")).toBe("Shown to the people who can steer this session");
    expect(document.body.textContent).not.toContain("llm.example.test");
  });
});

describe("a session on this computer", () => {
  it("has no Configuration pane: its settings are the computer's", async () => {
    daemon.seed("/home/alice/notes");
    localStorage.setItem("troupe.pref.localOnly", "yes");
    unmount = render(<App />).unmount;
    await sees("/home/alice/notes");
    const row = await waitFor(
      () => [...document.querySelectorAll<HTMLButtonElement>("button.row")].find((b) => b.textContent?.includes("/home/alice/notes")),
      "the session's row",
    );
    row.click();
    await showBackstage();
    await waitFor(() => button("Files", backstage()), "the session's panes");
    expect(button("Configuration", backstage())).toBeNull();
  });
});

/** The session card's fact named `term`, or null when it has no such row. */
function fact(term: string): string | null {
  const dt = [...document.querySelectorAll(".backstage dt")].find((d) => d.textContent === term);
  return dt ? (dt.nextElementSibling?.textContent ?? "") : null;
}

describe("the backstage's configuration row", () => {
  it("names the bundle a team session's agents came from", async () => {
    harness.plane.seed("alice@example.com", { id: "team-2", title: "Bundled", profile: "dev" });
    await harness.signIn({ store: webTokenStore() });
    localStorage.setItem("troupe.pref.planeUrl", harness.plane.baseUrl);
    localStorage.setItem("troupe.pref.appearance.chosen.alice@example.com", "yes");

    unmount = render(<App />).unmount;
    const row = await waitFor(() => [...document.querySelectorAll<HTMLButtonElement>("button.row")].find((b) => b.textContent?.includes("Bundled")), "the team session's row");
    row.click();
    await sessionCard();
    await waitFor(() => fact("Configuration"), "the configuration row");
    expect(fact("Configuration")).toBe("v3");
  });

  it("is not there on a session on this computer, which has no bundle", async () => {
    daemon.seed("/home/alice/sketches");
    localStorage.setItem("troupe.pref.localOnly", "yes");
    unmount = render(<App />).unmount;
    const row = await waitFor(
      () => [...document.querySelectorAll<HTMLButtonElement>("button.row")].find((b) => b.textContent?.includes("/home/alice/sketches")),
      "the session's row",
    );
    row.click();
    await sessionCard();
    await waitFor(() => fact("Owner"), "the session's facts");
    expect(fact("Configuration")).toBeNull();
    expect(document.querySelector(".backstage")?.textContent).not.toMatch(/\bbundle\b/i);
  });
});
