// Notifications (issue #119): a session that finishes a turn or raises an approval or a
// question while this window is not in front, or while nobody here is reading it, says
// so once — and not while the person is looking at it. A computer's notifications start
// off (troupe #1454): nothing asks for permission by itself, choosing On is what asks, a
// refusal is kept, and the preference turns it all off. The page's `Notification` stands
// in for the OS's here, as it does in a browser.

import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { WebSocket as NodeWebSocket } from "ws";
import type { DurableEvent, FleetRow, PlaneEvent } from "@troupe/client";
import { App } from "../src/App";
import { ANSWER_MS, askPermission, noticeEvent, noticePlaneEvent, noticePlaneSends, noticeRows, noticeRunEnded, notificationsOn, resetNotifications } from "../src/notify";
import { FakeDaemon } from "../../../packages/client/test/support/daemon.js";
import { button, render, sessionOpener, sleep, startOnTheList, waitFor } from "./support";

Element.prototype.scrollIntoView = function scrollIntoView() {};
globalThis.WebSocket = NodeWebSocket as unknown as typeof WebSocket;

class FakeNotification {
  static permission: NotificationPermission = "granted";
  static answer: NotificationPermission = "granted";
  static asked = 0;
  static sent: Array<{ title: string; body: string | undefined }> = [];
  static shown: FakeNotification[] = [];
  static async requestPermission(): Promise<NotificationPermission> {
    FakeNotification.asked += 1;
    FakeNotification.permission = FakeNotification.answer;
    return FakeNotification.answer;
  }
  onclick: (() => void) | null = null;
  constructor(title: string, opts: NotificationOptions = {}) {
    FakeNotification.sent.push({ title, body: opts.body });
    FakeNotification.shown.push(this);
  }
  close(): void {}
}

let daemon: FakeDaemon;
let unmount: (() => void) | null = null;
let focused = true;

const row = (workspace: string): HTMLButtonElement | undefined =>
  [...document.querySelectorAll<HTMLButtonElement>("button.row")].find((b) => b.textContent?.includes(workspace));

beforeEach(async () => {
  localStorage.clear();
  localStorage.setItem("troupe.pref.localOnly", "yes");
  // Turned on, as a person does on the Notifications page; the test of the start clears it.
  localStorage.setItem("troupe.pref.notify", "on");
  startOnTheList();
  resetNotifications();
  FakeNotification.permission = "granted";
  FakeNotification.answer = "granted";
  FakeNotification.asked = 0;
  FakeNotification.sent = [];
  FakeNotification.shown = [];
  (globalThis as { Notification?: unknown }).Notification = FakeNotification;
  focused = true;
  Object.defineProperty(document, "hasFocus", { configurable: true, value: () => focused });
  daemon = new FakeDaemon({ osUser: "ada" });
  await daemon.start();
  location.hash = `#daemon=${daemon.port}:${daemon.token}`;
});

afterEach(async () => {
  close();
  unmount?.();
  unmount = null;
  location.hash = "";
  delete (globalThis as { Notification?: unknown }).Notification;
  delete window.troupe;
  vi.restoreAllMocks();
  await daemon.stop();
});

/** Open a session from the list, and wait until the screen is reading it (see goal-loop.test.tsx). */
const { open, close } = sessionOpener(() => daemon);

let nextSeq = 1;
const event = (type: string, data: Record<string, unknown> = {}): DurableEvent => ({
  seq: nextSeq++,
  prev_hash: null,
  ts: new Date().toISOString(),
  actor: { kind: "system" },
  agent: ["root"],
  type,
  v: 1,
  data,
});

describe("notifications", () => {
  it("takes nothing in a session's replay for news, and reads it only for whether a loop runs", async () => {
    expect(await askPermission()).toBe("granted");
    noticeRows([{ id: "s-9", title: "/home/ada/replayed" } as FleetRow], null);
    focused = false;
    noticeEvent("s-9", event("turn_ended"), false);
    noticeEvent("s-9", event("question_asked", { call_id: "q-1", question: "Formal?" }), false);
    noticeEvent("s-9", event("loop_started", { loop_id: "loop-1" }), false);
    // Live, but the loop's own turn: the loop ending is the news.
    noticeEvent("s-9", event("turn_ended"), true);
    expect(FakeNotification.sent).toEqual([]);
    noticeEvent("s-9", event("loop_stopped", { loop_id: "loop-1", reason: "max_iterations" }), true);
    noticeEvent("s-9", event("turn_ended"), true);
    expect(FakeNotification.sent).toEqual([
      { title: "/home/ada/replayed", body: "The loop stopped" },
      { title: "/home/ada/replayed", body: "1 turn finished" },
    ]);
  });

  it("says what the session on screen did while the window was not in front, once per event, and nothing while it is", async () => {
    const session = daemon.seed("/home/ada/release");
    await open("/home/ada/release");
    await sleep(200);
    expect(FakeNotification.sent).toEqual([]);

    focused = false;
    session.log.append("turn_ended", {});
    await waitFor(() => FakeNotification.sent.length === 1, "the turn said");
    expect(FakeNotification.sent[0]).toEqual({ title: "/home/ada/release", body: "1 turn finished" });

    session.log.append("approval_requested", { call_id: "call-7", tool: "shell", args: { command: "rm -rf build" }, agent_path: ["root"] });
    await waitFor(() => FakeNotification.sent.length === 2, "the approval said");
    expect(FakeNotification.sent[1]!.body).toBe("Waiting for you: run shell?");

    // The same approval asked again, as a session that wakes asks it: said once.
    session.log.append("approval_requested", { call_id: "call-7", tool: "shell", args: { command: "rm -rf build" }, agent_path: ["root"] });
    daemon.ask(session.id, { call_id: "q-1", question: "Formal or casual?" });
    await waitFor(() => FakeNotification.sent.length === 3, "the question said");
    expect(FakeNotification.sent[2]!.body).toBe("Waiting for you: Formal or casual?");

    daemon.ask(session.id, { call_id: "q-2", question: "2 questions:", questions: [{ id: "a", question: "Which colour?" }, { id: "b", question: "Which size?" }] });
    await waitFor(() => FakeNotification.sent.length === 4, "the questions said");
    expect(FakeNotification.sent[3]!.body).toBe("Waiting for you: 2 questions: Which colour?");

    // A loop's turns are its own business; the loop ending is the news.
    session.log.append("loop_started", { loop_id: "loop-1", max_iterations: 3, max_failures: 3, goal: "g" });
    session.log.append("turn_ended", {});
    session.log.append("loop_stopped", { loop_id: "loop-1", reason: "goal_complete", iterations: 1, summary: "done" });
    await waitFor(() => FakeNotification.sent.length === 5, "the loop's end said");
    expect(FakeNotification.sent[4]!.body).toBe("The loop is done: the goal is met");

    // Looking at it again: nothing, however much happens.
    focused = true;
    session.log.append("turn_ended", {});
    daemon.ask(session.id, { call_id: "q-3", question: "And now?" });
    await sleep(300);
    expect(FakeNotification.sent).toHaveLength(5);
  });

  it("says a trigger's run ended, from the plane's watch, once per run, titled with the trigger (#1312)", async () => {
    await askPermission();
    const ended = { run_id: "r-1", session_id: "s-run", team: "eng", trigger: "morning-prs", state: "done", ended_at: "2026-11-30T07:01:00Z" };
    noticeRunEnded(ended);
    noticeRunEnded(ended);
    expect(FakeNotification.sent).toEqual([{ title: "morning-prs in eng", body: "The run is done" }]);

    noticeRunEnded({ ...ended, run_id: "r-2", state: "failed", failed_reason: "the budget ran out", ended_at: "2026-11-30T08:01:00Z" });
    expect(FakeNotification.sent[1]).toEqual({ title: "morning-prs in eng", body: "The run failed: the budget ran out" });

    // Its click opens the run's session, as any other notification's does.
    expect(FakeNotification.shown).toHaveLength(2);
  });

  // The plane says its own sessions' news itself (#1345): a pod session waiting, ending a turn
  // or stopping a loop is told by the watch, once, and the session's own events here say
  // nothing of it, so nobody is told one thing twice.
  it("says a pod session's news once, from the plane, where the plane sends it, and not from its events", async () => {
    await askPermission();
    noticeRows([{ id: "s-pod", title: "release notes", source: "plane" } as FleetRow], null);
    noticePlaneSends(true);
    focused = false;

    const asked: PlaneEvent = { id: "s-pod:call:c-1", event: "waiting", session_id: "s-pod", team: "eng", trigger: null, state: "waiting", reason: "question", link: null, at: "2026-12-03T10:00:00Z" };
    noticePlaneEvent(asked);
    noticePlaneEvent(asked);
    // The same session's own events, as an open screen reads them: the plane's to say.
    noticeEvent("s-pod", event("question_asked", { call_id: "c-1", question: "Formal?" }), true, "pod");
    noticeEvent("s-pod", event("turn_ended"), true, "pod");
    expect(FakeNotification.sent).toEqual([{ title: "release notes", body: "Waiting for you: a question" }]);

    noticePlaneEvent({ ...asked, id: "s-pod:seq:9", event: "loop_stopped", state: "idle", reason: "goal_complete" });
    // A session not in the list yet is titled by its team.
    noticePlaneEvent({ ...asked, id: "s-new:seq:2", session_id: "s-new", event: "turn_ended", state: "idle", reason: "agent_failed" });
    expect(FakeNotification.sent.slice(1)).toEqual([
      { title: "release notes", body: "The loop is done: the goal is met" },
      { title: "A session in eng", body: "The turn failed: the agent kept crashing and the session stopped" },
    ]);

    // A laptop's session relayed through the plane is still heard by its events.
    noticeEvent("s-relayed", event("turn_ended"), true, "plane");
    expect(FakeNotification.sent).toHaveLength(4);
  });

  it("hears a pod session by its events where the plane does not send its news", async () => {
    await askPermission();
    noticeRows([{ id: "s-pod", title: "release notes", source: "plane" } as FleetRow], null);
    focused = false;
    noticeEvent("s-pod", event("question_asked", { call_id: "c-1", question: "Formal?" }), true, "pod");
    expect(FakeNotification.sent).toEqual([{ title: "release notes", body: "Waiting for you: Formal?" }]);
  });

  it("says what a session nobody here is reading did, from the list, once", async () => {
    const other = daemon.seed("/home/ada/kunder");
    daemon.markSeen(other.id);
    other.log.append("turn_ended", {}); // there already when the list first came: its marker says it
    unmount = render(<App />).unmount;
    await waitFor(() => row("/home/ada/kunder")?.querySelector(".pill.new"), "the list with its marker");
    await sleep(300);
    expect(FakeNotification.sent).toEqual([]);

    // With the window in front too: nothing on screen is reading this session.
    other.log.append("turn_ended", {});
    other.pendingQuestions = 1;
    daemon.ask(other.id, { call_id: "q-1", question: "Formal or casual?" });
    await waitFor(() => FakeNotification.sent.length === 1, "the news from the list", 10_000);
    expect(FakeNotification.sent[0]).toEqual({ title: "/home/ada/kunder", body: "1 turn finished, 1 question waiting" });

    // The next polls say the same counts: nothing more.
    await sleep(4_500);
    expect(FakeNotification.sent).toHaveLength(1);
  });

  it("starts off and asks nothing by itself; choosing On asks once, a refusal is kept, and it stays quiet when turned off", async () => {
    localStorage.removeItem("troupe.pref.notify");
    FakeNotification.permission = "default";
    FakeNotification.answer = "denied";
    const session = daemon.seed("/home/ada/release");
    unmount = render(<App />).unmount;
    await waitFor(() => row("/home/ada/release"), "the list");
    expect(notificationsOn()).toBe(false);

    // What the person does here is not a question to the browser.
    window.dispatchEvent(new Event("pointerdown"));
    window.dispatchEvent(new Event("keydown"));
    await sleep(100);
    expect(FakeNotification.asked).toBe(0);

    // The switch says Off, and nothing under it.
    button("Notifications", document.querySelector(".rail nav")!)!.click();
    const here = await waitFor(() => document.querySelector<HTMLElement>(".notifications section.here"), "the switch");
    // at once: drawn with the section waited for
    expect(button("Off", here)!.getAttribute("aria-pressed")).toBe("true");
    // at once: drawn with the section waited for
    expect(button("On", here)!.getAttribute("aria-pressed")).toBe("false");
    expect(here.querySelector("p.note")).toBeNull();

    // On is what asks; the refusal is said, and choosing On again does not ask again.
    button("On", here)!.click();
    await waitFor(() => FakeNotification.asked === 1, "the one question");
    await waitFor(() => here.textContent?.includes("Troupe will not ask again"), "the refusal, said under the switch");
    expect(notificationsOn()).toBe(true);
    button("Off", here)!.click();
    button("On", here)!.click();
    await sleep(100);
    expect(FakeNotification.asked).toBe(1);
    expect(localStorage.getItem("troupe.pref.notify.asked")).toBeNull();

    // Refused: nothing is shown.
    unmount!();
    await open("/home/ada/release");
    focused = false;
    session.log.append("turn_ended", {});
    await sleep(300);
    expect(FakeNotification.sent).toEqual([]);

    // Allowed, but turned off here, which the daemon keeps too: still nothing.
    FakeNotification.permission = "granted";
    close();
    resetNotifications();
    localStorage.setItem("troupe.pref.notify", "off");
    daemon.ui["ui.notifications"] = false;
    await open("/home/ada/release");
    focused = false;
    session.log.append("turn_ended", {});
    await sleep(300);
    expect(FakeNotification.sent).toEqual([]);
    expect(FakeNotification.asked).toBe(1);
  });
});

/** The screen, as far as these tests need to know it: a session open, or the list. */
const sessionOnScreen = (): boolean => Boolean(document.querySelector('textarea[aria-label="Message"]'));

/** A session nobody here reads, read once, and the list showing it with nothing new. */
async function awayFromTheList(workspace: string): Promise<ReturnType<FakeDaemon["seed"]>> {
  const other = daemon.seed(workspace);
  daemon.markSeen(other.id);
  unmount = render(<App />).unmount;
  await waitFor(() => row(workspace), "the list");
  await sleep(4_500); // one poll after the first, so the row's first sight is recorded
  return other;
}

describe("answering a notification", () => {
  it("opens its session when it is clicked, and brings the window forward", async () => {
    const focus = vi.spyOn(window, "focus").mockImplementation(() => undefined);
    const other = await awayFromTheList("/home/ada/kunder");

    focused = false;
    other.log.append("turn_ended", {});
    await waitFor(() => FakeNotification.shown.length === 1, "the notification");
    expect(sessionOnScreen()).toBe(false);

    FakeNotification.shown[0]!.onclick!();
    await waitFor(sessionOnScreen, "the session the notification was about");
    expect(document.body.textContent).toContain("/home/ada/kunder");
    expect(focus).toHaveBeenCalled();
  });

  it("where the shell hears a click, it opens the session that notification was about", async () => {
    // The desktop shell on Windows: its own toasts, and the click on one reported with
    // the session it was shown for.
    vi.spyOn(window, "focus").mockImplementation(() => undefined);
    const shown: Array<{ body: string; sessionId: string }> = [];
    let clicked: ((sessionId: string) => void) | null = null;
    window.troupe = {
      name: "Test shell",
      version: "0",
      notifications: {
        permission: async () => "granted",
        request: async () => "granted",
        send: async (_title, body, sessionId) => void shown.push({ body, sessionId }),
        onOpen: (listener) => {
          clicked = listener;
          return () => {
            clicked = null;
          };
        },
      },
    };
    const first = daemon.seed("/home/ada/first");
    daemon.markSeen(first.id);
    const other = await awayFromTheList("/home/ada/kunder");
    await waitFor(() => clicked, "the app listening for the shell");

    // Two notifications while the window is not in front; the person clicks the older.
    focused = false;
    first.log.append("turn_ended", {});
    await waitFor(() => shown.length === 1, "the first notification");
    other.log.append("turn_ended", {});
    await waitFor(() => shown.length === 2, "the second notification");
    expect(shown.map((s) => s.sessionId)).toEqual([first.id, other.id]);

    clicked!(first.id);
    focused = true;
    window.dispatchEvent(new Event("focus"));
    await waitFor(sessionOnScreen, "the session the click was on");
    await sleep(200);
    expect(document.querySelector("h1.title")?.textContent).toBe("/home/ada/first");

    // Gone with the app: nothing is left listening.
    unmount!();
    unmount = null;
    expect(clicked).toBeNull();
  });

  it("where the notification says nothing of a click, the window coming back shortly after opens its session", async () => {
    // The desktop shell's notifications: shown by the OS, and no click reported.
    const shown: Array<{ title: string; body: string }> = [];
    window.troupe = {
      name: "Test shell",
      version: "0",
      notifications: {
        permission: async () => "granted",
        request: async () => "granted",
        send: async (title, body) => void shown.push({ title, body }),
      },
    };
    const other = await awayFromTheList("/home/ada/kunder");

    // Said while the window is in front: nothing is waiting for an answer.
    other.log.append("turn_ended", {});
    await waitFor(() => shown.length === 1, "the first notification");
    window.dispatchEvent(new Event("focus"));
    await sleep(200);
    expect(sessionOnScreen()).toBe(false);

    // Said while it is not, and the person comes back to it: the session opens.
    focused = false;
    other.log.append("turn_ended", {});
    await waitFor(() => shown.length === 2, "the second notification");
    focused = true;
    window.dispatchEvent(new Event("focus"));
    await waitFor(sessionOnScreen, "the session the notification was about");
    expect(document.body.textContent).toContain("/home/ada/kunder");

    // Too long after, coming back is only coming back.
    document.querySelector<HTMLButtonElement>(".rail nav button")!.click();
    await waitFor(() => !sessionOnScreen() && row("/home/ada/kunder"), "the list again");
    const third = daemon.seed("/home/ada/notes");
    daemon.markSeen(third.id);
    await sleep(4_500);
    focused = false;
    third.log.append("turn_ended", {});
    await waitFor(() => shown.length === 3, "the third notification");
    const now = Date.now();
    vi.spyOn(Date, "now").mockReturnValue(now + ANSWER_MS + 1_000);
    focused = true;
    window.dispatchEvent(new Event("focus"));
    await sleep(300);
    expect(sessionOnScreen()).toBe(false);
  });
});
