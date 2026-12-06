// The backstage's session card on a pod session (troupe #1470): the You row only for somebody
// who does not own it, the header's cost saying "unpriced" where the gateway priced none of
// the calls, Erase among what cannot be undone, asked once more, and the panes' six tabs.
// The card's groups and the fold kept per session are `backstage.test.tsx`'s; the Shared
// with tab's rows are `invites.test.tsx`'s. The app rendered, the fakes on real sockets.

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { WebSocket as NodeWebSocket } from "ws";
import { App } from "../src/App";
import { startHarness } from "../../../packages/client/test/support/harness.js";
import type { Harness } from "../../../packages/client/test/support/harness.js";
import { button, cardRow, render, says, seesButton, sessionCard, showBackstage, startOnTheList, type, waitFor } from "./support";

Element.prototype.scrollIntoView = function scrollIntoView() {};
globalThis.WebSocket = NodeWebSocket as unknown as typeof WebSocket;

let unmount: (() => void) | null = null;
let harness: Harness;

const entry = (text: string): HTMLLIElement | undefined =>
  [...document.querySelectorAll<HTMLLIElement>("ul.rows > li")].find((li) => li.querySelector(".title")?.textContent === text);
const onTheList = (): boolean => Boolean(document.querySelector(".toolbar input.search"));
const terms = (card: HTMLElement): string[] => [...card.querySelectorAll(".pair dt")].map((dt) => dt.textContent ?? "");

beforeEach(async () => {
  localStorage.clear();
  startOnTheList();
  harness = await startHarness();
  window.troupe = { name: "Test shell", version: "0", signInFlow: "device" };
  localStorage.setItem("troupe.pref.planeUrl", harness.plane.baseUrl);
});

afterEach(async () => {
  unmount?.();
  unmount = null;
  location.hash = "";
  delete window.troupe;
  await harness.stop();
});

async function signIn(): Promise<void> {
  unmount = render(<App />).unmount;
  (await waitFor(() => button("Sign in"), "the sign-in screen")).click();
  await waitFor(() => document.querySelector(".usercode"), "the code to enter");
  harness.idp.approve("ada@example.com", "Ada");
  await waitFor(() => says("Welcome, Ada."), "the first sign-in's theme");
  button("Continue")!.click();
  await waitFor(onTheList, "the session list");
}

async function open(text: string): Promise<void> {
  (await waitFor(() => entry(text)?.querySelector<HTMLButtonElement>("button.row"), `the row for ${text}`)).click();
  await waitFor(() => document.querySelector(".session-head"), "the session");
}

describe("the session card on a pod session", () => {
  it("says You only to somebody who does not own it", async () => {
    harness.plane.seed("ada@example.com", { title: "Ada's own" });
    const read = harness.plane.seed("bob@example.com", { title: "Bob's notes", visibility: "private" });
    harness.plane.invite(read.id, "ada@example.com", "observe", "bob@example.com");
    harness.plane.seed("bob@example.com", { title: "Bob's migration", visibility: "team" });
    await signIn();

    await open("Ada's own");
    await cardRow("Owner");
    expect(terms(await sessionCard())).not.toContain("You");

    (await seesButton("Sessions")).click();
    await open("Bob's notes");
    await waitFor(() => document.querySelector(".session-head .title")?.textContent === "Bob's notes" || null, "Bob's session");
    const reader = await cardRow("You");
    expect(reader.querySelector("dd")?.textContent).toBe("you follow it");

    (await seesButton("Sessions")).click();
    await open("Bob's migration");
    await waitFor(() => document.querySelector(".session-head .title")?.textContent === "Bob's migration" || null, "Bob's other session");
    const steerer = await cardRow("You");
    await waitFor(() => steerer.querySelector("dd")?.textContent === "you steer it" || null, "a steerer's You");
  });

  it("says unpriced in its header where the gateway priced none of the calls, and the cost and how many were not where it priced some", async () => {
    const quiet = harness.plane.seed("ada@example.com", { title: "Unpriced work" });
    await signIn();
    await open("Unpriced work");
    const log = harness.worker.sessions.get(quiet.id)!.log;
    log.append("turn_ended", { turn: { calls: 41, input_tokens: 10, cache_read: 0, cache_write: 0, output_tokens: 5, cost_micros: 0, unpriced: 41 } });
    const card = await sessionCard();
    const cost = await waitFor(() => (card.querySelector(".card-cost")?.textContent === "unpriced" ? card.querySelector<HTMLElement>(".card-cost .when") : null), "unpriced");
    expect(cost.title).toBe("The gateway reported no price for its 41 calls");

    // Priced in part: the money, and the calls it leaves out.
    log.append("llm_response", { message: { role: "assistant", content: [{ type: "text", text: "Done." }] }, model: "fake", gateway: { cost_micros: 20_000 } });
    log.append("turn_ended", { turn: { calls: 2, input_tokens: 10, cache_read: 0, cache_write: 0, output_tokens: 5, cost_micros: 20_000, unpriced: 1 } });
    await waitFor(() => card.querySelector(".card-cost")?.textContent === "$0.02 + 42 unpriced" || null, "the cost and the unpriced calls");
  });

  it("offers its owner Erase among what cannot be undone, asked once more by its name, and leaves the list", async () => {
    const gone = harness.plane.seed("ada@example.com", { title: "Scratch work" });
    await signIn();
    await open("Scratch work");
    const row = await cardRow("Erase");
    expect(row.closest(".card-group")?.getAttribute("aria-label")).toBe("Cannot be undone");
    (await seesButton("Erase this session", row)).click();

    const ask = await waitFor(() => document.querySelector<HTMLElement>('[role="dialog"][aria-label="Erase this session"]'), "the question");
    expect(ask.textContent).toContain("“Scratch work”");
    expect(ask.textContent).toContain("cannot be undone");
    const confirm = [...ask.querySelectorAll<HTMLButtonElement>("button")].find((b) => b.textContent === "Erase this session")!;
    expect(confirm.disabled).toBe(true);
    type(ask.querySelector("input")!, "Scratch work");
    await waitFor(() => !confirm.disabled || null, "the name typed");
    expect(harness.plane.erased).toEqual([]);
    confirm.click();

    await waitFor(() => harness.plane.erased.includes(gone.id), "the plane told to erase it");
    await waitFor(() => onTheList() && !entry("Scratch work"), "back on the list, without it");
  });

  it("is offered to nobody who does not own it", async () => {
    harness.plane.seed("bob@example.com", { title: "Bob's migration", visibility: "team" });
    await signIn();
    await open("Bob's migration");
    const card = await sessionCard();
    await cardRow("You");
    expect(terms(card)).not.toContain("Erase");
  });

  it("stands over six tabs, the Configuration tab where Settings was and Shared with last", async () => {
    harness.plane.seed("ada@example.com", { title: "Tabs" });
    await signIn();
    await open("Tabs");
    const backstage = await showBackstage();
    await waitFor(() => button("Shared with", backstage), "the Shared with tab");
    expect([...backstage.querySelectorAll(".deck-panes .tabs .tab")].map((t) => t.textContent)).toEqual(["Tasks", "Files", "Tools", "Instructions", "Configuration", "Shared with"]);
  });
});
