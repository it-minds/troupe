// A pod session parked because its pod would not run it as its agent (troupe #1267). Opened,
// it says which agent is gone rather than a bare refusal, and offers its owner the agents its
// profile offers now; one press moves it there, and the screen opens it asleep, as any session.
// Anybody else is told its owner can move it. The app rendered, the fakes on real sockets.

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { WebSocket as NodeWebSocket } from "ws";
import { App } from "../src/App";
import { startHarness } from "../../../packages/client/test/support/harness.js";
import type { Harness } from "../../../packages/client/test/support/harness.js";
import { button, render, says, startOnTheList, waitFor } from "./support";

Element.prototype.scrollIntoView = function scrollIntoView() {};
globalThis.WebSocket = NodeWebSocket as unknown as typeof WebSocket;

let unmount: (() => void) | null = null;

const entry = (text: string): HTMLLIElement | undefined =>
  [...document.querySelectorAll<HTMLLIElement>("ul.rows > li")].find((li) => li.querySelector(".title")?.textContent === text);
const onTheList = (): boolean => Boolean(document.querySelector(".toolbar input.search"));

describe("a session parked for its agent", () => {
  let harness: Harness;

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
    await waitFor(() => document.querySelector<HTMLElement>(".session-head"), "the session");
  }

  it("says which agent is gone, and its owner moves it to one the profile offers", async () => {
    const parked = harness.plane.seed("ada@example.com", { title: "Review the ledger PR" });
    harness.plane.park(parked.id, "pr-reviewer");
    await signIn();
    await open("Review the ledger PR");

    await waitFor(() => says("This session ran as pr-reviewer, which dev no longer offers, so it is read-only. Everything it did is still here."), "the banner");
    await waitFor(() => says("Move it to an agent dev offers to carry on: it wakes as that agent when you send."), "what to do");
    // Opened to be read, never woken, so no bare refusal stands in the banner.
    expect(document.querySelector(".banner.error")).toBeNull();

    const move = await waitFor(() => button("Move to build"), "the agents to move to");
    move.click();

    await waitFor(() => harness.plane.agentMoves.length === 1, "the move");
    expect(harness.plane.agentMoves[0]).toEqual({ session_id: parked.id, agent: "build", by: "ada@example.com" });
    await waitFor(() => says("This session is asleep. Reading it does not wake it, and sleeping costs nothing."), "the session asleep");
    expect(button("Move to build")).toBeNull();
  });

  it("says a session that never ran still has the prompt it was given", async () => {
    const parked = harness.plane.seed("ada@example.com", { title: "Review before it ran" });
    harness.plane.park(parked.id, "pr-reviewer", { unrun: true });
    await signIn();
    await open("Review before it ran");

    await waitFor(() => says("This session was to run as pr-reviewer, which dev no longer offers, so it is read-only. It still has the prompt you gave it."), "the banner");
    expect(says("Everything it did is still here.")).toBe(false);
  });

  it("tells somebody else its owner can move it, with nothing to press", async () => {
    const parked = harness.plane.seed("bob@example.com", { title: "Bob's review" });
    harness.plane.park(parked.id, "pr-reviewer");
    await signIn();
    await open("Bob's review");

    await waitFor(() => says("Its owner can move it to an agent dev offers."), "the sentence for a teammate");
    expect(button("Move to build")).toBeNull();
  });
});
