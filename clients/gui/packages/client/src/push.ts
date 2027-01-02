// Web Push (troupe #1315): a browser told that a trigger's run ended while the app is closed,
// as the watch tells it while the app is open (`trigger.run_ended`, #1312). Off unless the
// plane's administrator turns it on (`web_push`), since every message goes to the push
// service the browser names, a host outside the deployment. The plane says whether it is on
// and the key a browser subscribes with (`me.push`), keeps a browser's subscription
// (`me.push.subscribe`) and forgets it (`me.push.unsubscribe`); its `initialize` says
// `web_push` where it has the three. What a notification says is `runEndedWords`, the same
// words in the open app and in the service worker that shows a push.

import { planeCapabilities } from "./lifespan.js";
import type { PlaneAsker } from "./lifespan.js";
import type { RunEnded } from "./remote.js";
import { countWords } from "./words.js";

/** What `me.push` answers: whether the plane sends Web Push, and its key, null while it does not. */
export interface PushAbout {
  enabled: boolean;
  /** The plane's VAPID public key, base64url: what a browser subscribes with. */
  public_key: string | null;
  /** The person's browsers that take it (troupe #1347), from a plane whose `initialize` says `push_devices`. */
  devices?: PushDevice[];
}

/** One of the person's browsers that takes Web Push: what they called it, and its push service's host, never its address. */
export interface PushDevice {
  id: string;
  name: string | null;
  /** The push service's host: Google's for Chrome, Mozilla's for Firefox, Apple's for Safari. */
  service: string;
  added_at: string;
}

/** Whether a plane's `initialize` capabilities say it lists, names and removes a person's browsers by id. */
export function knowsPushDevices(capabilities: Record<string, unknown>): boolean {
  return capabilities["push_devices"] === true;
}

/** A browser as a list says it: its name, else its push service. */
export function deviceWords(d: PushDevice): string {
  if (d.name) return d.name;
  const host = serviceHost(d.service);
  const under = (domain: string): boolean => host === domain || host.endsWith(`.${domain}`);
  if (under("googleapis.com")) return "A Chrome or Edge browser";
  if (under("mozilla.com")) return "A Firefox browser";
  if (under("apple.com")) return "A Safari browser";
  return `A browser told through ${d.service}`;
}

/** The host a push service names, read as an address's host; empty for one that is not a host. */
function serviceHost(service: string): string {
  try {
    return new URL(service.includes("://") ? service : `https://${service}`).hostname;
  } catch {
    return "";
  }
}

/** A browser's subscription, as `PushSubscription.toJSON()` gives it and `me.push.subscribe` takes it. */
export interface PushSubscriptionWire {
  endpoint: string;
  keys: { p256dh: string; auth: string };
}

/** Whether a plane's `initialize` capabilities say it has `me.push` and the rest. */
export function knowsWebPush(capabilities: Record<string, unknown>): boolean {
  return capabilities["web_push"] === true;
}

/** Whether the plane has the methods, from its `initialize`, asked once a sign-in. */
export function planeKnowsWebPush(auth: PlaneAsker): Promise<boolean> {
  return planeCapabilities(auth).then(knowsWebPush);
}

/** A base64url key as the bytes `PushManager.subscribe` takes as `applicationServerKey`. */
export function applicationServerKey(key: string): Uint8Array<ArrayBuffer> {
  const b64 = key.replace(/-/g, "+").replace(/_/g, "/").padEnd(Math.ceil(key.length / 4) * 4, "=");
  const raw = atob(b64);
  const bytes = new Uint8Array(new ArrayBuffer(raw.length));
  for (let i = 0; i < raw.length; i++) bytes[i] = raw.charCodeAt(i);
  return bytes;
}

/**
 * What a notification says of a trigger's run that ended: titled with the trigger and its
 * team, since the run's session has no title anyone gave it, and done or failed and why.
 */
export function runEndedWords(e: RunEnded): { title: string; body: string } {
  const title = e.team ? `${e.trigger} in ${e.team}` : e.trigger;
  if (e.state === "failed") {
    const why = e.failed_reason || e.done_reason;
    return { title, body: `The run failed${why ? `: ${why}` : ""}` };
  }
  const failed = e.problems ? `, with ${countWords(e.problems, "failed call")}` : "";
  return { title, body: `The run is done${failed}${e.pull_request ? `, and opened ${e.pull_request}` : ""}` };
}
