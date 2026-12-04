// Web Push in this browser (troupe #1315): a phone or a computer that installed the app's
// browser build is told a trigger's run ended while the app is closed. The browser's half:
// the service worker (`public/sw.js`, which shows the push and opens the run's session when
// it is tapped), and the subscription the plane keeps, which only the person turns on. The
// worker itself is registered on the first load (`registerWorker`, troupe #1420), since it
// also starts the installed app with no network. The desktop shell has its own
// notifications and no service worker, so it offers none of this.

import { applicationServerKey } from "@troupe/client";
import type { PushSubscriptionWire } from "@troupe/client";
import { shell } from "./shell";

/** Where this browser stands: push here, or not yet, or the browser's settings refuse it, or it cannot. */
export type PushState = "on" | "off" | "denied" | "unsupported";

export interface BrowserPush {
  state(): Promise<PushState>;
  /** Ask for permission, register the worker and subscribe with the plane's key; the subscription for the plane to keep. */
  subscribe(publicKey: string): Promise<PushSubscriptionWire | "denied">;
  /** Unsubscribe this browser; the endpoint it had, for the plane to forget, or null for none. */
  unsubscribe(): Promise<string | null>;
}

/** The worker beside the bundle, wherever the bundle is served from (`TROUPE_GUI_BASE`). */
function workerUrl(): string {
  return `${import.meta.env.BASE_URL}sw.js`;
}

/**
 * Register the worker as the app loads, in a browser over a secure origin: the one push uses
 * (`getRegistration(workerUrl())`), at the app's base. Nothing where there is no worker to
 * have, in a desktop shell or over plain HTTP; a registration the browser refuses leaves the
 * app as it was, with no shell to start offline from.
 */
export function registerWorker(): void {
  const nav = globalThis.navigator as Navigator | undefined;
  if (shell() || !nav?.serviceWorker || globalThis.isSecureContext !== true) return;
  nav.serviceWorker.register(workerUrl()).catch(() => undefined);
}

/** This browser's push, or null where there is none: no service worker, no push manager, or a desktop shell. */
export function browserPush(): BrowserPush | null {
  const nav = globalThis.navigator as Navigator | undefined;
  if (shell() || !nav?.serviceWorker || !("PushManager" in globalThis) || !("Notification" in globalThis)) return null;
  const workers = nav.serviceWorker;
  const existing = async (): Promise<PushSubscription | null> => {
    const registration = await workers.getRegistration(workerUrl());
    return (await registration?.pushManager.getSubscription()) ?? null;
  };
  return {
    state: async () => {
      if (Notification.permission === "denied") return "denied";
      return (await existing()) ? "on" : "off";
    },
    subscribe: async (publicKey) => {
      const permission = await Notification.requestPermission();
      if (permission !== "granted") return "denied";
      await workers.register(workerUrl());
      const registration = await workers.ready;
      const subscription = await registration.pushManager.subscribe({ userVisibleOnly: true, applicationServerKey: applicationServerKey(publicKey) });
      const wire = subscription.toJSON() as { endpoint?: string; keys?: { p256dh?: string; auth?: string } };
      return { endpoint: wire.endpoint ?? subscription.endpoint, keys: { p256dh: wire.keys?.p256dh ?? "", auth: wire.keys?.auth ?? "" } };
    },
    unsubscribe: async () => {
      const subscription = await existing();
      if (!subscription) return null;
      await subscription.unsubscribe();
      return subscription.endpoint;
    },
  };
}
