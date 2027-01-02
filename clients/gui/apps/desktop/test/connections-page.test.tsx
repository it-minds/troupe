// Connections, under On the platform: the servers that act as the person, whether and since
// when each is connected and which triggers use it, removed once more asked and naming them.
// A trigger that names one says so, with the yes given or wanted, and Withdraw. A plane from
// before them offers nothing. The app rendered, the fakes on real sockets.

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { WebSocket as NodeWebSocket } from "ws";
import { App } from "../src/App";
import { startHarness } from "../../../packages/client/test/support/harness.js";
import type { Harness } from "../../../packages/client/test/support/harness.js";
import { button, nav, render, says, startOnTheList, waitFor } from "./support";

Element.prototype.scrollIntoView = function scrollIntoView() {};
globalThis.WebSocket = NodeWebSocket as unknown as typeof WebSocket;

let unmount: (() => void) | null = null;
let harness: Harness;

const rowOf = (title: string): HTMLElement | undefined => [...document.querySelectorAll<HTMLElement>("li.own-trigger")].find((li) => li.querySelector("h2")?.textContent?.startsWith(title));
const inRow = (title: string, label: string): HTMLButtonElement | undefined => [...(rowOf(title)?.querySelectorAll("button") ?? [])].find((b) => b.textContent === label);

async function signIn(opts: Parameters<typeof startHarness>[0] = {}): Promise<void> {
  harness = await startHarness(opts);
  localStorage.setItem("troupe.pref.planeUrl", harness.plane.baseUrl);
  unmount = render(<App />).unmount;
  (await waitFor(() => button("Sign in"), "the sign-in screen")).click();
  await waitFor(() => document.querySelector(".usercode"), "the code to enter");
  harness.idp.approve("ada@example.com", "Ada");
  await waitFor(() => says("Welcome, Ada."), "the first sign-in's theme");
  button("Continue")!.click();
  await waitFor(() => document.querySelector(".toolbar input.search"), "the session list");
}

describe("Connections", () => {
  beforeEach(() => {
    localStorage.clear();
    startOnTheList();
    window.troupe = { name: "Test shell", version: "0", signInFlow: "device" };
  });

  afterEach(async () => {
    unmount?.();
    unmount = null;
    location.hash = "";
    delete window.troupe;
    await harness.stop();
  });

  it("lists each server once with its use, and removes one, naming the triggers", async () => {
    await signIn();
    harness.plane.seedConnection("ada@example.com", { server: "mail", connected: true, updated_at: "2027-01-01T10:00:00Z", summary: "Reads your mail." });
    harness.plane.seedConnection("ada@example.com", { server: "chat" });
    harness.plane.seedOwnTrigger("ada@example.com", { name: "triage", team: "core", connections: ["mail"], approved: ["mail"] });

    (await waitFor(() => nav("Connections"), "the rail's item")).click();
    await waitFor(() => rowOf("Mail"), "the mail row");
    expect(rowOf("Mail")!.textContent).toContain("Connected since 1 Jan 2027");
    expect(rowOf("Mail")!.textContent).toContain("Used by core/triage");
    expect(rowOf("Chat")!.textContent).toContain("Not connected");
    expect(inRow("Chat", "Remove")).toBeUndefined();

    inRow("Mail", "Remove")!.click();
    await waitFor(() => says("These triggers of yours will run without it: core/triage."), "the confirm");
    inRow("Mail", "Remove")!.click();
    await waitFor(() => rowOf("Mail")?.textContent?.includes("Not connected"), "the row after");
    expect(harness.plane.ownTriggerAudit.some((a) => a.action === "connection.delete")).toBe(true);
  });

  it("says on a trigger what it acts as you at, takes the yes and withdraws", async () => {
    await signIn();
    harness.plane.seedConnection("ada@example.com", { server: "mail", connected: true });
    harness.plane.seedOwnTrigger("ada@example.com", { name: "triage", team: "core", connections: ["mail"] });

    (await waitFor(() => nav("Your triggers"), "the rail's item")).click();
    await waitFor(() => rowOf("triage")?.textContent?.includes("Mail (needs your yes)"), "the line");
    inRow("triage", "Give your yes")!.click();
    await waitFor(() => says("with nobody watching. Only you can open them."), "the sentence");
    inRow("triage", "Yes")!.click();
    await waitFor(() => rowOf("triage") && !rowOf("triage")!.textContent!.includes("needs your yes"), "the yes taken");

    inRow("triage", "Withdraw")!.click();
    await waitFor(() => rowOf("triage") && !rowOf("triage")!.textContent!.includes("act as you at"), "withdrawn");
  });

  it("offers nothing on a plane from before connections", async () => {
    await signIn({ plane: { beforeConnections: true } });
    (await waitFor(() => nav("Connections"), "the rail's item")).click();
    await waitFor(() => says("This plane does not list your connections yet"), "the note");
  });
});
