// Telling the person when they are not looking (issue #119's last box): a notification
// when a session finishes a turn or raises an approval or a question while this window
// is not in front, or while the session is not the one on screen.
//
// News arrives four ways, and each is the only one for its case:
//
//   rows     what the list polls. A session nobody is reading counts what happened since
//            the last reader left (`unseen`, PROTOCOL.md §6), and a count that goes up is
//            news — whether or not this window is in front, since nothing on screen shows
//            that session. A plane's rows count nothing.
//   events   a session this window is reading, whose `unseen` therefore stays empty: its
//            own `turn_ended`, `approval_requested` and `question_asked` once the replay is
//            over, and only while the window is not in front. A loop's turns are its own
//            business; the loop ending is the news.
//   plane    the plane's watch, for a session on a pod: the plane says itself when one
//            waits for the person, ends a turn or stops a loop (`notifications.event`,
//            #1345), whether or not this window reads it, so a pod session's own events
//            say nothing here and nobody is told one thing twice. A plane from before it
//            says none, and a pod session open here is heard by its events as before.
//   runs     the plane's watch too: a run of a trigger that names the person ended, where
//            the trigger asks for them to hear (`trigger.run_ended`, #1312). Nobody started
//            it here, so nothing else would say so.
//
// A session whose news is the plane's is left to its screen while that is in front. Each
// thing is said once: a count is remembered per session, an approval or a question by its
// call id, which a session that wakes asks again under, and the plane's by its own id.
//
// Where it goes is the shell's, when it has one (WebView2 refuses the page's own), and
// the page's `Notification` in a browser. This computer's switch starts off, and nothing
// asks the OS or the browser by itself: turning the switch on is what asks, or turning an
// event on under it, while the question has not been answered. A refusal is kept, and the
// page says where to change it.
//
// What is said is the person's choice, an event at a time (troupe #1329, the Notifications
// page). Of what the plane's sessions and triggers do, the plane keeps the choices, so they
// are the same in every client the person signs in to; of what this computer's own sessions
// do, this computer keeps them, in the same shape, since a session here needs no sign-in to
// be heard. A plane from before it keeps none, and its news is chosen with this computer's.
// Above both is this computer's own switch, whether it shows notifications at all, which
// follows the person to the next client here through the daemon (`ui.notifications`,
// shared.ts).
//
// A notification leads to its session. A browser says when one is clicked, and the click
// brings the window forward and opens the session. So does the shell on Windows, which
// shows its toasts itself to hear their clicks. Elsewhere the shell's cannot: the
// notification plugin reports a click only on a phone, since on a desktop it shows the
// toast and lets go of the handle that would hear it. So there, and wherever a click goes
// unheard, the window coming to the front shortly after a notification, however it got
// there, is taken as the answer to it, and opens the session the last one was about.

import { useEffect, useState } from "react";
import {
  choicesFrom,
  deleteOwnWebhook,
  describeUnseen,
  knowsOwnWebhooks,
  knowsWebhooks,
  NOTIFICATIONS_DEFAULT,
  ownMostFrom,
  planeCapabilities,
  planeDeliveries,
  planeEventTitle,
  planeEventWords,
  planeKnowsEvents,
  planeKnowsNotifications,
  planeNotifications,
  putOwnWebhook,
  runEndedWords,
  runEvent,
  setPlaneHandle,
  setPlaneNotification,
  setPlaneWebhook,
  testPlaneWebhook,
  wantsNotification,
  webhooksFrom,
  withChoice,
} from "@troupe/client";
import type { AuthSession, Delivery, DurableEvent, FleetRow, NotifyChoices, NotifyEvent, OwnWebhookPut, OwnWebhookPutAnswer, PlaneEvent, PlaneWebhook, RunEnded, TroupeEvent, Unseen } from "@troupe/client";
import { onSharedChange, share } from "./shared";
import { prefs, shell } from "./shell";
import type { NotifyPermission } from "./shell";

export type Permission = NotifyPermission | "unsupported";

interface Backend {
  permission(): Promise<Permission>;
  request(): Promise<Permission>;
  send(title: string, body: string, tag: string): void;
}

function backend(): Backend | null {
  const s = shell()?.notifications;
  if (s) {
    return {
      permission: () => s.permission(),
      request: () => s.request(),
      send: (title, body, tag) => void s.send(title, body, tag).catch(() => undefined),
    };
  }
  const N = (globalThis as { Notification?: typeof Notification }).Notification;
  if (!N) return null;
  return {
    permission: async () => N.permission as Permission,
    request: async () => (await N.requestPermission()) as Permission,
    // One per session: a later one replaces what is still up rather than stacking. The
    // tag is the session, which a click opens.
    send: (title, body, tag) => {
      const n = new N(title, { body, tag });
      n.onclick = () => {
        n.close();
        answered(tag);
      };
    },
  };
}

// -- state ----------------------------------------------------------------------------

/** How soon after a notification the window coming to the front counts as answering it. */
export const ANSWER_MS = 15_000;

let permission: Permission = "default";
const counts = new Map<string, Unseen>();
const titles = new Map<string, string>();
const looping = new Set<string>();
const said = new Set<string>();
const listeners = new Set<() => void>();
/** Opens a session; the app's, while it is mounted. */
let opener: ((sessionId: string) => void) | null = null;
/** The last notification said while the window was not in front, until it comes back. */
let unanswered: { sessionId: string; at: number } | null = null;
/** The session on screen, whose own events say what happens in it. */
let onScreenNow: string | null = null;
/** The person's choices as the plane keeps them; null signed out, and with a plane that keeps none. */
let planeChoices: NotifyChoices | null = null;
/** Whether the plane signed in to says its own sessions' news itself (`notification_events`). */
let planeSends = false;

/**
 * Where news came from: this computer's own daemon, the plane (a laptop's session relayed
 * through it, a trigger's run), or a session on one of the plane's pods, whose news the
 * plane says itself where it can.
 */
export type NotifyOrigin = "local" | "plane" | "pod";

function changed(): void {
  for (const l of listeners) l();
}

/** This computer's switch: off until the person turns it on, and kept on by one who did. */
export function notificationsOn(): boolean {
  return prefs.get("notify", NOTIFICATIONS_DEFAULT ? "on" : "off") === "on";
}

/** Whether this window is the one in front. */
function focused(): boolean {
  const d = globalThis.document;
  return Boolean(d && d.visibilityState !== "hidden" && d.hasFocus());
}

/** This computer's own choices, kept here: of its own sessions, and of a plane's that keeps none. */
function localChoices(): NotifyChoices {
  try {
    const kept: unknown = JSON.parse(prefs.get("notify.events", "{}"));
    return kept && typeof kept === "object" ? (kept as NotifyChoices) : {};
  } catch {
    return {};
  }
}

/** Whether the person chose to be told of `event` from there: the plane's word for the plane's, where it keeps one. */
export function notificationWanted(event: NotifyEvent, origin: NotifyOrigin): boolean {
  return wantsNotification(origin !== "local" && planeChoices ? planeChoices : localChoices(), event);
}

function say(sessionId: string, key: string, body: string, event: NotifyEvent, origin: NotifyOrigin, title?: string): void {
  if (said.has(key)) return;
  said.add(key);
  if (!notificationsOn() || !notificationWanted(event, origin) || permission !== "granted") return;
  const b = backend();
  if (!b) return;
  b.send(title ?? titles.get(sessionId) ?? sessionId, body, sessionId);
  if (!focused()) unanswered = { sessionId, at: Date.now() };
}

/** A notification was clicked: the window to the front, and its session open, where it names one. */
function answered(sessionId: string): void {
  unanswered = null;
  globalThis.focus?.();
  if (sessionId) opener?.(sessionId);
}

/** The window came to the front: soon enough after a notification, that is its answer. */
function cameBack(): void {
  const last = unanswered;
  unanswered = null;
  if (last && last.sessionId && Date.now() - last.at <= ANSWER_MS) opener?.(last.sessionId);
}

// -- the ways news arrives ------------------------------------------------------------

/**
 * The list's rows, each time it is polled. The first sight of a row is what was there
 * already, which its marker says; what it counts after that is news. A pod session's is
 * the plane's to say, where it says it.
 */
export function noticeRows(rows: FleetRow[], onScreen: string | null): void {
  for (const row of rows) {
    if (row.title) titles.set(row.id, row.title);
    const now = row.unseen;
    if (!now || (row.source === "plane" && planeSends)) continue;
    const before = counts.get(row.id);
    counts.set(row.id, now);
    if (!before || row.id === onScreen || now.since === null) continue;
    // A new `since` is a new stretch of nobody reading: everything in it is news.
    const fresh = before.since !== now.since;
    // Only what the person chose to hear of counts as news: a row says several things at once.
    const origin: NotifyOrigin = row.source === "plane" || row.source === "remote" ? "plane" : "local";
    const turns = notificationWanted("turn_ended", origin);
    const waits = notificationWanted("waiting", origin);
    const news = {
      turns: turns ? Math.max(0, now.turns - (fresh ? 0 : before.turns)) : 0,
      approvals: waits ? Math.max(0, now.approvals - (fresh ? 0 : before.approvals)) : 0,
      questions: waits ? Math.max(0, now.questions - (fresh ? 0 : before.questions)) : 0,
    };
    if (news.turns + news.approvals + news.questions === 0) continue;
    // A turn that failed is the news, whatever else came with it: the session stopped on it.
    const body = news.turns > 0 && row.failed ? turnFailed(row.failed.detail) : describeUnseen(news, row);
    say(row.id, `${row.id}:${now.since}:${now.turns}:${now.approvals}:${now.questions}`, body, news.turns > 0 ? "turn_ended" : "waiting", origin);
  }
}

/**
 * One event of a session this window is reading. `live` is false for the replay, which
 * is only read for whether a loop is running. `origin` is where the session is read from,
 * which says whose choices its news goes by; a pod session's news is the plane's to say,
 * where it says it (`noticePlaneEvent`), and its events here say nothing.
 */
export function noticeEvent(sessionId: string, e: TroupeEvent, live: boolean, origin: NotifyOrigin = "local"): void {
  if (e.ephemeral) return;
  const d = e as DurableEvent;
  if (d.type === "loop_started") looping.add(sessionId);
  if (d.type === "loop_stopped") looping.delete(sessionId);
  if (!live || focused() || (origin === "pod" && planeSends)) return;
  const callId = typeof d.data["call_id"] === "string" ? d.data["call_id"] : String(d.seq);
  switch (d.type) {
    case "turn_ended":
      if (d.agent.length !== 1) return;
      // A root that kept crashing ends its turn so, and its session stops with it:
      // news in a loop too, since the loop stops with it and says nothing more.
      if (d.data["reason"] === "agent_failed") {
        say(sessionId, `${sessionId}:${d.seq}`, turnFailed(typeof d.data["detail"] === "string" ? d.data["detail"] : null), "turn_ended", origin);
      } else if (!looping.has(sessionId)) {
        say(sessionId, `${sessionId}:${d.seq}`, "1 turn finished", "turn_ended", origin);
      }
      return;
    case "loop_stopped":
      say(sessionId, `${sessionId}:${d.seq}`, d.data["reason"] === "goal_complete" ? "The loop is done: the goal is met" : "The loop stopped", "loop_stopped", origin);
      return;
    case "approval_requested":
      say(sessionId, `${sessionId}:call:${callId}`, `Waiting for you: ${typeof d.data["tool"] === "string" ? `run ${d.data["tool"]}?` : "an approval"}`, "waiting", origin);
      return;
    case "question_asked":
      say(sessionId, `${sessionId}:call:${callId}`, `Waiting for you: ${typeof d.data["question"] === "string" ? d.data["question"] : "a question"}`, "waiting", origin);
      return;
    default:
      return;
  }
}

/**
 * A run of a trigger that names the person ended. Titled with the trigger, since the run's
 * session has no title anyone gave it, and said once per run and ending. A plane that keeps
 * the person's choices sends only what they chose; one from before it sends every run, and
 * this computer's choices say which are shown.
 */
export function noticeRunEnded(e: RunEnded): void {
  if (e.session_id === onScreenNow && focused()) return;
  // The same words a pushed one says with the app closed (`public/sw.js`).
  const { title, body } = runEndedWords(e);
  titles.set(e.session_id, title);
  say(e.session_id, `run:${e.run_id}:${e.ended_at ?? e.state}`, body, runEvent(e), "plane");
}

/**
 * One of the plane's own sessions waited for the person, ended a turn or stopped a loop, as
 * the plane tells it on their watch. Said once per occurrence, as the plane keys it, and not
 * while that session is on screen and the window in front, where it is seen. Feedback the
 * person sent, raised or closed, is titled as such, never as a session's, and said whatever
 * is on screen, since no session shows it.
 */
export function noticePlaneEvent(e: PlaneEvent): void {
  if (e.event === "feedback") {
    say(e.session_id, e.id, planeEventWords(e), e.event, "pod", planeEventTitle(e));
    return;
  }
  if (e.session_id === onScreenNow && focused()) return;
  // Titled as the list titles the session; one not listed here yet, by its team.
  if (!titles.has(e.session_id)) titles.set(e.session_id, planeEventTitle(e));
  say(e.session_id, e.id, planeEventWords(e), e.event, "pod");
}

/** Whether the plane signed in to says its own sessions' news itself, as its `initialize` answered. */
export function noticePlaneSends(sends: boolean): void {
  planeSends = sends;
}

/** What the plane says the person chose: its answer, or a change told on their watch. */
export function noticePlaneChoices(answer: unknown): void {
  planeChoices = choicesFrom(answer);
  changed();
}

/** What a notification says of a turn the root failed, with what it raised. */
function turnFailed(detail: string | null | undefined): string {
  return `The turn failed${detail ? `: ${detail}` : ""}`;
}

// -- asking ---------------------------------------------------------------------------

/** Ask, and keep the answer: only ever because the person turned notifications, or one of them, on. */
export async function askPermission(): Promise<Permission> {
  const b = backend();
  if (!b) return (permission = "unsupported");
  permission = await b.request().catch((): Permission => "default");
  changed();
  return permission;
}

/** What the OS or the browser says now, read and nothing more: nothing asks by itself. */
async function prepare(): Promise<void> {
  // What an earlier version kept of having asked by itself, which nothing reads now.
  prefs.delete("notify.asked");
  const b = backend();
  permission = b ? await b.permission().catch((): Permission => "default") : "unsupported";
  changed();
}

/**
 * The app's half: what the list says, every time it is polled, and the session on
 * screen, which the rows leave to its own events. `open` is where a notification that
 * was answered leads.
 */
export function useNotifications(rows: FleetRow[], onScreen: string | null, open: (sessionId: string) => void): void {
  useEffect(() => void prepare(), []);
  useEffect(() => noticeRows(rows, onScreen), [rows, onScreen]);
  useEffect(() => {
    onScreenNow = onScreen;
  }, [onScreen]);
  useEffect(() => {
    opener = open;
    globalThis.addEventListener?.("focus", cameBack);
    const stop = shell()?.notifications?.onOpen?.(answered);
    return () => {
      if (opener === open) opener = null;
      globalThis.removeEventListener?.("focus", cameBack);
      stop?.();
    };
  }, [open]);
}

/**
 * The app's half of the plane's choices: asked at each sign-in from a plane that keeps them,
 * and dropped at sign-out. With a plane from before them there are none, and its news goes
 * by this computer's. And whether the plane says its own sessions' news itself, asked at the
 * same time; until it has answered, a pod session open here is heard by its events.
 */
export function usePlaneNotifications(auth: AuthSession | null): void {
  useEffect(() => {
    let live = true;
    planeChoices = null;
    planeSends = false;
    changed();
    if (auth) {
      void planeKnowsEvents(auth)
        .then((sends) => {
          if (live) noticePlaneSends(sends);
        })
        .catch(() => undefined);
      void planeKnowsNotifications(auth)
        .then((known) => (known ? planeNotifications(auth) : null))
        .then((choices) => {
          if (!live || !choices) return;
          planeChoices = choices;
          changed();
        })
        .catch(() => undefined);
    }
    return () => {
      live = false;
    };
  }, [auth]);
}

/**
 * What became of the notifications the plane sent the person, newest first, for the
 * Notifications page: asked once a sign-in, from a plane that says its own sessions' news
 * and records it; null otherwise, and while it is being asked.
 */
export function usePlaneDeliveries(auth: AuthSession | null): Delivery[] | null {
  const [deliveries, setDeliveries] = useState<Delivery[] | null>(null);
  useEffect(() => {
    let live = true;
    setDeliveries(null);
    if (auth) {
      void planeKnowsEvents(auth)
        .then((sends) => (sends ? planeDeliveries(auth) : null))
        .then((listed) => {
          if (live) setDeliveries(listed);
        })
        .catch(() => undefined);
    }
    return () => {
      live = false;
    };
  }, [auth]);
  return deliveries;
}

export interface PlaneWebhooks {
  /** The chat channels the person may choose, or null where the plane has none to offer or is not asked. */
  webhooks: PlaneWebhook[] | null;
  /** Be told of an event on a channel, or not; rejects, and changes nothing, where the plane refuses. */
  choose: (instance: string, event: NotifyEvent, on: boolean) => Promise<void>;
  /** What a channel names the person by; empty clears it. */
  setHandle: (instance: string, handle: string) => Promise<void>;
  /** A sample posted to a channel now: whether it was taken, and why not. */
  test: (instance: string) => Promise<{ delivered: boolean; reason: string | null }>;
  /** How many webhooks of their own the person may have; null where the plane takes none (troupe #1347). */
  ownMost: number | null;
  /** Make or change a webhook of the person's own; rejects with the plane's refusal. */
  putOwn: (channel: OwnWebhookPut) => Promise<OwnWebhookPutAnswer>;
  /** Remove a webhook of the person's own, with every choice for it. */
  removeOwn: (name: string) => Promise<void>;
}

/**
 * The webhook channels the person may choose, for the Notifications page: those an
 * administrator made (troupe #1346), asked where the plane's `initialize` says
 * `notification_webhooks`, and their own (troupe #1347), where it says
 * `notification_own_webhooks`.
 */
export function usePlaneWebhooks(auth: AuthSession | null): PlaneWebhooks {
  const [webhooks, setWebhooks] = useState<PlaneWebhook[] | null>(null);
  const [ownMost, setOwnMost] = useState<number | null>(null);
  useEffect(() => {
    let live = true;
    setWebhooks(null);
    setOwnMost(null);
    if (auth) {
      void planeCapabilities(auth)
        .then(async (caps) => {
          if (!knowsWebhooks(caps)) return;
          const answer = await auth.rpc<unknown>("me.notifications");
          if (!live) return;
          setWebhooks(webhooksFrom(answer));
          setOwnMost(knowsOwnWebhooks(caps) ? ownMostFrom(answer) : null);
        })
        .catch(() => undefined);
    }
    return () => {
      live = false;
    };
  }, [auth]);
  return {
    webhooks,
    ownMost,
    putOwn: async (channel) => {
      if (!auth) throw new Error("not signed in");
      const answer = await putOwnWebhook(auth, channel);
      setWebhooks(answer.webhooks);
      return answer;
    },
    removeOwn: async (name) => {
      if (auth) setWebhooks(await deleteOwnWebhook(auth, name));
    },
    choose: async (instance, event, on) => {
      if (auth) setWebhooks(await setPlaneWebhook(auth, instance, event, on));
    },
    setHandle: async (instance, handle) => {
      if (auth) setWebhooks(await setPlaneHandle(auth, instance, handle));
    },
    test: (instance) => (auth ? testPlaneWebhook(auth, instance) : Promise.resolve({ delivered: false, reason: "not signed in" })),
  };
}

export interface NotificationChoices {
  /** The plane's, where the person is signed in to one that keeps them; null otherwise. */
  plane: NotifyChoices | null;
  /** This computer's own. */
  local: NotifyChoices;
  /** Keep one choice on the plane; rejects, and changes nothing, where the plane refuses. */
  setPlane: (event: NotifyEvent, on: boolean) => Promise<void>;
  setLocal: (event: NotifyEvent, on: boolean) => void;
}

/** The choices, for the Notifications page: what each side keeps, and how to change one. */
export function useNotificationChoices(auth: AuthSession | null): NotificationChoices {
  const [, render] = useState(0);
  useEffect(() => {
    const l = (): void => render((n) => n + 1);
    listeners.add(l);
    return () => void listeners.delete(l);
  }, []);
  return {
    plane: auth ? planeChoices : null,
    local: localChoices(),
    setPlane: async (event, on) => {
      if (!auth) return;
      planeChoices = await setPlaneNotification(auth, event, "app", on);
      changed();
      if (on && permission === "default") void askPermission();
    },
    setLocal: (event, on) => {
      prefs.set("notify.events", JSON.stringify(withChoice(localChoices(), event, "app", on)));
      changed();
      // Turning one on is the person asking, so the question is put if it has not been answered.
      if (on && permission === "default") void askPermission();
    },
  };
}

/** This computer's switch, for the Notifications page: on or off, and what the OS or browser says. */
export function useNotificationSetting(): { on: boolean; permission: Permission; setOn: (on: boolean) => void } {
  const [on, setOnState] = useState(notificationsOn);
  const [, render] = useState(0);
  useEffect(() => {
    const l = (): void => render((n) => n + 1);
    listeners.add(l);
    return () => void listeners.delete(l);
  }, []);
  // Turned on or off in another client: `ui.notifications`, which the daemon keeps (shared.ts).
  useEffect(() => onSharedChange(() => setOnState(notificationsOn())), []);
  return {
    on,
    permission,
    setOn: (next) => {
      share("notify", next ? "on" : "off");
      setOnState(next);
      // Turning it on is the person asking, so the question is put if it has not been answered.
      if (next && permission === "default") void askPermission();
    },
  };
}

/** Forget everything, for tests. */
export function resetNotifications(): void {
  permission = "default";
  counts.clear();
  titles.clear();
  looping.clear();
  said.clear();
  unanswered = null;
  onScreenNow = null;
  planeChoices = null;
  planeSends = false;
}
