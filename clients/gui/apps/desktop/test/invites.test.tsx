// Inviting a person into a session by name (troupe #765). The owner's head: a picker of the
// people the plane says may be invited, observe or control, the invitation sent to the plane
// for a pod session and to the daemon for a private one, and a refusal said in its words.
// The backstage's Shared with tab (troupe #1470): everyone who may open it, each invitation
// changed and taken back there and not in the head. The invitee's list: a pod
// session marked with who invited them, somebody's private session listed as shared with
// them and read from its sealed copy through this computer's daemon, and a session open
// under an invitation closed with a sentence as soon as the plane says it was taken back.

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { WebSocket as NodeWebSocket } from "ws";
import { webTokenStore } from "@troupe/client";
import { App } from "../src/App";
import { FakeDaemon } from "../../../packages/client/test/support/daemon.js";
import { startHarness } from "../../../packages/client/test/support/harness.js";
import type { Harness } from "../../../packages/client/test/support/harness.js";
import { button, render, sees, seesButton, sharedWithPane, startOnTheList, type, waitFor } from "./support";

Element.prototype.scrollIntoView = function scrollIntoView() {};
globalThis.WebSocket = NodeWebSocket as unknown as typeof WebSocket;

let daemon: FakeDaemon;
let harness: Harness;
let unmount: (() => void) | null = null;

const ME = "alice@example.com";

beforeEach(async () => {
  localStorage.clear();
  daemon = new FakeDaemon({ osUser: "alice" });
  await daemon.start();
  location.hash = `#daemon=${daemon.port}:${daemon.token}`;
  harness = await startHarness();
  harness.plane.people = [
    { subject: "bea@example.com", display_name: "Bea", email: "bea@example.com" },
    { subject: "ben@example.com", display_name: "Ben", email: "ben@example.com" },
    { subject: "dan@elsewhere.example.com", display_name: "Dan", email: "dan@elsewhere.example.com" },
  ];
});

afterEach(async () => {
  unmount?.();
  unmount = null;
  location.hash = "";
  await daemon.stop();
  await harness.stop();
});

async function signedIn(): Promise<void> {
  await harness.signIn({ store: webTokenStore() });
  localStorage.setItem("troupe.pref.planeUrl", harness.plane.baseUrl);
  localStorage.setItem("troupe.pref.appearance.chosen.alice@example.com", "yes");
  startOnTheList();
}

const row = (text: string): HTMLButtonElement | undefined =>
  [...document.querySelectorAll<HTMLButtonElement>("button.row")].find((b) => b.textContent?.includes(text));
const shared = (): HTMLElement | null => document.querySelector<HTMLElement>('.session-head [aria-label="Invite"]');
/** The Shared with table's row for a person, by the name in its first cell. */
const person = (pane: HTMLElement, name: string): HTMLTableRowElement | undefined =>
  [...pane.querySelectorAll<HTMLTableRowElement>("tbody tr")].find((r) => r.cells[0]?.textContent === name);
const dialog = (): HTMLElement | null => document.querySelector<HTMLElement>('[role="dialog"][aria-label="Invite somebody"]');

/** Opens the invitation from the head: it comes up in a dialog, never inside the head. */
async function opened(): Promise<HTMLElement> {
  const group = await waitFor(shared, "the session's invitations");
  (await waitFor(() => button("Invite", group), "the Invite button")).click();
  return waitFor(dialog, "the invitation's dialog");
}

async function invite(person: string, pick: string, role: "observe" | "control"): Promise<void> {
  const box = await opened();
  const field = await waitFor(() => box.querySelector<HTMLInputElement>(".invite-form input"), "the person field");
  type(field, person);
  const found = await waitFor(() => [...box.querySelectorAll<HTMLButtonElement>(".people button")].find((b) => b.textContent?.startsWith(pick)), `${pick} in the picker`);
  found.click();
  const select = box.querySelector<HTMLSelectElement>(".invite-form select")!;
  select.value = role;
  select.dispatchEvent(new Event("change", { bubbles: true }));
  (await waitFor(() => box.querySelector<HTMLButtonElement>('.invite-form button[type="submit"]:not([disabled])'), "the form's Invite")).click();
}

describe("the owner of a session", () => {
  it("invites somebody into a pod session from a picker, sees everyone who may open it in Shared with, changes one and takes one back", async () => {
    harness.plane.seed(ME, { id: "s-pod-1", title: "billing fix", visibility: "team" });
    await signedIn();
    unmount = render(<App />).unmount;
    (await waitFor(() => row("billing fix"), "the pod session's row")).click();

    await invite("Be", "Bea", "observe");
    await waitFor(() => harness.plane.invitations.get("s-pod-1")?.get("bea@example.com"), "the invitation at the plane");
    expect(harness.plane.invitations.get("s-pod-1")!.get("bea@example.com")!.role).toBe("observe");
    // Ben is offered, and Bea, who is in already, is not.
    await invite("Be", "Ben", "control");
    await waitFor(() => harness.plane.invitations.get("s-pod-1")?.get("ben@example.com"), "Ben's invitation at the plane");
    // The head names nobody: whom it is shared with is the tab's.
    expect(shared()!.textContent).not.toContain("Bea");

    const pane = await sharedWithPane();
    expect([...pane.querySelectorAll("thead th")].map((th) => th.textContent)).toEqual(["Who", "Can", "Through", ""]);
    const owner = await waitFor(() => person(pane, "you"), "the owner's row");
    expect(owner.cells[1]!.textContent).toBe("own it");
    const team = await waitFor(() => person(pane, "everyone on the core team"), "the team's row");
    expect(team.cells[2]!.textContent).toBe("the session opens for its team");
    await seesButton("Only me again", team);
    const bea = await waitFor(() => person(pane, "Bea"), "Bea's row");
    expect(bea.cells[1]!.textContent).toBe("follow it");
    expect(bea.cells[2]!.textContent).toMatch(/^invited by you, /);
    const ben = await waitFor(() => person(pane, "Ben"), "Ben's row");
    expect(ben.cells[1]!.textContent).toBe("steer it");
    expect([...pane.querySelectorAll(".levels dt")].map((dt) => dt.textContent)).toEqual(["Follow", "Steer", "Own"]);

    // Change is the invitation again at the other level.
    (await seesButton("Change to steer", bea)).click();
    await waitFor(() => harness.plane.invitations.get("s-pod-1")?.get("bea@example.com")?.role === "control" || null, "Bea steering it at the plane");
    await waitFor(() => person(pane, "Bea")?.cells[1]?.textContent === "steer it" || null, "Bea's row saying so");

    (await waitFor(() => person(pane, "Bea")?.querySelector<HTMLButtonElement>('button[aria-label="Remove Bea"]'), "Remove Bea")).click();
    await waitFor(() => !harness.plane.invitations.get("s-pod-1")?.has("bea@example.com"), "the invitation taken back at the plane");
    await waitFor(() => person(pane, "Bea") === undefined || null, "Bea no longer listed");
  });

  it("opens the invitation in a dialog, not inside the session's head, and Escape or the scrim closes it", async () => {
    harness.plane.seed(ME, { id: "s-pod-4", title: "head stays put" });
    await signedIn();
    unmount = render(<App />).unmount;
    (await waitFor(() => row("head stays put"), "the pod session's row")).click();

    const box = await opened();
    const head = document.querySelector<HTMLElement>(".session-head")!;
    // The head holds the button that opened it, and none of the form.
    expect(head.querySelector(".invite-form, input, select")).toBeNull();
    expect(head.contains(box)).toBe(false);
    expect(box.getAttribute("aria-modal")).toBe("true");
    // It opens on its first field.
    await waitFor(() => document.activeElement === box.querySelector(".invite-form input"), "the person field focused");
    await waitFor(() => button("Invite", shared()!)?.getAttribute("aria-expanded") === "true", "the Invite button expanded");

    box.querySelector("input")!.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
    await waitFor(() => dialog() === null, "the dialog closed on Escape");
    await waitFor(() => button("Invite", shared()!)?.getAttribute("aria-expanded") === "false", "the Invite button collapsed");

    // A click on the scrim closes it too; a click inside it does not.
    (await opened()).click();
    expect(dialog()).not.toBeNull();
    (dialog()!.parentElement as HTMLElement).click();
    await waitFor(() => dialog() === null, "the dialog closed from the scrim");
  });

  it("is told, in words, why somebody the profile does not cover cannot be invited", async () => {
    harness.plane.seed(ME, { id: "s-pod-2", title: "release notes" });
    await signedIn();
    unmount = render(<App />).unmount;
    (await waitFor(() => row("release notes"), "the pod session's row")).click();

    await invite("Da", "Dan", "observe");
    await sees("Not on this profile's teams (dev): they would act under its rules.");
    expect(harness.plane.invitations.get("s-pod-2")?.size ?? 0).toBe(0);
  });

  it("invites somebody into a private session through this computer's daemon, which seals forward when it is taken back", async () => {
    const mine = daemon.seed("/home/alice/diary", { kind: "private", sync: "current" });
    await signedIn();
    unmount = render(<App />).unmount;
    (await waitFor(() => row("/home/alice/diary"), "the private session's row")).click();

    await invite("Be", "Bea", "observe");
    await waitFor(() => daemon.invited.get(mine.id)?.some((p) => p.subject === "bea@example.com"), "the invitation made by the daemon");
    // Not at the plane directly: the key is this computer's to hand over.
    expect(harness.plane.invitations.get(mine.id)).toBeUndefined();
    const pane = await sharedWithPane();
    const bea = await waitFor(() => person(pane, "bea@example.com"), "whom it is shared with");
    expect(bea.cells[1]!.textContent).toBe("follow it");

    bea.querySelector<HTMLButtonElement>('button[aria-label="Remove bea@example.com"]')!.click();
    await waitFor(() => daemon.rekeyed.includes(mine.id), "the daemon re-keyed it forward");
  });
});

describe("a person invited into a session", () => {
  it("sees a pod session marked with who invited them, and an open view closes with a sentence when it is taken back", async () => {
    harness.plane.seed("ada@example.com", { id: "s-pod-3", title: "incident review" });
    harness.plane.invite("s-pod-3", ME, "observe", "ada@example.com", { ownerName: "Ada" });
    await signedIn();
    unmount = render(<App />).unmount;

    const listed = await waitFor(() => row("incident review"), "the shared session's row");
    await waitFor(() => listed.textContent?.includes("Ada invited you to follow it"), "who invited them, in the list");
    listed.click();
    await sees("Ada invited you to follow it");

    harness.plane.uninvite("s-pod-3", ME);
    await sees("Ada took back your invitation: this session is no longer shared with you.");
  });

  it("says of a private session they may steer whether it is offered now, and steers it through the relay while it is", async () => {
    harness.plane.invite("s-priv-5", ME, "control", "ada@example.com", { kind: "private", title: "ada's diary", ownerName: "Ada" });
    await signedIn();
    unmount = render(<App />).unmount;

    const listed = await waitFor(() => row("ada's diary"), "the shared private session's row");
    await waitFor(() => listed.textContent?.includes("Ada invited you to steer it · not offered · read-only"), "not offered, in the list");

    // Ada offers it, with her yes: the plane relays it to Bea, and her list says so.
    harness.plane.relay("ada@example.com", { id: "s-priv-5", ownerName: "Ada", workspace: "diary", private: true, shares: [{ subject: ME, role: "control" }] });
    harness.plane.offered("s-priv-5", true);
    await waitFor(() => row("diary")?.textContent?.includes("Ada invited you to steer it · offered · you can steer"), "offered, in the list");
  });

  it("reads somebody's private session from its sealed copy through this computer's daemon", async () => {
    harness.plane.invite("s-priv-9", ME, "observe", "ada@example.com", { kind: "private", title: "ada's notes", ownerName: "Ada" });
    daemon.sealed.set("s-priv-9", [
      { seq: 1, type: "user_input", agent: ["root"], ts: "2026-10-25T10:00:00Z", data: { text: "draft the plan", source: "user" }, actor: { kind: "user", subject: "ada@example.com" } },
      { seq: 2, type: "llm_response", agent: ["root"], ts: "2026-10-25T10:00:05Z", data: { message: { role: "assistant", content: [{ type: "text", text: "Here is the plan." }] }, model: "fake" } },
    ]);
    await signedIn();
    unmount = render(<App />).unmount;

    const listed = await waitFor(() => row("ada's notes"), "the shared private session's row");
    await waitFor(() => listed.querySelector(".pill")?.textContent?.includes("Shared with you"), "listed as shared with you");
    listed.click();

    await sees("Here is the plan.");
    await sees("draft the plan");
    await sees("Ada invited you to follow it");
  });
});
