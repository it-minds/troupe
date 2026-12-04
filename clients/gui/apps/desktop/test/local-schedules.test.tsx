// Schedules on this computer (troupe #1282): under On this computer in the rail, each
// schedule the daemon keeps with whether it is on and when it runs next, where it works and
// what it may do unasked, and how its last run ended with a way into that session; Switch
// off, Run now and Remove asked once more; New puts one, with the daemon's refusal under the
// form; where the daemon does not start at login the mark says a schedule fires only while
// it is up, and turns starting at login on. A session a schedule started says so in the
// session list. The app rendered, the fake daemon on a real socket.

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { WebSocket as NodeWebSocket } from "ws";
import { App } from "../src/App";
import { FakeDaemon } from "../../../packages/client/test/support/daemon.js";
import { button, enabled, nav, render, says, seesButton, type, waitFor } from "./support";

Element.prototype.scrollIntoView = function scrollIntoView() {};
globalThis.WebSocket = NodeWebSocket as unknown as typeof WebSocket;

const REPO = "/home/ada/repo";

let daemon: FakeDaemon;
let unmount: (() => void) | null = null;

beforeEach(async () => {
  localStorage.clear();
  localStorage.setItem("troupe.pref.localOnly", "yes");
  localStorage.setItem("troupe.pref.start", "sessions");
  daemon = new FakeDaemon({ osUser: "ada" });
  await daemon.start();
  location.hash = `#daemon=${daemon.port}:${daemon.token}`;
});

afterEach(async () => {
  unmount?.();
  unmount = null;
  location.hash = "";
  await daemon.stop();
});

const rowOf = (name: string): HTMLElement | undefined => [...document.querySelectorAll<HTMLElement>("li.own-trigger")].find((li) => li.querySelector("h2")?.textContent === name);
const fieldOf = <T extends Element>(form: HTMLElement, label: string): T => [...form.querySelectorAll("label")].find((l) => l.textContent?.startsWith(label))!.querySelector<T>("input, textarea")!;

async function openSchedules(): Promise<void> {
  unmount = render(<App />).unmount;
  (await waitFor(() => nav("Schedules"), "Schedules in the rail")).click();
}

describe("Schedules on this computer", () => {
  it("lists each with its run, switches, runs now and removes, and says a schedule's session in the list", async () => {
    daemon.seed(REPO);
    daemon.schedules.seed({
      name: "nightly",
      cron: "0 2 * * *",
      allow: ["shell(mix test)"],
      last_run: { at: "2026-12-03T02:00:00Z", session_id: "s-run-1", ended: "refused", detail: "an approval was refused, with nobody to ask" },
    });
    await openSchedules();

    const row = await waitFor(() => rowOf("nightly"), "the schedule");
    expect(row.textContent).toMatch(/On, every day at 02:00 UTC; next \d{4}-\d{2}-\d{2} 02:00 UTC\./);
    expect(row.textContent).toContain(`In ${REPO}; may run shell(mix test) unasked; up to $1.00 and 40 turns a run.`);
    expect(row.textContent).toContain("Last run 2026-12-03 02:00 UTC: refused, an approval was refused, with nobody to ask.");
    await seesButton("Open the last run", row);

    (await waitFor(() => enabled(button("Switch off", row)), "Switch off")).click();
    await waitFor(() => rowOf("nightly")?.textContent?.includes("Off; every day at 02:00 UTC when on"), "switched off");
    expect(daemon.schedules.rows[0]!.enabled).toBe(false);

    // Run now fires it, off as it is; its session is in the list, saying whose it is.
    (await waitFor(() => enabled(button("Run now", rowOf("nightly"))), "Run now, once switched off")).click();
    await waitFor(() => says("nightly started."), "run now's answer");
    const run = daemon.schedules.rows[0]!.last_run!.session_id!;
    expect(daemon.sessions.get(run)?.origin).toEqual({ kind: "schedule", schedule: "nightly" });

    (await waitFor(() => enabled(button("Remove", rowOf("nightly"))), "Remove, once the run has started")).click();
    const asked = await waitFor(() => rowOf("nightly")?.querySelector<HTMLElement>('[role="group"]'), "Remove asked once more");
    expect(asked.textContent).toContain("the sessions of its runs stay");
    button("Remove", asked)!.click();
    await waitFor(() => says("No schedules on this computer"), "the empty list");
    expect(daemon.schedules.rows).toEqual([]);

    nav("Sessions")!.click();
    const listed = await waitFor(() => [...document.querySelectorAll<HTMLElement>(".rows li")].find((li) => li.textContent?.includes("On a schedule: nightly")), "the run's row");
    expect(listed.textContent).toContain(REPO);
  });

  it("puts a new one from the form, with the daemon's refusal under it", async () => {
    await openSchedules();
    await waitFor(() => says("No schedules on this computer"), "the empty list");

    button("New")!.click();
    const form = await waitFor(() => document.querySelector<HTMLFormElement>('form[aria-label="A new schedule"]'), "the form");
    await waitFor(() => button("Make it", form)?.disabled, "Make it, held until the form is filled");
    type(fieldOf<HTMLInputElement>(form, "Name"), "morning-notes");
    type(fieldOf<HTMLInputElement>(form, "Folder it works in"), "repo");
    type(fieldOf<HTMLTextAreaElement>(form, "What each run is asked"), "Write the morning notes.");
    type(fieldOf<HTMLTextAreaElement>(form, "What it may do unasked"), "shell(git log)\nweb_fetch");

    // The daemon checks the folder, and says why in its own words.
    button("Make it", form)!.click();
    await waitFor(() => says('"repo" is not a folder on this computer'), "the refusal");
    expect(daemon.schedules.rows).toEqual([]);

    type(fieldOf<HTMLInputElement>(form, "Folder it works in"), REPO);
    button("Make it", form)!.click();
    const row = await waitFor(() => rowOf("morning-notes"), "the new schedule");
    expect(row.textContent).toContain("On, every weekday at 07:00 UTC");
    expect(daemon.schedules.rows[0]).toMatchObject({ cron: "0 7 * * 1-5", workspace: REPO, allow: ["shell(git log)", "web_fetch"], budget_micros: 1_000_000, max_turns: 40 });
  });

  it("says a schedule fires only while the daemon is up, and turns starting at login on", async () => {
    daemon.schedules.seed({ name: "nightly" });
    await openSchedules();

    await waitFor(() => says("Runs only while the daemon is up: turn on start at login."), "the mark");
    button("Turn on start at login")!.click();
    await waitFor(() => !says("Runs only while the daemon is up"), "the mark gone");
    expect(daemon.schedules.atLogin).toBe(true);
  });
});
