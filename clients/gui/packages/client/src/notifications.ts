// What a person chose to be told about, and where (troupe #1329): a matrix of events by
// kinds of channel. The events are the five a client told of before there was a choice, and
// each is on until the person turns it off. The plane keeps a person's choices
// (`me.notifications`, `me.notifications.set`) where its `initialize` says `notifications`,
// so they are the same in every client the person signs in to, and tells the open ones of a
// change on their watch (`notifications.changed`). What this computer's own daemon says is
// chosen per computer, in the same shape, since a session here needs no sign-in to be heard.
//
// A plane whose `initialize` says `notification_events` (troupe #1345) sends its own
// sessions' three events itself, on the watch as `notifications.event` in one fixed shape,
// records what became of each notification it sent, and lists a person's own
// (`me.notifications.deliveries`). A channel is an instance by name there; the two built in,
// `app` and `push`, are the two kinds a choice named before, so a choice is still kept as
// `{event, kind}`, which every plane takes.

import { planeCapabilities } from "./lifespan.js";
import type { PlaneAsker } from "./lifespan.js";
import type { RunEnded } from "./remote.js";

/** What a person may be told of. */
export type NotifyEvent = "waiting" | "turn_ended" | "loop_stopped" | "run_ended" | "run_failed" | "feedback";

/**
 * Whether a computer shows notifications at all before the person has chosen
 * (`ui.notifications` unset): off, so the browser or the system is asked only when the
 * person turns them on (troupe #1454). The daemon's key table says the same of the key.
 */
export const NOTIFICATIONS_DEFAULT = false;

/** Every one, in the order a page lists them; the last only a plane that takes feedback sends. */
export const NOTIFY_EVENTS: readonly NotifyEvent[] = ["waiting", "turn_ended", "loop_stopped", "run_ended", "run_failed", "feedback"];

/** Those a session produces wherever it runs; the others are a trigger's run and feedback, which only a plane has. */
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
  feedback: { label: "Your feedback", says: "Feedback you sent was raised as an issue, or closed." },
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

/**
 * One of a plane's own sessions waited for the person, ended a turn or stopped a loop, as the
 * plane tells it on the watch (`notifications.event`): lifecycle only, never what was said.
 * A run's ending, which has its own frame, has the same shape in the plane's record.
 */
export interface PlaneEvent {
  /** The occurrence: the same however often the plane is told it, and each notification's key. */
  id: string;
  event: NotifyEvent;
  /** The session it is about; `""` for feedback about none. */
  session_id: string;
  team: string | null;
  trigger: string | null;
  /** The session's status after it: `waiting`, `idle`, `done`, …; for feedback, `raised` or `closed`. */
  state: string | null;
  /** Why, as the harness or the loop says it: `approval`, `question`, `agent_failed`, `goal_complete`, … */
  reason: string | null;
  /** Where the session opens in the web app, or null on a plane without one. */
  link: string | null;
  at: string;
}

/** The event a watch's `notifications.event` carries, or null for one this client cannot read. */
export function planeEventFrom(params: unknown): PlaneEvent | null {
  const e = params as Partial<PlaneEvent> | null;
  if (!e || typeof e.id !== "string" || !isEvent(e.event)) return null;
  // Feedback may be about no session; every other event is about one.
  const session = typeof e.session_id === "string" ? e.session_id : e.event === "feedback" && e.session_id === null ? "" : null;
  if (session === null) return null;
  return {
    id: e.id,
    event: e.event,
    session_id: session,
    team: typeof e.team === "string" ? e.team : null,
    trigger: typeof e.trigger === "string" ? e.trigger : null,
    state: typeof e.state === "string" ? e.state : null,
    reason: typeof e.reason === "string" ? e.reason : null,
    link: typeof e.link === "string" ? e.link : null,
    at: typeof e.at === "string" ? e.at : "",
  };
}

/**
 * What a notification says of a plane session's event, in the words this computer says its
 * own sessions' in; titled by the caller with the session's title. A turn that failed is the
 * news whatever else came with it; a reason is the harness's word, never the session's.
 */
export function planeEventWords(e: Pick<PlaneEvent, "event" | "reason"> & Partial<Pick<PlaneEvent, "state">>): string {
  switch (e.event) {
    case "waiting":
      return e.reason === "question" ? "Waiting for you: a question" : "Waiting for you: an approval";
    case "turn_ended":
      // The transcript's words for the two ways the harness ends a turn.
      if (e.reason === "agent_failed") return "The turn failed: the agent kept crashing and the session stopped";
      if (e.reason === "tool_failures") return "The turn failed: a tool kept failing";
      return "1 turn finished";
    case "loop_stopped":
      return e.reason === "goal_complete" ? "The loop is done: the goal is met" : "The loop stopped";
    case "feedback":
      return e.state === "raised" ? "Raised as an issue" : "Closed";
    default:
      return e.event === "run_failed" ? "The run failed" : "The run is done";
  }
}

/** What a notification of a plane session's event is titled where the session's own title is not at hand (a pushed one carries none). */
export function planeEventTitle(e: Pick<PlaneEvent, "team"> & Partial<Pick<PlaneEvent, "event">>): string {
  if (e.event === "feedback") return "Your feedback";
  return e.team ? `A session in ${e.team}` : "A session";
}

/** Whether a plane's `initialize` capabilities say it sends its own sessions' events. */
export function knowsPlaneEvents(capabilities: Record<string, unknown> | null | undefined): boolean {
  return capabilities?.["notification_events"] === true;
}

/** Whether the plane sends its own sessions' events, from its `initialize`, asked once a sign-in. */
export function planeKnowsEvents(auth: PlaneAsker): Promise<boolean> {
  return planeCapabilities(auth).then(knowsPlaneEvents);
}

/** Where a delivery ended: still being tried, told, not told after its attempts, or gone at the person's end. */
export type DeliveryState = "pending" | "delivered" | "undelivered" | "gone";

/** One notification the plane sent the person, and what became of it (`me.notifications.deliveries`). */
export interface Delivery {
  id: string;
  event: NotifyEvent;
  /** The channel instance: `app` or `push`. */
  instance: string;
  state: DeliveryState;
  attempts: number;
  /** Why it was not told, or why it took a retry. */
  reason: string | null;
  session_id: string | null;
  team: string | null;
  trigger: string | null;
  at: string;
}

/** The person's last deliveries, newest first. Only where `initialize` says `notification_events`. */
export function planeDeliveries(auth: PlaneAsker): Promise<Delivery[]> {
  return auth.rpc<{ deliveries?: unknown }>("me.notifications.deliveries").then((answer) => (Array.isArray(answer?.deliveries) ? (answer.deliveries as Delivery[]) : []));
}

/** Each delivery state as a list says it. */
export const DELIVERY_STATE_WORDS: Record<DeliveryState, string> = {
  pending: "Being tried",
  delivered: "Told",
  undelivered: "Not told",
  gone: "Gone",
};

/** Where a delivery went, as a list says it: the two built-in instances by what they are, another by its name. */
export function instanceWords(instance: string): string {
  if (instance === "app") return "in the app";
  if (instance === "push") return "in your browser";
  return `on ${ownLabel(instance)}`;
}

/** A channel as a heading says it: the two built in by what they are, a webhook by its name, one of the person's own by the name they gave it. */
export function channelWords(instance: string): string {
  if (instance === "app") return "In the app";
  if (instance === "push") return "In your browser";
  return ownLabel(instance);
}

/** The name a person gave a webhook of their own, from its name on the plane (`<theirs>.<eight hex>`); an administrator's name as it is. */
export function ownLabel(instance: string): string {
  return instance.split(".")[0] ?? instance;
}

/** The deliveries by the channel they went to, each channel's newest first, the channel last told first. */
export function deliveriesByChannel(deliveries: readonly Delivery[]): Array<{ instance: string; deliveries: Delivery[] }> {
  const groups = new Map<string, Delivery[]>();
  for (const d of deliveries) groups.set(d.instance, [...(groups.get(d.instance) ?? []), d]);
  return [...groups].map(([instance, list]) => ({ instance, deliveries: list }));
}

/** Keep one choice on the plane; the whole of them, as it stands after. */
export function setPlaneNotification(auth: PlaneAsker, event: NotifyEvent, kind: NotifyKind, enabled: boolean): Promise<NotifyChoices> {
  return auth.rpc<unknown>("me.notifications.set", { event, kind, enabled }).then(choicesFrom);
}

/**
 * A webhook channel an administrator made (troupe #1346): a chat channel in Teams, Slack or
 * Rocket.Chat, or a relay, which the person may choose to be told on, event by event. Off
 * where they chose nothing, unless the administrator made it on for everybody who has not
 * chosen. `handle` is what the channel's message names them by there.
 */
export interface PlaneWebhook {
  name: string;
  /** `person` for one of the person's own (troupe #1347), which only they choose and see. */
  scope: "organisation" | "team" | "person";
  team: string | null;
  /** `gone` where its URL answered that it no longer exists; nothing is posted to it then. */
  state: "ok" | "gone";
  default_on: boolean;
  handle: string | null;
  /** Each event, told on it or not. */
  events: Record<NotifyEvent, boolean>;
  /** One of the person's own: the name they gave it, its URL's host, its preset or template, and why it is gone. */
  own?: { label: string; host: string | null; preset: string | null; template: string | null; gone_reason: string | null };
}

/** The presets a webhook of the person's own may take, as the plane ships them. */
export const WEBHOOK_PRESETS = ["slack", "teams", "rocketchat", "troupe"] as const;

/** Each preset as a form offers it. */
export const WEBHOOK_PRESET_WORDS: Record<(typeof WEBHOOK_PRESETS)[number], string> = {
  slack: "Slack",
  teams: "Microsoft Teams",
  rocketchat: "Rocket.Chat",
  troupe: "Another system: the plain event",
};

/** Whether a plane's `initialize` capabilities say it has webhook channels a person chooses. */
export function knowsWebhooks(capabilities: Record<string, unknown> | null | undefined): boolean {
  return capabilities?.["notification_webhooks"] === true;
}

/** The webhook channels in what `me.notifications` answered, each with its events as chosen. */
export function webhooksFrom(answer: unknown): PlaneWebhook[] {
  const a = answer as { webhooks?: unknown; events?: unknown } | null;
  if (!Array.isArray(a?.webhooks)) return [];
  const rows = Array.isArray(a?.events) ? (a.events as Array<{ event?: unknown; channels?: Record<string, unknown> | null } | null>) : [];
  return (a.webhooks as Array<Record<string, unknown> | null>).flatMap((w) => {
    if (!w || typeof w["name"] !== "string") return [];
    const name = w["name"];
    const fallback = w["default_on"] === true;
    const events = Object.fromEntries(
      NOTIFY_EVENTS.map((event) => {
        const on = rows.find((r) => r?.event === event)?.channels?.[name];
        return [event, typeof on === "boolean" ? on : fallback];
      }),
    ) as Record<NotifyEvent, boolean>;
    const str = (key: string): string | null => (typeof w[key] === "string" ? (w[key] as string) : null);
    const scope = w["scope"] === "person" ? "person" : w["scope"] === "team" ? "team" : "organisation";
    return [
      {
        name,
        scope,
        team: str("team"),
        state: w["state"] === "gone" ? "gone" : "ok",
        default_on: fallback,
        handle: str("handle"),
        events,
        ...(scope === "person" ? { own: { label: str("label") ?? ownLabel(name), host: str("host"), preset: str("preset"), template: str("template"), gone_reason: str("gone_reason") } } : {}),
      },
    ];
  });
}

/** How many webhooks of their own a person may have, from what `me.notifications` answered; null from a plane without them. */
export function ownMostFrom(answer: unknown): number | null {
  const most = (answer as { own_most?: unknown } | null)?.own_most;
  return typeof most === "number" ? most : null;
}

/** Whether a plane's `initialize` capabilities say a person may add webhooks of their own. */
export function knowsOwnWebhooks(capabilities: Record<string, unknown> | null | undefined): boolean {
  return capabilities?.["notification_own_webhooks"] === true;
}

/** A webhook of the person's own as a form puts it: a new one by the name they give it, or one they have by its name. */
export interface OwnWebhookPut {
  name: string;
  url?: string;
  preset?: string;
  template?: string;
  default_on?: boolean;
}

/** What the plane answered a put: the channels after, the channel's name, whether it was made, and its signing key, answered this once. */
export interface OwnWebhookPutAnswer {
  webhooks: PlaneWebhook[];
  name: string;
  created: boolean;
  secret: string | null;
}

/** Make or change a webhook of the person's own. Only where `initialize` says `notification_own_webhooks`. */
export function putOwnWebhook(auth: PlaneAsker, channel: OwnWebhookPut): Promise<OwnWebhookPutAnswer> {
  return auth.rpc<{ channel?: unknown; created?: unknown; secret?: unknown }>("me.notifications.channel.put", { channel }).then((a) => ({
    webhooks: webhooksFrom(a),
    name: typeof a?.channel === "string" ? a.channel : channel.name,
    created: a?.created === true,
    secret: typeof a?.secret === "string" ? a.secret : null,
  }));
}

/** Remove a webhook of the person's own, with every choice for it; the channels after. */
export function deleteOwnWebhook(auth: PlaneAsker, name: string): Promise<PlaneWebhook[]> {
  return auth.rpc<unknown>("me.notifications.channel.delete", { name }).then(webhooksFrom);
}

/** The webhook channels the person may choose. Only where `initialize` says `notification_webhooks`. */
export function planeWebhooks(auth: PlaneAsker): Promise<PlaneWebhook[]> {
  return auth.rpc<unknown>("me.notifications").then(webhooksFrom);
}

/** Be told of `event` on the webhook channel `instance`, or not; the channels as they stand after. */
export function setPlaneWebhook(auth: PlaneAsker, instance: string, event: NotifyEvent, enabled: boolean): Promise<PlaneWebhook[]> {
  return auth.rpc<unknown>("me.notifications.set", { event, instance, enabled }).then(webhooksFrom);
}

/** What the channel `instance` names the person by; empty clears it. The channels as they stand after. */
export function setPlaneHandle(auth: PlaneAsker, instance: string, handle: string): Promise<PlaneWebhook[]> {
  return auth.rpc<unknown>("me.notifications.handle.set", { instance, handle }).then(webhooksFrom);
}

/** Post the person a sample on the channel `instance` now: whether it was taken, and why not. */
export function testPlaneWebhook(auth: PlaneAsker, instance: string): Promise<{ delivered: boolean; reason: string | null }> {
  return auth.rpc<{ delivered?: unknown; reason?: unknown }>("me.notifications.test", { instance }).then((a) => ({ delivered: a?.delivered === true, reason: typeof a?.reason === "string" ? a.reason : null }));
}
