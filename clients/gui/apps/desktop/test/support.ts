
// What the app's tests need that a browser would have and the console's do not: a record
// of every request the page makes, and the app's own ways about its screens. The page
// helpers both apps' tests drive their page with (render, wait, find a button, type) are
// `@troupe/test-support`'s, re-exported here.

import { createElement } from "react";
import { button, enabled, render, type, waitFor } from "@troupe/test-support";
import { App } from "../src/App";
import type { FakeDaemon } from "../../../packages/client/test/support/daemon.js";

export * from "@troupe/test-support";

export interface Sent {
  via: "fetch" | "websocket" | "xhr" | "beacon" | "eventsource";
  url: string;
}

export interface Recorder {
  readonly requests: Sent[];
  clear(): void;
  restore(): void;
}

/**
 * Record every way a page can reach the network, before the app is rendered.
 *
 * `refuse` makes a `fetch` fail the way a plane that is down fails in a browser — a
 * bare `TypeError`, before any response — and it is still recorded, because an attempt
 * is a request whether or not it arrived.
 */
export function recordNetwork(opts: { refuse?: (url: string) => boolean } = {}): Recorder {
  const requests: Sent[] = [];
  const g = globalThis as unknown as Record<string, unknown>;
  const undo: Array<() => void> = [];

  const swap = (key: string, value: unknown): void => {
    const before = g[key];
    g[key] = value;
    undo.push(() => {
      g[key] = before;
    });
  };

  const fetch = globalThis.fetch;
  swap("fetch", (input: RequestInfo | URL, init?: RequestInit) => {
    const url = input instanceof Request ? input.url : String(input);
    requests.push({ via: "fetch", url });
    if (opts.refuse?.(url)) return Promise.reject(new TypeError("fetch failed"));
    return fetch(input, init);
  });

  // A proxy rather than a subclass, so whichever WebSocket the environment has — jsdom's
  // or Node's — keeps its own constructor checks and static constants.
  const socketLike = (key: "WebSocket" | "EventSource", via: Sent["via"]): void => {
    const Original = g[key] as (new (...args: unknown[]) => object) | undefined;
    if (!Original) return;
    swap(
      key,
      new Proxy(Original, {
        construct(target, args: unknown[]) {
          requests.push({ via, url: String(args[0]) });
          return Reflect.construct(target, args) as object;
        },
      }),
    );
  };
  socketLike("WebSocket", "websocket");
  socketLike("EventSource", "eventsource");

  const XHR = g["XMLHttpRequest"] as { prototype: { open: (...args: unknown[]) => void } } | undefined;
  if (XHR) {
    const open = XHR.prototype.open;
    XHR.prototype.open = function (this: unknown, ...args: unknown[]) {
      requests.push({ via: "xhr", url: String(args[1]) });
      return open.apply(this, args);
    };
    undo.push(() => {
      XHR.prototype.open = open;
    });
  }

  const nav = g["navigator"] as { sendBeacon?: (url: string, data?: unknown) => boolean } | undefined;
  if (nav && typeof nav.sendBeacon === "function") {
    const beacon = nav.sendBeacon.bind(nav);
    nav.sendBeacon = (url, data) => {
      requests.push({ via: "beacon", url: String(url) });
      return beacon(url, data);
    };
    undo.push(() => {
      nav.sendBeacon = beacon;
    });
  }

  return {
    requests,
    clear: () => void requests.splice(0),
    restore: () => {
      for (const u of undo.reverse()) u();
    },
  };
}

/**
 * Anything the rendered page would load by itself: an image, a frame, a script or a
 * stylesheet at an address. jsdom does not fetch these, so a recorder would never see
 * one; the markup is where they would show.
 */
export function externalResources(): string[] {
  const loaders = "img[src], iframe[src], script[src], link[href], source[src], video[src], audio[src], object[data], embed[src]";
  return [...document.querySelectorAll(loaders)]
    .map((el) => el.getAttribute("src") ?? el.getAttribute("href") ?? el.getAttribute("data") ?? "")
    .filter((url) => /^(https?:)?\/\//i.test(url));
}

/** The head's ⋯, which opens and shuts the backstage, once the session is drawn. */
export function backstageButton(): Promise<HTMLButtonElement> {
  return waitFor(() => document.querySelector<HTMLButtonElement>('.session-head button[aria-label="Backstage"]'), "the head's ⋯");
}

/**
 * The session's backstage, shown as a person shows it (it starts hidden): the head's ⋯,
 * once the session is drawn.
 */
export async function showBackstage(): Promise<HTMLElement> {
  const shown = document.querySelector<HTMLElement>(".backstage");
  if (shown) return shown;
  (await backstageButton()).click();
  return waitFor(() => document.querySelector<HTMLElement>(".backstage"), "the backstage");
}

/**
 * The backstage's session card with its details open, as a person opens it: the head's ⋯,
 * then "Details" (at once where the two decks stand side by side and the card is open).
 */
export async function sessionCard(): Promise<HTMLElement> {
  const backstage = await showBackstage();
  const card = await waitFor(() => backstage.querySelector<HTMLElement>('section[aria-label="This session"]'), "the session card");
  const more = card.querySelector<HTMLButtonElement>("button.card-more");
  if (more?.getAttribute("aria-expanded") === "false") more.click();
  await waitFor(() => card.querySelector("dl.pairs"), "the session's details");
  return card;
}

/**
 * The backstage's Shared with tab, open, as a person opens it: the head's ⋯, then the tab.
 * Its section, once it is drawn.
 */
export async function sharedWithPane(): Promise<HTMLElement> {
  const backstage = await showBackstage();
  const tab = await waitFor(() => button("Shared with", backstage.querySelector(".tabs") ?? backstage), "the Shared with tab");
  if (tab.getAttribute("aria-selected") !== "true") tab.click();
  return waitFor(() => backstage.querySelector<HTMLElement>("section.shared-with"), "the Shared with pane");
}

/** One of the reader's switches in the session's head ("Every turn's working open", "Scratchpad"), once it is drawn. */
export function headSwitch(label: string): Promise<HTMLButtonElement> {
  return waitFor(() => document.querySelector<HTMLButtonElement>(`.session-head button.head-switch[aria-label="${label}"]`), `the head's ${label}`);
}

/** The card's row for the fact `term` ("Name", "In the list"), once the card is open. */
export async function cardRow(term: string): Promise<HTMLElement> {
  const card = await sessionCard();
  return waitFor(() => [...card.querySelectorAll<HTMLElement>(".pair")].find((p) => p.querySelector("dt")?.textContent === term), `the card's ${term}`);
}

/**
 * Start where a person who chose the list starts, rather than on the launcher (Decision
 * 709). For the suites about the list and what opens from it; `launcher.test.tsx` is the
 * one about the first screen. Call it after `localStorage.clear()`.
 */
export function startOnTheList(): void {
  localStorage.setItem("troupe.pref.start", "sessions");
}

/** The gallery's card whose title includes `title`, once it is drawn. */
export function artifactCard(title: string): Promise<HTMLElement> {
  return waitFor(() => [...document.querySelectorAll<HTMLElement>(".repertoire .card")].find((c) => c.querySelector(".title")?.textContent?.includes(title)), `the card ${title}`);
}

/** The artifact Info dialog that is open, if one is. */
export function infoDialog(): HTMLElement | null {
  return document.querySelector<HTMLElement>("dialog.artifact-info[open]");
}

/** An artifact's Info, opened as a person opens it: the Info button over its card's picture. */
export async function artifactInfo(title: string): Promise<HTMLElement> {
  const card = await artifactCard(title);
  (await waitFor(() => card.querySelector<HTMLButtonElement>("button.card-info"), `the Info of ${title}`)).click();
  return waitFor(() => (infoDialog()?.querySelector("h2")?.textContent === title ? infoDialog() : null), `the Info of ${title}`);
}

/** One of the Info dialog's tabs chosen, and its panel once it shows. */
export async function infoTab(dialog: HTMLElement, name: "Overview" | "Access" | "Versions" | "Comments"): Promise<HTMLElement> {
  const tab = await waitFor(() => [...dialog.querySelectorAll<HTMLButtonElement>('[role="tab"]')].find((t) => t.textContent?.startsWith(name)), `the ${name} tab`);
  tab.click();
  return waitFor(() => {
    const panel = dialog.querySelector<HTMLElement>(`[id="${tab.getAttribute("aria-controls") ?? ""}"]`);
    return panel && !panel.hidden ? panel : null;
  }, `the ${name} panel`);
}

/** A navigation entry in the rail, which carries counts after its name. */
export function nav(label: string): HTMLButtonElement | null {
  return button(label, document.querySelector(".rail nav") ?? document);
}

/**
 * On the new-session screen, put the session on this computer, in `workspace`, as a person
 * does: the sentence's where chip, "On this computer" once it is on, the folder typed.
 */
export async function hereIn(start: HTMLElement, workspace: string): Promise<void> {
  const chip = await waitFor(() => start.querySelector<HTMLButtonElement>('button.ns-chip[aria-label^="Where it runs"]'), "the where chip");
  if (!chip.textContent?.includes("on this computer")) {
    chip.click();
    (await waitFor(() => enabled(button("On this computer", start)), "On this computer, on")).click();
  }
  type(await waitFor(() => start.querySelector<HTMLInputElement>('input[aria-label="Which directory"]'), "the folder"), workspace);
}

/** The new-session screen's start button, once it may be pressed. */
export function startButton(start: HTMLElement): Promise<HTMLButtonElement> {
  return waitFor(() => enabled(start.querySelector<HTMLButtonElement>("button.ns-start")), "the start button, on");
}

/**
 * Open a session on this computer as a person does: the app drawn, the session's row in
 * the list pressed, and the screen attached (it has read the session's loop). `open`
 * answers the composer; `close` takes the page down again, for the suite's `afterEach`.
 */
export function sessionOpener(daemon: () => FakeDaemon): { open(workspace: string): Promise<HTMLTextAreaElement>; close(): void } {
  let unmount: (() => void) | null = null;
  return {
    async open(workspace) {
      unmount = render(createElement(App)).unmount;
      const row = await waitFor(() => [...document.querySelectorAll<HTMLButtonElement>("button.row")].find((b) => b.textContent?.includes(workspace)), "the session in the list");
      row.click();
      const composer = await waitFor(() => document.querySelector<HTMLTextAreaElement>('textarea[aria-label="Message"]'), "the session");
      await waitFor(() => daemon().calls.some((c) => c.method === "session.loop.get"), "the screen attached");
      return composer;
    },
    close() {
      unmount?.();
      unmount = null;
    },
  };
}
