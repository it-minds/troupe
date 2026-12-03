// Web Push in the browser build (troupe #1315): a phone or a computer that installed the app
// is told a trigger's run ended with the app closed. The manifest it installs from; the
// service worker that shows the push in the open app's words and opens the run's session
// when it is tapped. The switch and the person's browsers are on the Notifications page
// (notifications-devices.test.tsx).

import { readFileSync, existsSync } from "node:fs";
import { runInNewContext } from "node:vm";
import { describe, expect, it } from "vitest";
import { planeEventTitle, planeEventWords, runEndedWords } from "@troupe/client";
import type { PlaneEvent, RunEnded } from "@troupe/client";

// Names in variables, so the bundler reads each as a file to open and not as an asset.
const publicDir = "../public/";
const read = (name: string): string => readFileSync(new URL(name, import.meta.url), "utf8");
const exists = (name: string): boolean => existsSync(new URL(name, import.meta.url));
const ended: RunEnded = { run_id: "r-1", session_id: "s-run", team: "eng", trigger: "morning-prs", state: "done", ended_at: "2026-11-30T07:01:00Z" };

type Listener = (event: Record<string, unknown>) => void;

/** The worker, run as a browser runs it, with what it asks of `self` written down. */
function worker(windows: Array<{ focus: () => Promise<unknown>; navigate: (url: string) => Promise<unknown> }> = []) {
  const listeners = new Map<string, Listener>();
  const shown: Array<{ title: string; options: { body: string; tag: string; data: { session_id: string } } }> = [];
  const opened: string[] = [];
  const self = {
    addEventListener: (type: string, listener: Listener) => listeners.set(type, listener),
    skipWaiting: () => undefined,
    registration: {
      scope: "https://plane.example.test/app/",
      showNotification: async (title: string, options: { body: string; tag: string; data: { session_id: string } }) => void shown.push({ title, options }),
    },
    clients: {
      claim: async () => undefined,
      matchAll: async () => windows,
      openWindow: async (url: string) => void opened.push(url),
    },
  };
  runInNewContext(read(`${publicDir}sw.js`), { self, URL });
  const waits: Array<Promise<unknown>> = [];
  const fire = async (type: string, event: Record<string, unknown>): Promise<void> => {
    listeners.get(type)!({ ...event, waitUntil: (p: Promise<unknown>) => waits.push(p) });
    await Promise.all(waits);
  };
  return { fire, shown, opened };
}

function pushOf(data: unknown): Record<string, unknown> {
  return { data: { json: () => data } };
}

describe("the browser build", () => {
  it("installs from a manifest the page names, with icons a phone takes", () => {
    const manifest = JSON.parse(read(`${publicDir}manifest.webmanifest`)) as {
      start_url: string;
      scope: string;
      display: string;
      icons: Array<{ src: string; sizes: string }>;
    };
    // Relative, so it works wherever the bundle is served from.
    expect(manifest.start_url).toBe("./");
    expect(manifest.scope).toBe("./");
    expect(manifest.display).toBe("standalone");
    expect(manifest.icons.map((i) => i.sizes)).toEqual(expect.arrayContaining(["192x192", "512x512"]));
    for (const icon of manifest.icons) expect(exists(`${publicDir}${icon.src}`)).toBe(true);
    const page = "../index.html";
    expect(read(page)).toContain('<link rel="manifest" href="/manifest.webmanifest" />');
  });
});

describe("the service worker", () => {
  it("shows a run that ended in the open app's words, tagged with its session", async () => {
    const sw = worker();
    const runs: RunEnded[] = [
      ended,
      { ...ended, team: null, pull_request: "https://github.com/o/r/pull/1" },
      { ...ended, state: "failed", failed_reason: "the budget ran out" },
      { ...ended, state: "failed", done_reason: "stopped" },
      { ...ended, state: "failed" },
    ];
    for (const run of runs) await sw.fire("push", pushOf(run));
    expect(sw.shown.map((n) => ({ title: n.title, body: n.options.body }))).toEqual(runs.map(runEndedWords));
    expect(sw.shown.every((n) => n.options.tag === "s-run" && n.options.data.session_id === "s-run")).toBe(true);
  });

  // The plane's own sessions' news, pushed in its fixed shape (troupe #1345).
  it("shows a session's event in the open app's words, titled by its team, tagged with its session", async () => {
    const sw = worker();
    const at = "2026-12-03T10:00:00Z";
    const base = { session_id: "s-1", team: "eng", trigger: null, state: "idle", link: null, at };
    const events: PlaneEvent[] = [
      { ...base, id: "s-1:call:c-1", event: "waiting", state: "waiting", reason: "question" },
      { ...base, id: "s-1:call:c-2", event: "waiting", state: "waiting", team: null, reason: "approval" },
      { ...base, id: "s-1:seq:4", event: "turn_ended", reason: null },
      { ...base, id: "s-1:seq:5", event: "turn_ended", reason: "agent_failed" },
      { ...base, id: "s-1:seq:6", event: "turn_ended", reason: "tool_failures" },
      { ...base, id: "s-1:seq:7", event: "loop_stopped", reason: "goal_complete" },
      { ...base, id: "s-1:seq:8", event: "loop_stopped", reason: "requested" },
    ];
    for (const e of events) await sw.fire("push", pushOf(e));
    expect(sw.shown.map((n) => ({ title: n.title, body: n.options.body }))).toEqual(events.map((e) => ({ title: planeEventTitle(e), body: planeEventWords(e) })));
    expect(sw.shown.map((n) => n.title)).toContain("A session in eng");
    expect(sw.shown.every((n) => n.options.tag === "s-1" && n.options.data.session_id === "s-1")).toBe(true);
  });

  it("shows nothing for a push that is neither a run that ended nor a session's event", async () => {
    const sw = worker();
    await sw.fire("push", pushOf({ state: "done" }));
    await sw.fire("push", pushOf({ id: "s-1:seq:1", event: "something_else", session_id: "s-1" }));
    await sw.fire("push", { data: { json: () => JSON.parse("not json") } });
    await sw.fire("push", { data: null });
    expect(sw.shown).toEqual([]);
  });

  it("opens the run's session when tapped, in a window of the app that is open or a new one", async () => {
    const tapped = { notification: { close: () => undefined, data: { session_id: "s-run" } } };
    const fresh = worker();
    await fresh.fire("notificationclick", tapped);
    expect(fresh.opened).toEqual(["https://plane.example.test/app/#/session/s-run"]);

    const led: string[] = [];
    const open = { focus: async () => open, navigate: async (url: string) => void led.push(url) };
    const already = worker([open]);
    await already.fire("notificationclick", tapped);
    expect(led).toEqual(["https://plane.example.test/app/#/session/s-run"]);
    expect(already.opened).toEqual([]);
  });
});
