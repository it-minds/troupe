// Installing the browser build as an app (troupe #1420): what the install card on the
// Notifications page says, which is one of three things or nothing.
//
//   prompt     the browser offered to install it (`beforeinstallprompt`): one button asks it to.
//   steps      iOS Safari, which offers no prompt (`navigator.standalone` is false there and
//              nowhere else): the two steps, Share then Add to Home Screen.
//   installed  the app runs installed (`display-mode: standalone`), or was just installed.
//
// The browser offers once, as a page loads and before any screen asks, so the offer is heard
// from the start (`hearInstall`, called by `main.tsx`) and kept here. Nothing in the desktop
// shell, which installs by its installer.

import { useCallback, useEffect, useState } from "react";
import { shell } from "./shell";

export type InstallState = "prompt" | "steps" | "installed";

interface InstallOffer extends Event {
  prompt(): Promise<unknown>;
  readonly userChoice: Promise<{ outcome: "accepted" | "dismissed" }>;
}

let offer: InstallOffer | null = null;
let installedNow = false;
const listeners = new Set<() => void>();
const changed = (): void => listeners.forEach((l) => l());

/** Hear the browser offer to install the app, and say it was installed. Once, as the app starts. */
export function hearInstall(): void {
  if (shell()) return;
  globalThis.addEventListener?.("beforeinstallprompt", (e: Event) => {
    // The page asks, on the card, rather than the browser's own bar at a moment of its choosing.
    e.preventDefault();
    offer = e as InstallOffer;
    changed();
  });
  globalThis.addEventListener?.("appinstalled", () => {
    offer = null;
    installedNow = true;
    changed();
  });
}

/** Where this browser stands, or null where none of the three applies and the card is not drawn. */
export function installState(): InstallState | null {
  if (shell()) return null;
  if (installedNow || globalThis.matchMedia?.("(display-mode: standalone)").matches) return "installed";
  if (offer) return "prompt";
  if ((globalThis.navigator as (Navigator & { standalone?: boolean }) | undefined)?.standalone === false) return "steps";
  return null;
}

/** A phone, by what the browser says of itself, or else by a finger for a pointer. */
export function onAPhone(): boolean {
  const said = (globalThis.navigator as (Navigator & { userAgentData?: { mobile?: boolean } }) | undefined)?.userAgentData?.mobile;
  if (typeof said === "boolean") return said;
  return globalThis.matchMedia?.("(pointer: coarse)").matches ?? false;
}

/** Ask the browser to install it, as it offered; an offer is good for one ask. What the person answered, or null with no offer. */
async function install(): Promise<"accepted" | "dismissed" | null> {
  const asked = offer;
  if (!asked) return null;
  offer = null;
  await asked.prompt();
  const { outcome } = await asked.userChoice;
  if (outcome === "accepted") installedNow = true;
  changed();
  return outcome;
}

/** The card's state, following the browser's offer and the install. */
export function useInstall(): { state: InstallState | null; install: () => Promise<"accepted" | "dismissed" | null> } {
  const [state, setState] = useState<InstallState | null>(installState);
  useEffect(() => {
    const follow = (): void => setState(installState());
    listeners.add(follow);
    follow();
    return () => void listeners.delete(follow);
  }, []);
  return { state, install: useCallback(install, []) };
}
