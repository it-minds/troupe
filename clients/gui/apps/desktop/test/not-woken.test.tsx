// A pod session its pods could not wake (troupe #1459). Opened, one line under the head says
// what failed, how many times and when the plane tries next, with Try again, which asks the
// plane to try now; a session parked read-only for it says so in the read-only line, with
// nothing to press. The app rendered, the fakes on real sockets.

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

describe("a session its pods could not wake", () => {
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

  it("says what failed, how often and when it is tried next, and Try again asks the plane now", async () => {
    const stuck = harness.plane.seed("ada@example.com", { title: "Fix the ledger" });
    harness.plane.notWoken(stuck.id, { class: "object_missing", message: "its workspace archive is missing from storage", attempts: 3, next_in_ms: 125_000 });
    await signIn();
    await open("Fix the ledger");

    await waitFor(() => says("Could not wake: its workspace archive is missing from storage. Tried 3 times, next in 3 min."), "the line under the head");
    // Said as what failed, not as a wait for a free place.
    expect(says("Waiting for a free place")).toBe(false);

    (await waitFor(() => button("Try again"), "Try again")).click();
    await waitFor(() => harness.plane.retries.length === 1, "the retry at the plane");
    expect(harness.plane.retries[0]).toEqual({ session_id: stuck.id, by: "ada@example.com" });
    // Tried, the row carries no failure, and the line goes.
    await waitFor(() => !says("Could not wake:"), "the line gone");
    expect(button("Try again")).toBeNull();
  });

  it("says a session parked for it is read-only, with nothing to press", async () => {
    const parked = harness.plane.seed("ada@example.com", { title: "Restore the archive" });
    harness.plane.notWoken(parked.id, { class: "restore_refused", message: "its workspace archive could not be unpacked: unsafe path", attempts: 3 }, { parked: true });
    await signIn();
    await open("Restore the archive");

    await waitFor(
      () => says("Could not wake: its workspace archive could not be unpacked: unsafe path. Tried 3 times, and it is read-only now."),
      "the read-only line",
    );
    expect(button("Try again")).toBeNull();
    // Not a reader's line: nobody's access would wake it.
    await waitFor(() => says("Nothing wakes it again. Everything it did is still here to read."), "the words in the composer's place");
    expect(says("You can read this session but not add to it.")).toBe(false);
  });
});
