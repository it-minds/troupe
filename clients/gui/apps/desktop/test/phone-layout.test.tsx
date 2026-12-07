// The desktop app at phone width (issue #924). Below 720px the rail is not drawn: a top
// bar one line high carries the mark, the screen's name and a menu, the menu carries the
// "waiting for you" count and opens the rail's destinations as a sheet, and in a session
// the backstage and the scratchpad are sheets over the screen, one at a time.
//
// jsdom lays nothing out and answers no media query, so the window's width is what
// `matchMedia` says it is here; the heights are measured in a browser and written in the
// pull request.

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { WebSocket as NodeWebSocket } from "ws";
import { webTokenStore } from "@troupe/client";
import { App } from "../src/App";
import { NARROW_QUERY } from "../src/narrow";
import { FakeDaemon } from "../../../packages/client/test/support/daemon.js";
import { startHarness } from "../../../packages/client/test/support/harness.js";
import type { Harness } from "../../../packages/client/test/support/harness.js";
import { backstageButton, button, cardRow, headSwitch, render, seesButton, sessionCard, startOnTheList, waitFor } from "./support";

Element.prototype.scrollIntoView = function scrollIntoView() {};
globalThis.WebSocket = NodeWebSocket as unknown as typeof WebSocket;

let daemon: FakeDaemon;
let unmount: (() => void) | null = null;

/** A window whose width answers `narrow` to the app's phone query. */
function windowOf(narrow: boolean): void {
  globalThis.matchMedia = ((query: string) => ({
    matches: narrow && query === NARROW_QUERY,
    media: query,
    onchange: null,
    addEventListener: () => undefined,
    removeEventListener: () => undefined,
    addListener: () => undefined,
    removeListener: () => undefined,
    dispatchEvent: () => false,
  })) as unknown as typeof matchMedia;
}

beforeEach(async () => {
  localStorage.clear();
  localStorage.setItem("troupe.pref.localOnly", "yes");
  startOnTheList();
  daemon = new FakeDaemon({ osUser: "ada" });
  await daemon.start();
  location.hash = `#daemon=${daemon.port}:${daemon.token}`;
});

afterEach(async () => {
  unmount?.();
  unmount = null;
  location.hash = "";
  delete (globalThis as { matchMedia?: unknown }).matchMedia;
  await daemon.stop();
});

const sheet = (): HTMLElement | null => document.querySelector(".nav-sheet");
const menu = (): HTMLButtonElement | null => document.querySelector(".top-bar .top-menu");

/** Open the session in `workspace` from the list, once its screen has attached. */
async function openSession(workspace: string): Promise<void> {
  const row = await waitFor(
    () => [...document.querySelectorAll<HTMLButtonElement>("button.row")].find((b) => b.textContent?.includes(workspace)),
    "the session in the list",
  );
  row.click();
  await waitFor(() => daemon.calls.some((c) => c.method === "session.loop.get"), "the screen attached");
}

describe("the desktop app at phone width", () => {
  it("draws a top bar instead of the rail, with the waiting count on its menu, and the rail's list in a sheet", async () => {
    windowOf(true);
    daemon.seed("/home/ada/notes");
    daemon.seed("/home/ada/ledger", { pendingApprovals: 1 });
    unmount = render(<App />).unmount;

    const bar = await waitFor(() => document.querySelector<HTMLElement>(".app.narrow > .top-bar"), "the top bar");
    expect(document.querySelector(".rail")).toBeNull();
    expect(bar.querySelector(".top-title")?.textContent).toBe("Sessions");
    // The one thing a person on a phone must not miss, on the button, in the reserved colour.
    await waitFor(() => menu()?.querySelector(".pill.waiting")?.textContent === "1", "the waiting count on the menu");
    expect(menu()?.getAttribute("aria-label")).toBe("Menu, 1 waiting for you");
    expect(sheet()).toBeNull();

    menu()!.click();
    const opened = await waitFor(sheet, "the sheet");
    expect(opened.getAttribute("role")).toBe("dialog");
    const words = (): string => [...opened.querySelectorAll("nav button")].map((b) => b.textContent?.trim().replace(/\d+$/, "").trim()).join(", ");
    // The rail's own groups and order, Setup's check once the daemon has said it is done,
    // and the same connection rows under them.
    await waitFor(() => words() === "Sessions, Waiting for you, Artifacts, Memory, This computer, Agents, Schedules, Tools and skills, Appearance, Notifications, Setup✓", "the rail's list in the sheet");
    expect([...opened.querySelectorAll(".conn button")].map((b) => b.getAttribute("aria-label"))).toEqual(["This computer: Connected"]);
    // Who you are at its foot, as the rail has it, and the focus on its Close.
    expect(opened.querySelector(".me .name")?.textContent).toBe("This computer");
    expect(document.activeElement?.textContent).toBe("Close");

    // A destination pressed goes there and shuts the sheet.
    button("Appearance", opened.querySelector("nav")!)!.click();
    await waitFor(() => !sheet(), "the sheet shut");
    expect(document.querySelector(".top-bar .top-title")?.textContent).toBe("Appearance");
    expect(document.querySelector(".rail")).toBeNull();

    // Close and Escape shut it too.
    menu()!.click();
    (await seesButton("Close", await waitFor(sheet, "the sheet again"))).click();
    await waitFor(() => !sheet(), "the sheet shut by Close");
    menu()!.click();
    await waitFor(sheet, "the sheet once more");
    document.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
    await waitFor(() => !sheet(), "the sheet shut by Escape");
  });

  it("keeps the rail on a wide window", async () => {
    windowOf(false);
    daemon.seed("/home/ada/notes");
    unmount = render(<App />).unmount;
    await waitFor(() => document.querySelector(".rail nav"), "the rail");
    expect(document.querySelector(".top-bar")).toBeNull();
    expect(document.querySelector(".app")?.classList.contains("narrow")).toBe(false);
  });

  it("opens the backstage and the scratchpad one at a time", async () => {
    windowOf(true);
    const session = daemon.seed("/home/ada/plans");
    unmount = render(<App />).unmount;
    await openSession("/home/ada/plans");
    session.scratch.show(session.log, { name: "plan.md", title: "Plan", content: "# Plan\n" }, "c1");
    await waitFor(() => document.querySelector(".stream .scratch-card"), "the card");

    (await backstageButton()).click();
    await waitFor(() => document.querySelector(".stagearea > .backstage"), "the backstage");
    (await headSwitch("Scratchpad")).click();
    await waitFor(() => document.querySelector(".stagearea > .scratchpad"), "the scratchpad");
    expect(document.querySelector(".backstage")).toBeNull();

    (await backstageButton()).click();
    await waitFor(() => document.querySelector(".stagearea > .backstage"), "the backstage again");
    expect(document.querySelector(".scratchpad")).toBeNull();

    // The card in the transcript opens the scratchpad the same way.
    document.querySelector<HTMLButtonElement>(".stream .scratch-card")!.click();
    await waitFor(() => document.querySelector(".stagearea > .scratchpad"), "the scratchpad from its card");
    expect(document.querySelector(".backstage")).toBeNull();
  });

  it("lets both stand beside the conversation on a wide window", async () => {
    windowOf(false);
    const session = daemon.seed("/home/ada/plans");
    unmount = render(<App />).unmount;
    await openSession("/home/ada/plans");
    session.scratch.show(session.log, { name: "plan.md", title: "Plan", content: "# Plan\n" }, "c1");
    await waitFor(() => document.querySelector(".stream .scratch-card"), "the card");
    (await backstageButton()).click();
    await waitFor(() => document.querySelector(".stagearea > .backstage"), "the backstage");
    (await headSwitch("Scratchpad")).click();
    await waitFor(() => document.querySelector(".stagearea > .scratchpad"), "the scratchpad");
    expect(document.querySelector(".stagearea > .backstage")).not.toBeNull();
  });

  it("keeps the backstage a sheet: shut at first, no grip, no stored width, one deck", async () => {
    // Left open and dragged wide beside the conversation on a wide window.
    localStorage.setItem("troupe.backstage.open", "1");
    localStorage.setItem("troupe.backstage.width", "700");
    windowOf(true);
    daemon.seed("/home/ada/plans");
    unmount = render(<App />).unmount;
    await openSession("/home/ada/plans");
    // At once: the session is drawn, and the backstage would be with it.
    expect(document.querySelector(".backstage")).toBeNull();

    (await backstageButton()).click();
    const backstage = await waitFor(() => document.querySelector<HTMLElement>(".stagearea > .backstage"), "the sheet");
    expect(document.querySelector(".backstage-grip")).toBeNull();
    expect(backstage.classList.contains("dragged")).toBe(false);
    expect(backstage.getAttribute("style")).toBeNull();
    expect(backstage.dataset["decks"]).toBe("one");
    // Shut on a phone, it is still open beside the conversation the next time there.
    button("Close", backstage)!.click();
    await waitFor(() => document.querySelector(".backstage") === null, "the sheet shut");
    expect(localStorage.getItem("troupe.backstage.open")).toBe("1");
    expect(localStorage.getItem("troupe.backstage.width")).toBe("700");
  });
});

// Issue #1474: at 375px the head's controls (the status, Invite, Copy link and ⋯) needed
// more than the line had, the title shrank to nothing and the ⋯ ended partly off the screen.
// jsdom lays nothing out, so this asserts what the markup and the stylesheet decide: the head
// holds back, title, status and ⋯ and not the two share buttons, the title is the element the
// stylesheet gives the width left and an ellipsis, and the two buttons are the first actions
// under the card's Name row, where they work.
describe("a team session's head on a phone", () => {
  let harness: Harness;

  beforeEach(async () => {
    harness = await startHarness();
    harness.plane.people = [{ subject: "bea@example.com", display_name: "Bea", email: "bea@example.com" }];
    harness.plane.seed("alice@example.com", { id: "s-pod-1", title: "Greet the team", visibility: "team" });
    await harness.signIn({ store: webTokenStore() });
    localStorage.setItem("troupe.pref.planeUrl", harness.plane.baseUrl);
    localStorage.setItem("troupe.pref.appearance.chosen.alice@example.com", "yes");
    localStorage.removeItem("troupe.pref.localOnly");
  });

  afterEach(async () => {
    unmount?.();
    unmount = null;
    await harness.stop();
  });

  async function opened(): Promise<void> {
    unmount = render(<App />).unmount;
    (await waitFor(() => [...document.querySelectorAll<HTMLButtonElement>("button.row")].find((b) => b.textContent?.includes("Greet the team")), "the pod session's row")).click();
    await waitFor(() => document.querySelector(".session-head"), "the session");
  }

  const head = (): HTMLElement => document.querySelector<HTMLElement>(".session-head")!;

  it("holds the way back, the title, the status and the backstage button, and not Invite or Copy link", async () => {
    windowOf(true);
    await opened();
    await backstageButton();

    const title = head().querySelector<HTMLElement>("h1.title")!;
    expect(title.textContent).toBe("Greet the team");
    expect(head().querySelector('button[aria-label="Back to all sessions"]')).not.toBeNull();
    expect(head().querySelector(".controls .pill")).not.toBeNull();
    expect(head().querySelector('button[aria-label="Backstage"]')).not.toBeNull();
    expect(head().querySelector('[aria-label="Invite"], .invites')).toBeNull();
    expect(button("Invite", head())).toBeNull();
    expect(button("Copy link", head())).toBeNull();
    // The title is the one the stylesheet lets shrink to an ellipsis and take what is left.
    expect(title.className).toBe("title");
  });

  it("has Invite and Copy link as the first two actions under the card's Name row, and Invite opens its dialog", async () => {
    windowOf(true);
    await opened();
    await sessionCard();
    const name = await cardRow("Name");
    const words = [...name.querySelectorAll(".acts .act .t")].map((t) => t.textContent);
    expect(words).toEqual(["Invite", "Copy link", "Rename"]);

    (await seesButton("Invite", name)).click();
    const dialog = await waitFor(() => document.querySelector<HTMLElement>('[role="dialog"][aria-label="Invite somebody"]'), "the invitation's dialog");
    expect(head().contains(dialog)).toBe(false);
    dialog.querySelector("input")!.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
    await waitFor(() => document.querySelector('[role="dialog"][aria-label="Invite somebody"]') === null, "the dialog shut");
  });

  it("keeps Invite and Copy link in the head beside the conversation", async () => {
    windowOf(false);
    await opened();
    const group = await waitFor(() => head().querySelector<HTMLElement>('[aria-label="Invite"]'), "the head's invitations");
    await seesButton("Invite", group);
    await seesButton("Copy link", group);
    const card = await sessionCard();
    expect([...card.querySelectorAll(".acts .act .t")].map((t) => t.textContent)).not.toContain("Invite");
  });
});
