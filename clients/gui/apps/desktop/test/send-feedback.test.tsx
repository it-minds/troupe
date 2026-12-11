// troupe #1542: Send feedback, from Feedback… beside Sign out, and Report this session on the session card.
// The dialog shows what goes with the words before they go; a report carries the session,
// its turn, its profile and its model, and a sensitive session's its id and the words alone.
// A plane from before feedback offers neither. The app rendered, the fakes on real sockets.

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { WebSocket as NodeWebSocket } from "ws";
import { webTokenStore } from "@troupe/client";
import { App } from "../src/App";
import { FakeDaemon } from "../../../packages/client/test/support/daemon.js";
import { startHarness } from "../../../packages/client/test/support/harness.js";
import type { Harness } from "../../../packages/client/test/support/harness.js";
import { cardRow, render, sees, seesButton, startOnTheList, type, waitFor } from "./support";

Element.prototype.scrollIntoView = function scrollIntoView() {};
globalThis.WebSocket = NodeWebSocket as unknown as typeof WebSocket;

const ME = "alice@example.com";
let harness: Harness | null = null;
let daemon: FakeDaemon;
let unmount: (() => void) | null = null;

type PlaneOpts = NonNullable<NonNullable<Parameters<typeof startHarness>[0]>["plane"]>;

async function signedIn(plane: PlaneOpts = {}): Promise<Harness> {
  harness = await startHarness({ plane: { profiles: ["dev"], ...plane } });
  await harness.signIn({ store: webTokenStore() });
  localStorage.setItem("troupe.pref.planeUrl", harness.plane.baseUrl);
  localStorage.setItem(`troupe.pref.appearance.chosen.${ME}`, "yes");
  return harness;
}

beforeEach(async () => {
  localStorage.clear();
  startOnTheList();
  daemon = new FakeDaemon({ osUser: "alice" });
  await daemon.start();
  location.hash = `#daemon=${daemon.port}:${daemon.token}`;
});

afterEach(async () => {
  unmount?.();
  unmount = null;
  location.hash = "";
  history.replaceState(null, "", location.pathname);
  await harness?.stop();
  harness = null;
  await daemon.stop();
});

const dialog = (label: string): HTMLElement | null => document.querySelector<HTMLElement>(`[role="dialog"][aria-label="${label}"]`);
const entry = (title: string): HTMLLIElement | undefined =>
  [...document.querySelectorAll<HTMLLIElement>("ul.rows > li")].find((li) => li.querySelector(".title")?.textContent === title);

async function openSession(title: string): Promise<void> {
  unmount = render(<App />).unmount;
  (await waitFor(() => entry(title)?.querySelector<HTMLButtonElement>("button.row"), `the row for ${title}`)).click();
  await waitFor(() => document.querySelector<HTMLElement>(".session-head"), "the session");
}

describe("sending feedback", () => {
  it("sends general feedback with the app's facts, shown before it goes", async () => {
    const h = await signedIn();
    unmount = render(<App />).unmount;
    (await seesButton("Feedback…")).click();
    const box = await waitFor(() => dialog("Send feedback"), "the dialog");
    await sees("Client: web", () => box);
    await sees("Plane version: test", () => box);
    type(box.querySelector("textarea")!, "The list forgets my filter.");
    (await seesButton("Send", box)).click();
    await sees("Sent.", () => box);
    expect(h.plane.feedback.rows).toEqual([
      expect.objectContaining({ kind: "general", person: ME, text: "The list forgets my filter.", session_id: null, facts: expect.objectContaining({ client: "web", plane_version: "test" }) }),
    ]);
  });

  it("reports the session from its card, with the session, its turn and its profile", async () => {
    const h = await signedIn();
    const row = h.plane.seed(ME, { title: "Flaky", profile: "dev" });
    await openSession("Flaky");
    const support = await cardRow("Session");
    (await seesButton("Report this session", support)).click();
    const box = await waitFor(() => dialog("Report this session"), "the dialog");
    await sees("Profile: dev", () => box);
    type(box.querySelector("textarea")!, "It ran the tests twice.");
    (await seesButton("Send", box)).click();
    await sees("Sent.", () => box);
    const sent = h.plane.feedback.rows[0]!;
    expect(sent).toEqual(expect.objectContaining({ kind: "session", session_id: row.id, text: "It ran the tests twice." }));
    expect(typeof sent.seq).toBe("number");
    expect(sent.facts).toEqual(expect.objectContaining({ client: "web", profile: "dev" }));
  });

  it("sends a sensitive session's id and the words alone, and says so", async () => {
    const h = await signedIn();
    const row = h.plane.seed(ME, { title: "Ann's record", profile: "dev", sensitive: { at: "2026-11-28T10:14:00Z", by: "mcp.records.lookup", how: "call" } });
    await openSession("Ann's record");
    (await seesButton("Report this session", await cardRow("Session"))).click();
    const box = await waitFor(() => dialog("Report this session"), "the dialog");
    await sees("only its id goes with your words", () => box);
    expect(box.textContent).not.toContain("Profile: dev");
    type(box.querySelector("textarea")!, "Something was off.");
    (await seesButton("Send", box)).click();
    await sees("Sent.", () => box);
    expect(h.plane.feedback.rows[0]).toEqual(expect.objectContaining({ session_id: row.id, seq: null, facts: {} }));
  });

  it("offers neither on a plane from before feedback", async () => {
    const h = await signedIn({ beforeFeedback: true });
    h.plane.seed(ME, { title: "Flaky", profile: "dev" });
    await openSession("Flaky");
    await seesButton("Sign out");
    const support = await cardRow("Session");
    expect([...document.querySelectorAll("button")].some((b) => b.textContent === "Feedback…")).toBe(false);
    expect(support.textContent).not.toContain("Report this session");
  });
});
