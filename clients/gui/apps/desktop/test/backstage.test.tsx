// The session's backstage (troupe #1286): the head's ⋯ opens and shuts it, and it stays as
// the person left it; its session card says the session in one line, with the fold and the
// scratchpad as switches, and opens in place into the session's facts, each with the
// actions that change it; its left edge is dragged from 380px to half the stage and kept;
// dragged wide enough, the card and the panes stand side by side. The phone's sheet is
// `phone-layout.test.tsx`'s. The app rendered, the fake daemon on a real socket.
//
// jsdom lays nothing out, so the stage's width is what its box says here.

import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { WebSocket as NodeWebSocket } from "ws";
import { FakeDaemon } from "../../../packages/client/test/support/daemon.js";
import { backstageButton, button, cardRow, seesButton, sessionCard, sessionOpener, showBackstage, startOnTheList, waitFor } from "./support";

Element.prototype.scrollIntoView = function scrollIntoView() {};
globalThis.WebSocket = NodeWebSocket as unknown as typeof WebSocket;

const WORKSPACE = "/home/ada/notes";
/** The stage beside the rail on a window 1440 wide. */
const STAGE = 1200;

let daemon: FakeDaemon;
const page = sessionOpener(() => daemon);

beforeEach(async () => {
  localStorage.clear();
  localStorage.setItem("troupe.pref.localOnly", "yes");
  startOnTheList();
  daemon = new FakeDaemon({ osUser: "ada" });
  await daemon.start();
  location.hash = `#daemon=${daemon.port}:${daemon.token}`;
  // The stage as wide as a laptop's beside the rail.
  const box = Element.prototype.getBoundingClientRect;
  vi.spyOn(Element.prototype, "getBoundingClientRect").mockImplementation(function (this: Element) {
    return this.classList.contains("stagearea") ? DOMRect.fromRect({ x: 0, y: 0, width: STAGE, height: 800 }) : box.call(this);
  });
});

afterEach(async () => {
  page.close();
  vi.restoreAllMocks();
  location.hash = "";
  await daemon.stop();
});

const grip = (): HTMLElement | null => document.querySelector<HTMLElement>('.backstage-grip[role="separator"]');
const aside = (): HTMLElement | null => document.querySelector<HTMLElement>(".stagearea > .backstage");
const press = (el: HTMLElement, key: string): void => void el.dispatchEvent(new KeyboardEvent("keydown", { key, bubbles: true, cancelable: true }));

describe("the head's ⋯", () => {
  it("opens and shuts the backstage, and the next session opens it as it was left", async () => {
    daemon.seed(WORKSPACE);
    await page.open(WORKSPACE);
    expect(aside()).toBeNull();
    (await backstageButton()).click();
    await waitFor(aside, "the backstage");
    expect(localStorage.getItem("troupe.backstage.open")).toBe("1");

    // Opened again, as the person left it.
    page.close();
    await page.open(WORKSPACE);
    await waitFor(aside, "the backstage, open from the start");
    expect((await backstageButton()).getAttribute("aria-pressed")).toBe("true");

    // Shut, and shut the next time.
    (await backstageButton()).click();
    await waitFor(() => aside() === null, "the backstage shut");
    expect(localStorage.getItem("troupe.backstage.open")).toBeNull();
    page.close();
    await page.open(WORKSPACE);
    await waitFor(() => document.querySelector(".session-head"), "the session");
    expect(aside()).toBeNull();
  });
});

describe("the session card", () => {
  it("says the session in a line, then opens into each fact with the actions that change it", async () => {
    const session = daemon.seed(WORKSPACE);
    session.pinned = true;
    await page.open(WORKSPACE);
    const backstage = await showBackstage();
    const card = backstage.querySelector<HTMLElement>('section[aria-label="This session"]')!;
    // At once: the card is drawn with the backstage.
    expect(card.querySelector(".card-name")?.textContent).toBe("This session");
    await waitFor(() => card.querySelector(".card-line")?.textContent?.includes("kept at the top") || null, "the card's line");
    // Shut, the facts are not drawn; the switches are.
    expect(card.querySelector("dl.pairs")).toBeNull();
    await seesButton("Every turn's working open", card);

    const more = await waitFor(() => card.querySelector<HTMLButtonElement>("button.card-more"), "Details");
    expect(more.getAttribute("aria-expanded")).toBe("false");
    more.click();
    await waitFor(() => card.querySelector("dl.pairs"), "the facts");
    const actions = card.querySelectorAll("dl.pairs button.act").length;
    expect(actions).toBeGreaterThan(0);
    // It counted them while shut.
    more.click();
    await waitFor(() => more.textContent === `Details and ${actions} actions`, "the count of actions");
    more.click();
    await waitFor(() => more.textContent === "Fewer details", "the card open");

    const terms = [...card.querySelectorAll("dl.pairs dt")].map((t) => t.textContent);
    // In the card's order; Opens, You and Invited are a pod's or a shared session's.
    expect(terms.filter((t) => ["Name", "Owner", "Lasts", "In the list", "Archived", "Agent", "Cost so far", "Started", "Session"].includes(t ?? ""))).toEqual([
      "Name",
      "Owner",
      "Lasts",
      "In the list",
      "Archived",
      "Agent",
      "Cost so far",
      "Started",
      "Session",
    ]);
    const kept = await cardRow("In the list");
    expect(kept.querySelector("dd")?.textContent).toBe("kept at the top");
    const letGo = await seesButton("Let go", kept);
    expect(letGo.querySelector(".d")?.textContent).toBe("Back among the rest, by when it was last active");
    const id = await cardRow("Session");
    expect(id.querySelector("dd")?.textContent).toBe(session.id);
  });

  it("is where the session's facts are, and the panes' deck does not repeat them", async () => {
    daemon.seed(WORKSPACE);
    await page.open(WORKSPACE);
    const backstage = await showBackstage();
    await waitFor(() => button("Tasks", backstage), "the panes");
    // At once: drawn with the panes. The card holds the session's facts; nothing under the panes repeats them.
    expect([...backstage.querySelectorAll("h3")].map((h) => h.textContent)).not.toContain("This session");
    const deck = backstage.querySelector<HTMLElement>(".deck-panes")!;
    expect([...deck.querySelectorAll("dt")].map((t) => t.textContent)).not.toContain("Cost so far");
  });
});

describe("the backstage's edge", () => {
  it("is dragged from 380px to half the stage and kept", async () => {
    daemon.seed(WORKSPACE);
    await page.open(WORKSPACE);
    await showBackstage();
    const edge = await waitFor(() => (grip()?.getAttribute("aria-valuemax") === String(STAGE / 2) ? grip() : null), "the edge, measured");
    expect(edge.getAttribute("aria-valuemin")).toBe("380");
    expect(edge.getAttribute("aria-valuenow")).toBe("380");
    expect(edge.getAttribute("aria-controls")).toBe(aside()!.id);

    // The arrow keys move it 40px; it stops at half the stage.
    press(edge, "ArrowLeft");
    await waitFor(() => edge.getAttribute("aria-valuenow") === "420" || null, "40px wider");
    expect(aside()!.style.getPropertyValue("--backstage-dragged")).toBe("420px");
    expect(localStorage.getItem("troupe.backstage.width")).toBe("420");
    for (const w of [460, 500, 540, 580, 600, 600]) {
      press(edge, "ArrowLeft");
      await waitFor(() => edge.getAttribute("aria-valuenow") === String(w) || null, `${w}px`);
    }
    expect(localStorage.getItem("troupe.backstage.width")).toBe("600");

    // Dragged: past the conversation's half it stops at half, past its own width at 380.
    edge.dispatchEvent(new MouseEvent("pointerdown", { bubbles: true, clientX: STAGE - 600 }));
    window.dispatchEvent(new MouseEvent("pointermove", { clientX: 100 }));
    await waitFor(() => edge.getAttribute("aria-valuenow") === "600" || null, "held at half");
    window.dispatchEvent(new MouseEvent("pointermove", { clientX: STAGE - 200 }));
    await waitFor(() => edge.getAttribute("aria-valuenow") === "380" || null, "held at its own width");
    expect(localStorage.getItem("troupe.backstage.width")).toBeNull();
    window.dispatchEvent(new MouseEvent("pointermove", { clientX: STAGE - 500 }));
    await waitFor(() => edge.getAttribute("aria-valuenow") === "500" || null, "dragged to 500");
    window.dispatchEvent(new MouseEvent("pointerup", {}));
    expect(localStorage.getItem("troupe.backstage.width")).toBe("500");

    // Kept for the next session.
    page.close();
    await page.open(WORKSPACE);
    await waitFor(() => grip()?.getAttribute("aria-valuenow") === "500" || null, "the width kept");

    // A double click puts it back to its own width.
    grip()!.dispatchEvent(new MouseEvent("dblclick", { bubbles: true }));
    await waitFor(() => grip()?.getAttribute("aria-valuenow") === "380" || null, "its own width");
    expect(aside()!.classList.contains("dragged")).toBe(false);
    expect(localStorage.getItem("troupe.backstage.width")).toBeNull();
  });

  it("stands the card and the panes side by side once wide enough, the card open", async () => {
    localStorage.setItem("troupe.backstage.width", "380");
    daemon.seed(WORKSPACE);
    await page.open(WORKSPACE);
    await showBackstage();
    await waitFor(() => aside()?.dataset["decks"] === "one" || null, "one deck at 380");
    await waitFor(() => aside()!.querySelector("button.card-more"), "Details at 380");

    const edge = await waitFor(() => (grip()?.getAttribute("aria-valuemax") ? grip() : null), "the edge");
    for (const w of [420, 460, 500, 540, 580]) {
      press(edge, "ArrowLeft");
      await waitFor(() => edge.getAttribute("aria-valuenow") === String(w) || null, `${w}px`);
    }
    await waitFor(() => aside()?.dataset["decks"] === "two" || null, "two decks at 580");
    const card = await sessionCard();
    // Side by side the card is open and has no Details to press.
    expect(card.querySelector("button.card-more")).toBeNull();
    await waitFor(() => card.querySelector("dl.pairs dt"), "the facts, open");

    press(edge, "ArrowRight");
    await waitFor(() => aside()?.dataset["decks"] === "one" || null, "one deck again at 540");
    await waitFor(() => aside()!.querySelector("button.card-more"), "Details again");
  });
});
