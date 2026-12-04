// The count on the installed app's icon (troupe #1420): how many sessions wait for the
// person, the number the rail's "Waiting for you" says. Set by the open app from its list,
// cleared at none and when the person signs out. The service worker sets it too, from the
// notifications it shows, while no window of the app is open (`public/sw.js`); the open
// app's number wins as it runs. Nothing where the browser badges no icon, and nothing in the
// desktop shell, whose icon is the operating system's.

import { useEffect } from "react";
import { shell } from "./shell";

interface Badging {
  setAppBadge(count?: number): Promise<void>;
  clearAppBadge(): Promise<void>;
}

function badging(): Badging | null {
  const nav = globalThis.navigator as (Navigator & Partial<Badging>) | undefined;
  if (shell() || typeof nav?.setAppBadge !== "function" || typeof nav.clearAppBadge !== "function") return null;
  return nav as Badging;
}

/** Put `count` on the app's icon, or clear it at none. */
export function showWaiting(count: number): void {
  const b = badging();
  if (!b) return;
  // A browser that refuses (not installed, or the permission it ties to notifications) keeps no badge.
  void (count > 0 ? b.setAppBadge(count) : b.clearAppBadge()).catch(() => undefined);
}

/** The icon follows `count` while the app runs. */
export function useWaitingBadge(count: number): void {
  useEffect(() => showWaiting(count), [count]);
}
