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
import { placeOfAddress } from "../src/links";

// Names in variables, so the bundler reads each as a file to open and not as an asset.
const publicDir = "../public/";
const read = (name: string): string => readFileSync(new URL(name, import.meta.url), "utf8");
const exists = (name: string): boolean => existsSync(new URL(name, import.meta.url));
const ended: RunEnded = { run_id: "r-1", session_id: "s-run", team: "eng", trigger: "morning-prs", state: "done", ended_at: "2026-11-30T07:01:00Z" };

type Listener = (event: Record<string, unknown>) => void;
type Shown = { title: string; options: { body: string; tag: string; data: { session_id: string; event?: string } } };

/** The caches a worker sees, by name, each a map of address to what it holds. */
type Caches = Map<string, Map<string, string>>;

interface WorkerWorld {
  windows?: Array<{ focus: () => Promise<unknown>; navigate: (url: string) => Promise<unknown> }>;
  caches?: Caches;
  /** The network: what an address answers, or a throw for no network. */
  fetch?: (url: string) => Promise<string>;
  /** Whether the browser badges the app's icon. */
  badges?: boolean;
}

const SCOPE = "https://plane.example.test/app/";

/** The worker, run as a browser runs it, with what it asks of `self` written down. */
function worker(world: WorkerWorld = {}) {
  const { windows = [], caches: stores = new Map(), badges = false } = world;
  const network = world.fetch ?? (async (url: string) => `the network's ${url}`);
  const listeners = new Map<string, Listener>();
  const shown: Shown[] = [];
  const held = new Map<string, Shown["options"]["data"]>();
  const opened: string[] = [];
  const badge: Array<number | "cleared"> = [];
  const cacheOf = (name: string): Map<string, string> => {
    if (!stores.has(name)) stores.set(name, new Map());
    return stores.get(name)!;
  };
  const self = {
    addEventListener: (type: string, listener: Listener) => listeners.set(type, listener),
    skipWaiting: () => undefined,
    registration: {
      scope: SCOPE,
      showNotification: async (title: string, options: Shown["options"]) => {
        shown.push({ title, options });
        // Tagged by session: the browser holds one per session, the latest.
        held.set(options.tag, options.data);
      },
      getNotifications: async () => [...held.values()].map((data) => ({ data })),
    },
    clients: {
      claim: async () => undefined,
      matchAll: async () => windows,
      openWindow: async (url: string) => void opened.push(url),
    },
    caches: {
      open: async (name: string) => {
        const cache = cacheOf(name);
        return {
          add: async (url: string) => void cache.set(url, await network(url)),
          match: async (url: string) => cache.get(url),
        };
      },
      keys: async () => [...stores.keys()],
      delete: async (name: string) => stores.delete(name),
    },
    fetch: async (request: { url: string }) => network(request.url),
    navigator: badges ? { setAppBadge: async (n: number) => void badge.push(n), clearAppBadge: async () => void badge.push("cleared") } : {},
  };
  runInNewContext(read(`${publicDir}sw.js`), { self, URL });
  const waits: Array<Promise<unknown>> = [];
  let answer: Promise<unknown> | null = null;
  const fire = async (type: string, event: Record<string, unknown>): Promise<void> => {
    answer = null;
    listeners.get(type)!({ ...event, waitUntil: (p: Promise<unknown>) => waits.push(p), respondWith: (p: Promise<unknown>) => void (answer = p) });
    await Promise.all(waits);
  };
  /** What the worker answers a request with, or "untouched" where it leaves it to the network. */
  const request = async (url: string, mode: string, destination: string): Promise<unknown> => {
    await fire("fetch", { request: { url, mode, destination } });
    return answer ? await answer : "untouched";
  };
  return { fire, request, shown, opened, badge, stores };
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
    // Android shapes the maskable one rather than cropping the square (troupe #1420).
    expect(manifest.icons).toContainEqual(expect.objectContaining({ src: "icon-512-maskable.png", sizes: "512x512", purpose: "maskable" }));
    const page = "../index.html";
    expect(read(page)).toContain('<link rel="manifest" href="/manifest.webmanifest" />');
    // iOS reads no manifest icon, only this.
    expect(read(page)).toContain('<link rel="apple-touch-icon" href="/apple-touch-icon.png" />');
    expect(exists(`${publicDir}apple-touch-icon.png`)).toBe(true);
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
    const already = worker({ windows: [open] });
    await already.fire("notificationclick", tapped);
    expect(led).toEqual(["https://plane.example.test/app/#/session/s-run"]);
    expect(already.opened).toEqual([]);
  });
});

// The installed app with no network, and its icon's count (troupe #1420).
describe("the worker's app shell", () => {
  const SHELL = "troupe-shell-__TROUPE_VERSION__";
  const offline = async (): Promise<string> => {
    throw new TypeError("Failed to fetch");
  };

  it("keeps the page, the manifest and the icons under the release's name as it installs, a file that does not come left out", async () => {
    const sw = worker({ fetch: async (url) => (url.endsWith("apple-touch-icon.png") ? offline() : `the network's ${url}`) });
    await sw.fire("install", {});
    const kept = [...(sw.stores.get(SHELL)?.keys() ?? [])];
    expect(kept).toEqual(expect.arrayContaining([SCOPE, `${SCOPE}index.html`, `${SCOPE}manifest.webmanifest`, `${SCOPE}icon-192.png`, `${SCOPE}icon-512-maskable.png`]));
    expect(kept).not.toContain(`${SCOPE}apple-touch-icon.png`);
  });

  it("opens the page from the network, and from the cache when the network does not answer", async () => {
    const caches: Caches = new Map([[SHELL, new Map([[`${SCOPE}index.html`, "the kept page"]])]]);
    expect(await worker({ caches }).request(`${SCOPE}#/session/s-1`, "navigate", "document")).toBe(`the network's ${SCOPE}#/session/s-1`);
    expect(await worker({ caches, fetch: offline }).request(`${SCOPE}?code=1`, "navigate", "document")).toBe("the kept page");
  });

  it("leaves assets, calls and frames to the network", async () => {
    const caches: Caches = new Map([[SHELL, new Map([[`${SCOPE}index.html`, "the kept page"]])]]);
    const sw = worker({ caches, fetch: offline });
    expect(await sw.request(`${SCOPE}assets/index-abc123.js`, "no-cors", "script")).toBe("untouched");
    expect(await sw.request("https://plane.example.test/v1/rpc", "cors", "")).toBe("untouched");
    expect(await sw.request(`${SCOPE}editor/index.html`, "navigate", "iframe")).toBe("untouched");
  });

  it("drops an older release's shell as it takes over, and nothing else", async () => {
    const caches: Caches = new Map([
      ["troupe-shell-0.55.0-beta", new Map()],
      [SHELL, new Map()],
      ["somebody-else", new Map()],
    ]);
    await worker({ caches }).fire("activate", {});
    expect([...caches.keys()]).toEqual([SHELL, "somebody-else"]);
  });
});

describe("the worker's badge and the ask a push opens", () => {
  const at = "2026-12-03T10:00:00Z";
  const waiting = (session: string, reason: string): PlaneEvent => ({ id: `${session}:call:c`, event: "waiting", session_id: session, team: "eng", trigger: null, state: "waiting", reason, link: null, at });

  it("counts the sessions waiting on the app's icon as a waiting push is shown, one per session", async () => {
    const sw = worker({ badges: true });
    await sw.fire("push", pushOf(waiting("s-1", "question")));
    await sw.fire("push", pushOf(waiting("s-2", "approval")));
    await sw.fire("push", pushOf(waiting("s-1", "approval")));
    // A session's turn ending is no ask, and leaves the count as it is.
    await sw.fire("push", pushOf({ id: "s-3:seq:4", event: "turn_ended", session_id: "s-3", team: "eng", trigger: null, state: "idle", reason: null, link: null, at }));
    await sw.fire("push", pushOf(ended));
    expect(sw.badge).toEqual([1, 2, 2]);
  });

  it("leaves the count to the open app, and to a browser that badges nothing", async () => {
    const open = { focus: async () => open, navigate: async () => undefined };
    const withApp = worker({ badges: true, windows: [open] });
    await withApp.fire("push", pushOf(waiting("s-1", "question")));
    expect(withApp.badge).toEqual([]);
    const without = worker();
    await without.fire("push", pushOf(waiting("s-1", "question")));
    expect(without.shown).toHaveLength(1);
  });

  it("opens a waiting session at its address, where its ask is held in view, as the open app's own notification does", async () => {
    const sw = worker();
    await sw.fire("push", pushOf(waiting("s-1", "approval")));
    expect(sw.shown[0]!.options.data).toEqual({ session_id: "s-1", event: "waiting" });
    await sw.fire("notificationclick", { notification: { close: () => undefined, data: sw.shown[0]!.options.data } });
    expect(sw.opened).toEqual([`${SCOPE}#/session/s-1`]);
    expect(placeOfAddress(new URL(sw.opened[0]!).hash)).toEqual({ kind: "session", id: "s-1" });
  });
});
