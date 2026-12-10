// The Notifications page (troupe #1329): what a person is told of, an event at a time. What
// the platform's sessions and triggers do is chosen with the account and kept on the plane;
// what this computer's sessions do is chosen and kept here. Each row switched off stops
// that kind of notification and nothing else; a platform from before it kept any has its
// news chosen with this computer's; and an install with no platform has this computer's
// rows and the one switch it always had.

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import type { JSX } from "react";
import { NOTIFY_EVENTS, NOTIFY_EVENT_WORDS } from "@troupe/client";
import type { AuthSession, Delivery, DurableEvent, FleetRow, NotifyEvent } from "@troupe/client";
import { askPermission, noticeEvent, noticePlaneChoices, noticePlaneEvent, noticeRows, noticeRunEnded, resetNotifications, usePlaneNotifications } from "../src/notify";
import type { NotifyOrigin } from "../src/notify";
import { NotificationSettings } from "../src/views/Notifications";
import { render, sees, sleep, waitFor } from "./support";

class FakeNotification {
  static permission: NotificationPermission = "granted";
  static sent: string[] = [];
  static async requestPermission(): Promise<NotificationPermission> {
    return FakeNotification.permission;
  }
  onclick: (() => void) | null = null;
  constructor(_title: string, opts: NotificationOptions = {}) {
    FakeNotification.sent.push(opts.body ?? "");
  }
  close(): void {}
}

/** What a plane that records its notifications lists as sent to the person, newest first (troupe #1345). */
const SENT: Delivery[] = [
  { id: "d-2", event: "waiting", instance: "app", state: "delivered", attempts: 1, reason: null, session_id: "s-1", team: "eng", trigger: null, at: new Date(Date.now() - 60_000).toISOString() },
  { id: "d-1", event: "run_failed", instance: "app", state: "undelivered", attempts: 3, reason: "no app was open", session_id: "s-2", team: "eng", trigger: "morning-prs", at: new Date(Date.now() - 3_600_000).toISOString() },
  { id: "d-0", event: "turn_ended", instance: "push", state: "gone", attempts: 1, reason: "it is no longer there to tell", session_id: "s-1", team: "eng", trigger: null, at: new Date(Date.now() - 7_200_000).toISOString() },
];

/** A sign-in to a plane that keeps the choices as the plane does, or one from before it did. */
function planeAuth(opts: { before?: boolean; refuse?: boolean; sends?: boolean } = {}): { auth: AuthSession; asked: Array<[string, unknown]>; off: Set<string> } {
  const asked: Array<[string, unknown]> = [];
  const off = new Set<string>();
  const answer = (): unknown => ({ kinds: ["app", "push"], events: NOTIFY_EVENTS.map((event) => ({ event, channels: { app: !off.has(event), push: true } })) });
  const auth = {
    rpc: async (method: string, params: Record<string, unknown> = {}): Promise<unknown> => {
      asked.push([method, params]);
      if (method === "initialize") return { capabilities: opts.before ? { web_push: true } : { web_push: true, notifications: true, ...(opts.sends ? { notification_events: true } : {}) } };
      if (opts.before) throw new Error("method_not_found");
      if (method === "me.notifications") return answer();
      if (method === "me.notifications.deliveries") return { instances: ["app", "push"], deliveries: SENT };
      if (method === "me.notifications.set") {
        if (opts.refuse) throw new Error("the plane is away");
        if (params["enabled"]) off.delete(String(params["event"]));
        else off.add(String(params["event"]));
        return answer();
      }
      throw new Error(`not asked for: ${method}`);
    },
  } as unknown as AuthSession;
  return { auth, asked, off };
}

/** The page as the app mounts it: the plane's choices asked at sign-in, beside the screen. */
function Page({ auth, local = true }: { auth: AuthSession | null; local?: boolean }): JSX.Element {
  usePlaneNotifications(auth);
  return <NotificationSettings auth={auth} local={local} />;
}

let unmount: (() => void) | null = null;
const show = (auth: AuthSession | null, local = true): void => void ({ unmount } = render(<Page auth={auth} local={local} />));

const section = (which: "here" | "from-plane" | "from-here" | "sent"): HTMLElement | null => document.querySelector<HTMLElement>(`.notifications section.${which}`);
const rowsOf = (which: "from-plane" | "from-here"): string[] => [...(section(which)?.querySelectorAll<HTMLButtonElement>("button.option") ?? [])].map((b) => b.dataset["event"] ?? "");
const rowOf = (which: "from-plane" | "from-here", event: NotifyEvent): HTMLButtonElement => section(which)!.querySelector<HTMLButtonElement>(`button[data-event="${event}"]`)!;
const told = (which: "from-plane" | "from-here", event: NotifyEvent): boolean => rowOf(which, event).getAttribute("aria-pressed") === "true";

let seq = 1;
let run = 1;
const durable = (type: string, data: Record<string, unknown> = {}): DurableEvent => ({ seq: seq++, prev_hash: null, ts: new Date().toISOString(), actor: { kind: "system" }, agent: ["root"], type, v: 1, data });

/** One piece of news of each kind, from one side: what was said of it, by event. */
function news(origin: NotifyOrigin): Record<NotifyEvent, boolean> {
  const said = (act: () => void): boolean => {
    FakeNotification.sent = [];
    act();
    return FakeNotification.sent.length === 1;
  };
  const id = `s-${origin}`;
  return {
    waiting: said(() => noticeEvent(id, durable("question_asked", { call_id: `q-${seq}`, question: "Formal?" }), true, origin)),
    turn_ended: said(() => noticeEvent(id, durable("turn_ended"), true, origin)),
    loop_stopped: said(() => noticeEvent(id, durable("loop_stopped", { reason: "max_iterations" }), true, origin)),
    run_ended: said(() => noticeRunEnded({ run_id: `r-${run++}`, session_id: "s-run", team: "eng", trigger: "morning-prs", state: "done" })),
    run_failed: said(() => noticeRunEnded({ run_id: `r-${run++}`, session_id: "s-run", team: "eng", trigger: "morning-prs", state: "failed" })),
    // Feedback raised is the platform's alone to say, wherever it was sent from.
    feedback: said(() => noticePlaneEvent({ id: `feedback:f-${run++}:raised`, event: "feedback", session_id: "", team: "eng", trigger: null, state: "raised", reason: null, link: "https://github.com/example/repo/issues/1", at: "" })),
  };
}

const all = (on: boolean, but: Partial<Record<NotifyEvent, boolean>> = {}): Record<NotifyEvent, boolean> =>
  ({ waiting: on, turn_ended: on, loop_stopped: on, run_ended: on, run_failed: on, feedback: on, ...but }) as Record<NotifyEvent, boolean>;

beforeEach(async () => {
  localStorage.clear();
  // This computer's switch turned on, as a person does here: it starts off (troupe #1454).
  localStorage.setItem("troupe.pref.notify", "on");
  resetNotifications();
  FakeNotification.permission = "granted";
  FakeNotification.sent = [];
  (globalThis as { Notification?: unknown }).Notification = FakeNotification;
  // Not in front, so a session's own events are news.
  Object.defineProperty(document, "hasFocus", { configurable: true, value: () => false });
  await askPermission();
});

afterEach(() => {
  unmount?.();
  unmount = null;
  delete (globalThis as { Notification?: unknown }).Notification;
});

describe("the Notifications page, signed in to a platform that sends its own news", () => {
  it("lists what the platform sent by the channel it went to, each with how it ended and why it did not reach you", async () => {
    const { auth, asked } = planeAuth({ sends: true });
    show(auth);
    await waitFor(() => section("sent")?.querySelectorAll("li.delivery").length === 3, "what the platform sent");
    const channels = [...section("sent")!.querySelectorAll<HTMLElement>("section.sent-channel")].map((c) => [
      c.querySelector("h3")?.textContent,
      [...c.querySelectorAll<HTMLElement>("li.delivery")].map((li) => [li.dataset["state"], li.querySelector(".label")?.textContent, li.querySelector(".where")?.textContent]),
    ]);
    expect(channels).toEqual([
      [
        "In the app",
        [
          ["delivered", NOTIFY_EVENT_WORDS.waiting.label, "Told"],
          ["undelivered", `${NOTIFY_EVENT_WORDS.run_failed.label} · morning-prs`, "Not told: no app was open"],
        ],
      ],
      ["In your browser", [["gone", NOTIFY_EVENT_WORDS.turn_ended.label, "Gone: it is no longer there to tell"]]],
    ]);
    await sees("Only you see this list", section("sent")!);
    // A platform that offers no chat channels has the page say nothing of them (troupe #1455).
    expect(document.querySelector(".notifications")!.textContent).not.toMatch(/chat/i);
    expect(asked.map(([method]) => method).sort()).toEqual(["initialize", "me.notifications", "me.notifications.deliveries"]);
    // The choices are kept as before, with the two built-in channels.
    expect(rowsOf("from-plane")).toEqual([...NOTIFY_EVENTS]);
  });

  it("says nothing of what was sent by a platform that does not record it", async () => {
    const { auth, asked } = planeAuth();
    show(auth);
    await waitFor(() => section("from-plane"), "the platform's rows");
    await sleep(50);
    expect(section("sent")).toBeNull();
    expect(asked.some(([method]) => method === "me.notifications.deliveries")).toBe(false);
  });
});

describe("the Notifications page, signed in to a platform that keeps the choices", () => {
  it("lists the platform's five events and this computer's three, each told until it is switched off", async () => {
    const { auth, asked } = planeAuth();
    show(auth);
    await waitFor(() => section("from-plane"), "the platform's rows");
    expect(rowsOf("from-plane")).toEqual([...NOTIFY_EVENTS]);
    expect(rowsOf("from-here")).toEqual(["waiting", "turn_ended", "loop_stopped"]);
    for (const event of NOTIFY_EVENTS) expect(told("from-plane", event)).toBe(true);
    for (const event of NOTIFY_EVENTS) await sees(NOTIFY_EVENT_WORDS[event].label, section("from-plane")!);
    await sees("the same in every Troupe app you sign in to");
    expect(asked.map(([method]) => method)).toEqual(["initialize", "me.notifications"]);
    expect(news("plane")).toEqual(all(true));
  });

  it("stops each of the platform's five with its own row, and nothing else", async () => {
    const { auth, asked, off } = planeAuth();
    show(auth);
    await waitFor(() => section("from-plane"), "the platform's rows");

    for (const event of NOTIFY_EVENTS) {
      rowOf("from-plane", event).click();
      await waitFor(() => !told("from-plane", event), `${event} off`);
      expect(asked.at(-1)).toEqual(["me.notifications.set", { event, kind: "app", enabled: false }]);
      expect(news("plane")).toEqual(all(true, { [event]: false }));
      // This computer's own sessions are another choice, kept here.
      const here = news("local");
      expect([here.waiting, here.turn_ended, here.loop_stopped]).toEqual([true, true, true]);

      rowOf("from-plane", event).click();
      await waitFor(() => told("from-plane", event), `${event} on again`);
      expect(off.size).toBe(0);
    }
    expect(news("plane")).toEqual(all(true));
    expect(localStorage.getItem("troupe.pref.notify.events")).toBeNull();
  });

  it("stops each of this computer's three with its own row, and leaves the platform's alone", async () => {
    const { auth, asked } = planeAuth();
    show(auth);
    await waitFor(() => section("from-plane"), "the platform's rows");

    for (const event of ["waiting", "turn_ended", "loop_stopped"] as const) {
      rowOf("from-here", event).click();
      await waitFor(() => !told("from-here", event), `${event} off`);
      const here = news("local");
      expect({ waiting: here.waiting, turn_ended: here.turn_ended, loop_stopped: here.loop_stopped }).toEqual({ waiting: true, turn_ended: true, loop_stopped: true, [event]: false });
      expect(news("plane")).toEqual(all(true));
      expect(told("from-plane", event)).toBe(true);
      rowOf("from-here", event).click();
      await waitFor(() => told("from-here", event), `${event} on again`);
    }
    expect(asked.some(([method]) => method === "me.notifications.set")).toBe(false);
  });

  it("takes a choice made in another client, as the watch tells it", async () => {
    const { auth } = planeAuth();
    show(auth);
    await waitFor(() => section("from-plane"), "the platform's rows");
    noticePlaneChoices({ events: [{ event: "run_ended", channels: { app: false, push: true } }] });
    await waitFor(() => !told("from-plane", "run_ended"), "the other client's choice");
    expect(news("plane")).toEqual(all(true, { run_ended: false }));
  });

  it("puts a row back, and says why, where the platform did not keep the choice", async () => {
    const { auth } = planeAuth({ refuse: true });
    show(auth);
    await waitFor(() => section("from-plane"), "the platform's rows");
    rowOf("from-plane", "waiting").click();
    await sees("It did not change: the plane is away.");
    expect(told("from-plane", "waiting")).toBe(true);
    expect(news("plane").waiting).toBe(true);
  });

  it("counts in a row of the list only what the person chose to hear of", async () => {
    localStorage.setItem("troupe.pref.notify.events", JSON.stringify({ turn_ended: { app: false } }));
    const row = (unseen: FleetRow["unseen"]): FleetRow => ({ id: "s-row", title: "/home/ada/kunder", source: "daemon", unseen }) as FleetRow;
    noticeRows([row({ since: "t1", turns: 0, approvals: 0, questions: 0 })], null);
    FakeNotification.sent = [];
    noticeRows([row({ since: "t1", turns: 1, approvals: 0, questions: 0 })], null);
    expect(FakeNotification.sent).toEqual([]);
    noticeRows([row({ since: "t1", turns: 2, approvals: 1, questions: 0 })], null);
    expect(FakeNotification.sent).toEqual(["1 approval asked"]);
  });
});

describe("the Notifications page, with a platform from before it kept the choices", () => {
  it("chooses the platform's news with this computer's, all five rows, and asks the platform for nothing", async () => {
    const { auth, asked } = planeAuth({ before: true });
    show(auth);
    await sees("Your platform does not keep these choices yet");
    expect(section("from-plane")).toBeNull();
    expect(rowsOf("from-here")).toEqual([...NOTIFY_EVENTS]);
    expect(news("plane")).toEqual(all(true));

    rowOf("from-here", "run_ended").click();
    await waitFor(() => !told("from-here", "run_ended"), "a run's ending off");
    expect(news("plane")).toEqual(all(true, { run_ended: false }));
    rowOf("from-here", "waiting").click();
    await waitFor(() => !told("from-here", "waiting"), "waiting off");
    expect(news("plane")).toEqual(all(true, { run_ended: false, waiting: false }));
    expect(news("local").waiting).toBe(false);
    expect(asked.map(([method]) => method)).toEqual(["initialize"]);
  });
});

describe("the Notifications page, with no platform", () => {
  it("has this computer's three rows and its switch, and is silent while the switch is off", async () => {
    show(null);
    await waitFor(() => section("from-here"), "this computer's rows");
    expect(section("from-plane")).toBeNull();
    expect(rowsOf("from-here")).toEqual(["waiting", "turn_ended", "loop_stopped"]);
    await sees("heard whether or not you are signed in");
    const here = (): boolean[] => {
      const n = news("local");
      return [n.waiting, n.turn_ended, n.loop_stopped];
    };
    expect(here()).toEqual([true, true, true]);

    rowOf("from-here", "turn_ended").click();
    await waitFor(() => !told("from-here", "turn_ended"), "a turn's ending off");
    expect(here()).toEqual([true, false, true]);

    // The switch there always was: off, nothing is shown, and the rows keep what they said.
    [...section("here")!.querySelectorAll("button")].find((b) => b.textContent?.startsWith("Off"))!.click();
    await waitFor(() => localStorage.getItem("troupe.pref.notify") === "off", "this computer's switch off");
    expect(here()).toEqual([false, false, false]);
    expect(told("from-here", "waiting")).toBe(true);
    expect(told("from-here", "turn_ended")).toBe(false);
  });

  it("says under the switch where it stands, in each of the four states, and nothing while it is off (troupe #1454)", async () => {
    const said = async (permission: NotificationPermission | "unsupported"): Promise<string | null> => {
      unmount?.();
      resetNotifications();
      if (permission === "unsupported") delete (globalThis as { Notification?: unknown }).Notification;
      else {
        (globalThis as { Notification?: unknown }).Notification = FakeNotification;
        FakeNotification.permission = permission;
      }
      await askPermission();
      show(null, false);
      const here = await waitFor(() => section("here"), "the switch");
      await sleep(20);
      return here.querySelector("p.note")?.textContent ?? null;
    };
    expect(await said("granted")).toBeNull();
    expect(await said("default")).toBe("Troupe has not been allowed to show notifications yet. Choose Off and then On to be asked again, or allow it in the browser's settings.");
    expect(await said("denied")).toContain("Troupe will not ask again");
    expect(await said("unsupported")).toContain("This browser cannot show notifications");

    localStorage.setItem("troupe.pref.notify", "off");
    expect(await said("denied")).toBeNull();
  });

  it("starts off where nothing was chosen, and asks only when On is chosen (troupe #1454)", async () => {
    localStorage.removeItem("troupe.pref.notify");
    resetNotifications();
    let asked = 0;
    FakeNotification.permission = "default";
    const request = FakeNotification.requestPermission;
    FakeNotification.requestPermission = async () => {
      asked += 1;
      FakeNotification.permission = "granted";
      return "granted";
    };
    try {
      show(null, false);
      const here = await waitFor(() => section("here"), "the switch");
      await sleep(20);
      expect(asked).toBe(0);
      expect(here.querySelector("p.note")).toBeNull();
      [...here.querySelectorAll("button")].find((b) => b.textContent?.startsWith("On"))!.click();
      await waitFor(() => asked === 1, "the question, put by choosing On");
      await waitFor(() => localStorage.getItem("troupe.pref.notify") === "on", "the switch on");
      await sleep(20);
      expect(asked).toBe(1);
      expect(here.querySelector("p.note")).toBeNull();
    } finally {
      FakeNotification.requestPermission = request;
    }
  });

  it("shows only the switch in a browser with no sessions of its own", async () => {
    show(null, false);
    await waitFor(() => section("here"), "the switch");
    await sleep(50);
    expect(section("from-here")).toBeNull();
    expect(section("from-plane")).toBeNull();
  });
});
