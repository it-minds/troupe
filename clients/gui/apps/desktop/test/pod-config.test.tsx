// A team session says what is in force in it on its pod (troupe #655's follow-up, #1472):
// its Configuration pane, for administrators and support, asks the pod `config.get` naming
// the session over the session's own connection and lists each key something set in three
// groups (the model and its provider, the organisation's policy, the runtime), says once
// that everything comes from the profile and on a row only where it came from elsewhere —
// the platform, the session's terms, the repository's file — says the key set or not set,
// leaves the tool rules to the Tools pane, and offers nothing to change. A session on this
// computer has no such pane: its settings are the computer's, which the settings screens show.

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

/** The pane's tab: Configuration, which was Settings. */
const configurationTab = (): HTMLButtonElement | null => button("Configuration", backstage()) ?? button("Settings", backstage());

/** The pane's groups, each its heading and its rows as `key | value`. */
function groups(): Array<[string, string[]]> {
  return [...document.querySelectorAll(".config-group")].map((g) => [
    g.querySelector("h4")?.textContent ?? "",
    [...g.querySelectorAll("tbody tr")].map((tr) => [...tr.querySelectorAll("td")].map((td) => td.textContent ?? "").join(" | ")),
  ]);
}

describe("a team session's configuration", () => {
  it("is what is in force on its pod in three groups, its source once and on a row only where it is not the profile, and nothing to change", async () => {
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
    (await showBackstage(), await waitFor(configurationTab, "the Configuration tab")).click();

    await sees("For administrators and support. Everything comes from the profile dev unless a row says otherwise.");
    const pane = (): HTMLElement => backstage();
    await waitFor(() => groups().length === 3 || null, "the three groups");
    // The owner may steer it, so the pod says what it runs on; a row from the profile says
    // nothing of where, one from elsewhere says whose in the reader's words, as it came.
    expect(groups()).toEqual([
      ["Model and provider", ["base_url | http://llm.example.test/v1", "models.default | pod-model"]],
      ["Organisation policy", ["managed_permission_rules_only | trueset by your organisation"]],
      ["Runtime", ["max_turns | 7the session's terms", "compact_at | 0.6this project's .troupe/config.yaml"]],
    ]);
    expect(pane().textContent).not.toContain("TROUPE_MODEL");
    expect(pane().textContent).not.toMatch(/worker profile|\bpod\b/i);
    // The rules are the Tools pane's, which one line says.
    expect(pane().textContent).not.toContain("shell(curl)");
    await sees("The tool rules are on Tools, beside the tools they name.");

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

    unmount = render(<PodConfig view={view} profile="dev" />).unmount;
    await sees("set by the profile");
    const cell = [...document.querySelectorAll("td span.muted")].find((s) => s.textContent === "set by the profile");
    expect(cell?.getAttribute("title")).toBe("Shown to the people who can steer this session");
    expect(document.body.textContent).not.toContain("llm.example.test");
    // The profile's own row says nothing of where; the session's terms say whose.
    expect(document.body.textContent).not.toContain("TROUPE_BASE_URL");
    await sees("the session's terms");
  });
});

describe("a team session's key", () => {
  it("is said set or not set, never as its mask", async () => {
    const key = (name: string, value: unknown, layer: ConfigKey["layer"]): ConfigKey => ({
      key: name, value, layer, source: layer === "profile" ? "the profile dev (TROUPE_API_KEY)" : layer === "cli" ? "the platform" : null,
      default: null, scopes: [], secret: name === "api_key", label: null, doc: null,
    });
    const config = (value: unknown, layer: ConfigKey["layer"]): SessionConfig => ({
      session_id: "team-1", pod: true, workspace: null, trusted: false,
      keys: [key("provider", "openai", "profile"), key("api_key", value, layer), key("fs_events", true, "cli")],
      files: [], permissions: [{ action: "deny", rule: "shell(curl)", tool: "shell", pattern: "curl", scope: "profile", source: "dev", ignored: null }],
      warnings: [], errors: [],
    });
    const viewOf = (c: SessionConfig) => ({ config: () => Promise.resolve(c) }) as unknown as SessionView;

    const first = render(<PodConfig view={viewOf(config("****", "profile"))} profile="dev" />);
    await waitFor(() => groups().length === 2 || null, "the groups");
    expect(groups()).toEqual([
      ["Model and provider", ["provider | openai", "api_key | set"]],
      ["Runtime", ["fs_events | truethe platform"]],
    ]);
    expect(document.body.textContent).not.toContain("****");
    expect(document.body.textContent).not.toContain("shell(curl)");
    first.unmount();

    unmount = render(<PodConfig view={viewOf(config(null, "default"))} profile="dev" />).unmount;
    await waitFor(() => groups()[0]?.[1].includes("api_key | not set") || null, "the key not set");
  });
});

describe("a session on this computer", () => {
  it("has no settings pane: its settings are the computer's", async () => {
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
    expect(configurationTab()).toBeNull();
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
