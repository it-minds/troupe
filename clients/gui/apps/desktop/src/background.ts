// Running with the window closed (#1317): closing the window hides it in the tray, so what
// this page hears while nobody is looking still becomes a notification, and the app may
// start at login, hidden there.
//
// Keeping running is this computer's setting (`background`, on unless turned off), handed
// to the shell as the app starts and whenever it changes; the shell does the hiding. The
// first time the window is closed and the app keeps running, a notification says where it
// went, once (`background.told`). Starting at login is the system's own entry, read from
// and written to it, never kept here.
//
// A hidden page must not be slowed to silence. The shell turns the window's throttling off
// where the webview allows it (macOS), and while the app keeps running the page holds a
// Web Lock, which Chromium's WebView2 does not freeze or throttle a page for.

import { useEffect, useState } from "react";
import { prefs, shell } from "./shell";

export function keepsRunning(): boolean {
  return prefs.get("background", "on") !== "off";
}

let held: (() => void) | null = null;

/** Hold a Web Lock while the app keeps running, and let it go when it does not. */
function stayAwake(on: boolean): void {
  if (!on) {
    held?.();
    held = null;
    return;
  }
  const locks = (globalThis.navigator as { locks?: LockManager } | undefined)?.locks;
  if (held || !locks) return;
  void locks.request("troupe-keeps-running", () => new Promise<void>((resolve) => (held = resolve))).catch(() => undefined);
}

/** What the notification the first time says. */
export const TOLD = {
  title: "Troupe is still running",
  body: "It keeps telling you what your sessions do. Open it from the tray, or quit it there; Settings turns this off.",
};

/** The app's half: the setting handed to the shell, and the first close said once. */
export function useBackground(): void {
  useEffect(() => {
    const b = shell()?.background;
    if (!b) return;
    const on = keepsRunning();
    void b.keep(on).catch(() => undefined);
    stayAwake(on);
    return b.onKept(() => {
      if (prefs.get("background.told") === "yes") return;
      prefs.set("background.told", "yes");
      void shell()?.notifications?.send(TOLD.title, TOLD.body, "").catch(() => undefined);
    });
  }, []);
}

/** The two settings, for the settings screen; null in a browser, which has neither. */
export function useBackgroundSetting(): {
  keep: boolean;
  setKeep: (on: boolean) => void;
  atLogin: boolean | null;
  setAtLogin: (on: boolean) => void;
} | null {
  const b = shell()?.background ?? null;
  const [keep, setKeepState] = useState(keepsRunning);
  const [atLogin, setAtLoginState] = useState<boolean | null>(null);
  useEffect(() => {
    if (!b) return;
    let live = true;
    void b
      .startsAtLogin()
      .then((on) => live && setAtLoginState(on))
      .catch(() => undefined);
    return () => {
      live = false;
    };
  }, [b]);
  if (!b) return null;
  return {
    keep,
    setKeep: (on) => {
      prefs.set("background", on ? "on" : "off");
      setKeepState(on);
      stayAwake(on);
      void b.keep(on).catch(() => undefined);
    },
    atLogin,
    setAtLogin: (on) => {
      setAtLoginState(on);
      void b
        .setStartsAtLogin(on)
        .then((now) => setAtLoginState(now))
        .catch(() => void b.startsAtLogin().then(setAtLoginState, () => undefined));
    },
  };
}

/** Forget the lock, for tests. */
export function resetBackground(): void {
  stayAwake(false);
}
