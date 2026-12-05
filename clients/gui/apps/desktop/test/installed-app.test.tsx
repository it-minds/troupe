// The browser build installed as an app (troupe #1420): the install card on Notifications in
// its three states and nowhere else, the worker registered on the first load, the count on
// the app's icon, and the title bar in the chosen theme.

import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { JSX } from "react";
import { useState } from "react";
import { applyAppearance } from "../src/theme";
import { useWaitingBadge } from "../src/badge";
import { registerWorker } from "../src/push";
import { button, render, sees, waitFor } from "./support";

let unmount: (() => void) | null = null;
const media = new Map<string, boolean>();
const nav = navigator as unknown as Record<string, unknown>;
const added: string[] = [];

/** Say what a browser says of itself: a property on `navigator`, taken back after the test. */
function navigatorSays(name: string, value: unknown): void {
  Object.defineProperty(navigator, name, { configurable: true, value });
  added.push(name);
}

beforeEach(() => {
  media.clear();
  globalThis.matchMedia = ((query: string) => ({
    matches: media.get(query) ?? false,
    media: query,
    addEventListener: () => undefined,
    removeEventListener: () => undefined,
  })) as unknown as typeof matchMedia;
});

afterEach(() => {
  unmount?.();
  unmount = null;
  for (const name of added.splice(0)) delete nav[name];
  delete window.troupe;
  vi.resetModules();
});

/** The card as the page draws it, from a fresh start of the app: the offer is heard as it starts. */
async function card(): Promise<void> {
  const { hearInstall } = await import("../src/install");
  const { InstallCard } = await import("../src/views/Install");
  hearInstall();
  unmount = render(<InstallCard />).unmount;
}

const section = (): HTMLElement | null => document.querySelector<HTMLElement>("section.install");

/**
 * What a browser that offers to install the app fires as the page loads. The page takes the
 * offer (prevents the browser's own bar) wherever it hears it; in the desktop shell nothing
 * listens, so `heard: false` makes no claim there. A listener left on `window` by an earlier
 * test in this file is not removed by `vi.resetModules`, so the shell case must not depend
 * on one being absent either.
 */
function offer(outcome: "accepted" | "dismissed", { heard = true } = {}): { prompted: () => boolean } {
  let prompted = false;
  const e = new Event("beforeinstallprompt", { cancelable: true }) as Event & { prompt: () => Promise<void>; userChoice: Promise<{ outcome: string }> };
  e.prompt = async () => void (prompted = true);
  e.userChoice = Promise.resolve({ outcome });
  window.dispatchEvent(e);
  if (heard) expect(e.defaultPrevented).toBe(true);
  return { prompted: () => prompted };
}

describe("the install card", () => {
  it("offers Install Troupe where the browser offers to install it, and says it is installed once it is", async () => {
    await card();
    expect(section()).toBeNull();
    const asked = offer("accepted");
    const install = await waitFor(() => button("Install Troupe"), "the install button");
    await sees("The app on this computer");
    install.click();
    await sees("Installed on this device.");
    expect(asked.prompted()).toBe(true);
    expect(button("Install Troupe")).toBeNull();
  });

  it("says what happened when the person turns the browser's offer down", async () => {
    await card();
    offer("dismissed");
    (await waitFor(() => button("Install Troupe"), "the install button")).click();
    await sees("Not installed. The browser's menu installs it too, whenever you like.");
  });

  it("gives iOS Safari's two steps on a phone, which offers no prompt", async () => {
    navigatorSays("standalone", false);
    media.set("(pointer: coarse)", true);
    await card();
    await sees("The app on this phone");
    await sees("Two steps in Safari: tap Share, then Add to Home Screen.");
    expect(button("Install Troupe")).toBeNull();
  });

  it("says only that it is installed in the installed app", async () => {
    media.set("(display-mode: standalone)", true);
    navigatorSays("userAgentData", { mobile: true });
    await card();
    await sees("Installed on this device.");
    expect(section()!.textContent).toBe("The app on this phoneInstalled on this device.");
  });

  it("is not drawn in the desktop shell, nor where the browser neither offers nor is iOS", async () => {
    window.troupe = { name: "Test shell", version: "0" };
    media.set("(display-mode: standalone)", true);
    await card();
    offer("accepted", { heard: false });
    await new Promise((r) => setTimeout(r, 20));
    expect(section()).toBeNull();
    unmount?.();
    delete window.troupe;
    media.clear();
    vi.resetModules();
    await card();
    expect(section()).toBeNull();
  });
});

describe("the worker", () => {
  it("is registered on the first load at the app's base, over a secure origin and not in the shell", () => {
    const register = vi.fn(async () => ({}));
    navigatorSays("serviceWorker", { register });
    const secure = Object.getOwnPropertyDescriptor(globalThis, "isSecureContext");
    try {
      Object.defineProperty(globalThis, "isSecureContext", { configurable: true, value: false });
      registerWorker();
      expect(register).not.toHaveBeenCalled();
      Object.defineProperty(globalThis, "isSecureContext", { configurable: true, value: true });
      window.troupe = { name: "Test shell", version: "0" };
      registerWorker();
      expect(register).not.toHaveBeenCalled();
      delete window.troupe;
      registerWorker();
      expect(register).toHaveBeenCalledWith(`${import.meta.env.BASE_URL}sw.js`);
    } finally {
      if (secure) Object.defineProperty(globalThis, "isSecureContext", secure);
      else delete (globalThis as Record<string, unknown>)["isSecureContext"];
    }
  });
});

describe("the count on the app's icon", () => {
  function Counted(): JSX.Element {
    const [count, setCount] = useState(2);
    useWaitingBadge(count);
    return (
      <>
        <button onClick={() => setCount(3)}>More</button>
        <button onClick={() => setCount(0)}>None</button>
      </>
    );
  }

  it("follows the sessions waiting, and is cleared at none", async () => {
    const badge: Array<number | "cleared"> = [];
    navigatorSays("setAppBadge", async (n: number) => void badge.push(n));
    navigatorSays("clearAppBadge", async () => void badge.push("cleared"));
    unmount = render(<Counted />).unmount;
    await waitFor(() => badge.length === 1, "the first count");
    button("More")!.click();
    await waitFor(() => badge.length === 2, "the next count");
    button("None")!.click();
    await waitFor(() => badge.length === 3, "the count cleared");
    expect(badge).toEqual([2, 3, "cleared"]);
  });

  it("is left alone in the desktop shell and where the browser badges nothing", async () => {
    window.troupe = { name: "Test shell", version: "0" };
    const badge: number[] = [];
    navigatorSays("setAppBadge", async (n: number) => void badge.push(n));
    navigatorSays("clearAppBadge", async () => undefined);
    unmount = render(<Counted />).unmount;
    await new Promise((r) => setTimeout(r, 20));
    expect(badge).toEqual([]);
    await sees("More");
  });
});

describe("the title bar", () => {
  it("takes the chosen theme's top surface, at the start and on a change", () => {
    const style = document.createElement("style");
    style.textContent = '[data-theme="signal"] { --bg-panel: #16191E; } [data-theme="signal"][data-mode="light"] { --bg-panel: #FBFCFD; }';
    document.head.appendChild(style);
    const meta = document.createElement("meta");
    meta.name = "theme-color";
    meta.content = "#0B0D10";
    document.head.appendChild(meta);
    try {
      applyAppearance("signal", "dark");
      expect(meta.content).toBe("#16191E");
      applyAppearance("signal", "light");
      expect(meta.content).toBe("#FBFCFD");
    } finally {
      style.remove();
      meta.remove();
    }
  });
});
