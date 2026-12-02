// What a person chose to be told about, and where (troupe #1329): a matrix of events by
// kinds of channel. The events are the five a client told of before there was a choice, and
// each is on until the person turns it off. The plane keeps a person's choices
// (`me.notifications`, `me.notifications.set`) where its `initialize` says `notifications`,
// so they are the same in every client the person signs in to, and tells the open ones of a
// change on their watch (`notifications.changed`). What this computer's own daemon says is
// chosen per computer, in the same shape, since a session here needs no sign-in to be heard.

import { planeCapabilities } from "./lifespan.js";
import type { PlaneAsker } from "./lifespan.js";
import type { RunEnded } from "./remote.js";

/** What a person may be told of. */
export type NotifyEvent = "waiting" | "turn_ended" | "loop_stopped" | "run_ended" | "run_failed";

/** The five, in the order a page lists them. */
export const NOTIFY_EVENTS: readonly NotifyEvent[] = ["waiting", "turn_ended", "loop_stopped", "run_ended", "run_failed"];

/** Those a session produces wherever it runs; the other two are a trigger's run, which only a plane has. */
export const SESSION_EVENTS: readonly NotifyEvent[] = ["waiting", "turn_ended", "loop_stopped"];

/** Where a person is told: an app they have open, or a browser of theirs with the app closed. */
export type NotifyKind = "app" | "push";

/** The choices made: a pair that is absent is on. */
export type NotifyChoices = Partial<Record<NotifyEvent, Partial<Record<NotifyKind, boolean>>>>;

/** Each event as a page says it: its row, and what switching it on means. */
export const NOTIFY_EVENT_WORDS: Record<NotifyEvent, { label: string; says: string }> = {
  waiting: { label: "Waiting for you", says: "A session asks for an approval or an answer." },
  turn_ended: { label: "A turn finished or failed", says: "A session finished what you asked, or stopped on a failure." },
  loop_stopped: { label: "A loop stopped", says: "A loop met its goal, or stopped before it." },
  run_ended: { label: "A trigger's run ended", says: "A run finished, of a trigger that names you and asks for you to hear." },
  run_failed: { label: "A trigger's run failed", says: "A run failed, of a trigger that names you and asks for you to hear." },
};

function isEvent(value: unknown): value is NotifyEvent {
  return typeof value === "string" && (NOTIFY_EVENTS as readonly string[]).includes(value);
}

/**
 * The choices in what `me.notifications` answered or `notifications.changed` carried:
 * `{events: [{event, channels: {app, push}}]}`. An event or a kind this client does not
 * know is left out, and anything that is not a boolean is no choice.
 */
export function choicesFrom(answer: unknown): NotifyChoices {
  const events = (answer as { events?: unknown } | null)?.events;
  const choices: NotifyChoices = {};
  if (!Array.isArray(events)) return choices;
  for (const row of events as Array<{ event?: unknown; channels?: Record<string, unknown> | null } | null>) {
    if (!row || !isEvent(row.event)) continue;
    const channels: Partial<Record<NotifyKind, boolean>> = {};
    for (const kind of ["app", "push"] as const) {
      const on = row.channels?.[kind];
      if (typeof on === "boolean") channels[kind] = on;
    }
    choices[row.event] = channels;
  }
  return choices;
}

/** Whether `event` is told on `kind`: yes, unless it was turned off. */
export function wantsNotification(choices: NotifyChoices, event: NotifyEvent, kind: NotifyKind = "app"): boolean {
  return choices[event]?.[kind] !== false;
}

/** `choices` with one pair set. */
export function withChoice(choices: NotifyChoices, event: NotifyEvent, kind: NotifyKind, on: boolean): NotifyChoices {
  return { ...choices, [event]: { ...choices[event], [kind]: on } };
}

/** Which event a run's ending is: a failed run is a row of its own. */
export function runEvent(e: Pick<RunEnded, "state">): NotifyEvent {
  return e.state === "failed" ? "run_failed" : "run_ended";
}

/** Whether a plane's `initialize` capabilities say it keeps a person's choices. */
export function knowsNotifications(capabilities: Record<string, unknown> | null | undefined): boolean {
  return capabilities?.["notifications"] === true;
}

/** Whether the plane keeps them, from its `initialize`, asked once a sign-in. */
export function planeKnowsNotifications(auth: PlaneAsker): Promise<boolean> {
  return planeCapabilities(auth).then(knowsNotifications);
}

/** The person's choices as the plane keeps them. Only where its `initialize` says `notifications`. */
export function planeNotifications(auth: PlaneAsker): Promise<NotifyChoices> {
  return auth.rpc<unknown>("me.notifications").then(choicesFrom);
}

/** Keep one choice on the plane; the whole of them, as it stands after. */
export function setPlaneNotification(auth: PlaneAsker, event: NotifyEvent, kind: NotifyKind, enabled: boolean): Promise<NotifyChoices> {
  return auth.rpc<unknown>("me.notifications.set", { event, kind, enabled }).then(choicesFrom);
}
