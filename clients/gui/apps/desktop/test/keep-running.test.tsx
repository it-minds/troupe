// Closing the window keeps the app running in the tray (#1317): the setting is handed to
// the shell as the app starts and when it changes, the first close is said once, and
// starting at login is the system's entry, read and written through the shell.

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import type { JSX } from "react";
import { resetBackground, TOLD, useBackground } from "../src/background";
import type { ShellBackground } from "../src/shell";
import { AppearanceSettings } from "../src/views/Appearance";
import { DEFAULT_MODE, DEFAULT_THEME } from "../src/theme";
import { render, sleep, waitFor } from "./support";

let kept: Array<() => void> = [];
let keeps: boolean[] = [];
let atLogin = false;
let sent: Array<{ title: string; body: string; sessionId: string }> = [];
let unmount: (() => void) | null = null;

const background: ShellBackground = {
  keep: async (on) => void keeps.push(on),
  onKept(listener) {
    kept.push(listener);
    return () => void (kept = kept.filter((l) => l !== listener));
  },
  startsAtLogin: async () => atLogin,
  setStartsAtLogin: async (on) => (atLogin = on),
};

beforeEach(() => {
  localStorage.clear();
  kept = [];
  keeps = [];
  atLogin = false;
  sent = [];
  window.troupe = {
    name: "tauri",
    version: "0.0.0",
    background,
    notifications: {
      permission: async () => "granted",
      request: async () => "granted",
      send: async (title, body, sessionId) => void sent.push({ title, body, sessionId }),
    },
  };
});

afterEach(() => {
  unmount?.();
  unmount = null;
  resetBackground();
  delete window.troupe;
});

function Host(): JSX.Element {
  useBackground();
  return <p>app</p>;
}

const settings = (): JSX.Element => (
  <AppearanceSettings theme={DEFAULT_THEME} mode={DEFAULT_MODE} resolved="dark" setTheme={() => undefined} setMode={() => undefined} />
);

describe("closing the window", () => {
  it("keeps the app running unless turned off, and says so the first time only", async () => {
    unmount = render(<Host />).unmount;
    await waitFor(() => kept.length === 1, "the app listening for the window's close");
    expect(keeps).toEqual([true]);

    kept[0]!();
    kept[0]!();
    await sleep(20);
    expect(sent).toEqual([{ ...TOLD, sessionId: "" }]);
  });

  it("is handed to the shell as off where the person turned it off", async () => {
    localStorage.setItem("troupe.pref.background", "off");
    unmount = render(<Host />).unmount;
    await waitFor(() => keeps.length === 1, "the setting handed over");
    expect(keeps).toEqual([false]);
  });
});

describe("the settings", () => {
  it("turn keeping running off and on, and start at login on, through the shell", async () => {
    unmount = render(settings()).unmount;
    const quit = await waitFor(() => [...document.querySelectorAll<HTMLButtonElement>("section.background button")][1], "the close setting");
    expect(quit.textContent).toMatch(/^Quit/);
    quit.click();
    expect(localStorage.getItem("troupe.pref.background")).toBe("off");
    expect(keeps.at(-1)).toBe(false);

    const start = await waitFor(() => {
      const b = [...document.querySelectorAll<HTMLButtonElement>("section.login button")][0];
      return b && !b.disabled ? b : null;
    }, "the login setting, read from the system");
    expect(start.getAttribute("aria-pressed")).toBe("false");
    start.click();
    await waitFor(() => atLogin && start.getAttribute("aria-pressed") === "true", "start at login on");
  });

  it("are not shown in a browser, which has neither", async () => {
    delete window.troupe;
    unmount = render(settings()).unmount;
    await sleep(20);
    expect(document.querySelector("section.background")).toBeNull();
    expect(document.querySelector("section.login")).toBeNull();
  });
});
