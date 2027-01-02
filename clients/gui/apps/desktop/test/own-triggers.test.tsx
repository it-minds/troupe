// Your triggers (troupe #1235): the reruns a yes of the person's turned on, under On the
// platform in the rail, each saying whether it is on and when it runs next, how its last
// run went and what a run may spend, with Switch off or Switch on and Remove, asked once
// more. Nobody else's is listed. A plane from before them says so and offers nothing. The
// app rendered, the fakes on real sockets.

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { WebSocket as NodeWebSocket } from "ws";
import { App } from "../src/App";
import { startHarness } from "../../../packages/client/test/support/harness.js";
import type { Harness } from "../../../packages/client/test/support/harness.js";
import { button, enabled, nav, render, says, seesButton, startOnTheList, type, waitFor } from "./support";

Element.prototype.scrollIntoView = function scrollIntoView() {};
globalThis.WebSocket = NodeWebSocket as unknown as typeof WebSocket;

let unmount: (() => void) | null = null;
let harness: Harness;

const rowOf = (name: string): HTMLElement | undefined => [...document.querySelectorAll<HTMLElement>("li.own-trigger")].find((li) => li.querySelector("h2")?.textContent?.startsWith(name));
const theForm = (): HTMLFormElement | null => document.querySelector<HTMLFormElement>("form.own-trigger-form");
const fieldOf = <T extends Element>(form: HTMLElement, label: string, what = "input, select, textarea"): T => [...form.querySelectorAll("label")].find((l) => l.textContent?.startsWith(label))!.querySelector<T>(what)!;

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

describe("Your triggers", () => {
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

  it("lists the person's own with when each runs and how it last went, and switches and removes them", async () => {
    await signIn();
    harness.plane.seedOwnTrigger("ada@example.com", {
      name: "rerun-weekly-numbers",
      team: "core",
      last_run: { fired_at: "2026-11-23T06:00:00Z", state: "done", session_id: "s-run-1" },
    });
    harness.plane.seedOwnTrigger("bob@example.com", { name: "bobs-rerun", team: "core" });

    (await waitFor(() => nav("Your triggers"), "the rail's item")).click();
    const row = await waitFor(() => rowOf("rerun-weekly-numbers"), "her trigger");
    expect(rowOf("bobs-rerun")).toBeUndefined();
    expect(row.textContent).toMatch(/On, every Monday at 06:00 UTC; next \w{3} \d+ \w{3}, 06:00 UTC\./);
    expect(row.textContent).toContain("Last ran Mon 23 Nov, 06:00 UTC: finished");
    expect(row.textContent).toContain("It runs as you, up to $1.00 a run.");
    await seesButton("Open the last run", row);

    button("Switch off", row)!.click();
    await waitFor(() => rowOf("rerun-weekly-numbers")?.textContent?.includes("Off: it does not run until you switch it on"), "switched off");
    expect(harness.plane.triggerRows.find((t) => t.name === "rerun-weekly-numbers")?.enabled).toBe(false);

    button("Remove", rowOf("rerun-weekly-numbers"))!.click();
    const asked = await waitFor(() => rowOf("rerun-weekly-numbers")?.querySelector<HTMLElement>('[role="group"]'), "Remove asked once more");
    button("Keep it", asked)!.click();
    await waitFor(() => !rowOf("rerun-weekly-numbers")?.querySelector('[role="group"]'), "kept");
    button("Remove", rowOf("rerun-weekly-numbers"))!.click();
    button("Remove", await waitFor(() => rowOf("rerun-weekly-numbers")?.querySelector<HTMLElement>('[role="group"]'), "asked again"))!.click();
    await waitFor(() => says("No triggers of yours"), "the empty list");
    expect(harness.plane.triggerRows.map((t) => t.name)).toEqual(["bobs-rerun"]);
  });

  it("puts a prompt of the person's own on a schedule, and edits it", async () => {
    await signIn();
    (await waitFor(() => nav("Your triggers"), "the rail's item")).click();
    (await seesButton("New")).click();
    const form = await waitFor(() => (theForm()?.querySelector("select") ? theForm() : null), "the form with the profiles");
    // The profile's own allow rules, to tick; never one it asks before.
    const tick = await waitFor(() => [...form.querySelectorAll("label")].find((l) => l.textContent === "webfetch"), "the profile's allow rule");
    expect(form.textContent).not.toContain("git push");
    type(fieldOf<HTMLInputElement>(form, "Name"), "morning-prs");
    type(fieldOf<HTMLTextAreaElement>(form, "What each run is asked"), "Summarise the night's pull requests.");
    type(form.querySelector<HTMLSelectElement>('select[aria-label="At"]')!, "8");
    type(form.querySelector<HTMLInputElement>('input[aria-label="Budget of one run, in dollars"]')!, "2.5");
    tick.querySelector("input")!.click();
    (await waitFor(() => enabled(button("Make it", form)), "Make it, once the fields are whole")).click();

    const row = await waitFor(() => rowOf("morning-prs"), "her new trigger");
    expect(row.textContent).toMatch(/On, every weekday at 08:00 UTC; next/);
    expect(row.textContent).toContain("up to $2.50 a run");
    const made = harness.plane.triggerRows.find((t) => t.name === "morning-prs")!;
    expect(made.terms).toEqual({ budget_micros: 2_500_000, approvals: "deny", allow: ["webfetch"] });
    expect(made.prompt_template).toBe("Summarise the night's pull requests.");
    expect(made.review).toBe("required");
    // A run is a temporary session unless the person says otherwise (troupe #1536).
    expect(made.lifespan).toBe("throwaway");

    button("Edit", row)!.click();
    const edit = await waitFor(() => theForm(), "the form on her trigger");
    expect(fieldOf<HTMLInputElement>(edit, "Name").disabled).toBe(true);
    expect(fieldOf<HTMLSelectElement>(edit, "How long a run's session lasts").value).toBe("throwaway");
    expect(edit.textContent).toContain("Throwaway: each run's session is erased a day after it rests, and its record stays.");
    type(fieldOf<HTMLTextAreaElement>(edit, "What each run is asked"), "Only the merged ones.");
    type(fieldOf<HTMLSelectElement>(edit, "How long a run's session lasts"), "normal");
    button("Save", edit)!.click();
    await waitFor(() => !theForm(), "the form closed");
    expect(harness.plane.triggerRows.find((t) => t.name === "morning-prs")?.prompt_template).toBe("Only the merged ones.");
    expect(harness.plane.triggerRows.find((t) => t.name === "morning-prs")?.lifespan).toBe("normal");
  });

  it("offers no Edit on a rerun a yes made, and says a put's refusal under the form", async () => {
    await signIn();
    harness.plane.seedOwnTrigger("ada@example.com", { name: "rerun-weekly-numbers", team: "core" });
    harness.plane.seedOwnTrigger("bob@example.com", { name: "bobs-rerun", team: "core" });
    (await waitFor(() => nav("Your triggers"), "the rail's item")).click();
    const row = await waitFor(() => rowOf("rerun-weekly-numbers"), "her rerun");
    expect(button("Edit", row)).toBeNull();

    (await seesButton("New")).click();
    const form = await waitFor(() => (theForm()?.querySelector("select") ? theForm() : null), "the form");
    type(fieldOf<HTMLInputElement>(form, "Name"), "bobs-rerun");
    type(fieldOf<HTMLTextAreaElement>(form, "What each run is asked"), "Go.");
    (await waitFor(() => enabled(button("Make it", form)), "Make it")).click();
    await waitFor(() => says("It was not made: core has a trigger called bobs-rerun already, and it is not yours; choose another name."), "the plane's refusal");
  });

  it("says what a refusal said, under the row", async () => {
    await signIn();
    harness.plane.seedOwnTrigger("ada@example.com", { name: "rerun-weekly-numbers", team: "core" });
    harness.plane.ownTriggersGitops = true;
    (await waitFor(() => nav("Your triggers"), "the rail's item")).click();
    button("Switch off", await waitFor(() => rowOf("rerun-weekly-numbers"), "her trigger"))!.click();
    await waitFor(() => says("It was not switched off: this plane is in gitops mode: a Trigger is a resource a repository holds"), "the refusal");
  });

  // Run now (troupe #1490): asked once more, then one run there and then, the row saying it
  // started; a second while it goes is refused with the run to open; off, there is none.
  it("runs one now, asked once more, and says the run going rather than start a second", async () => {
    await signIn();
    harness.plane.seedOwnTrigger("ada@example.com", {
      name: "rerun-weekly-numbers",
      team: "core",
      last_run: { fired_at: "2026-11-23T06:00:00Z", state: "done", session_id: "s-run-1" },
    });
    (await waitFor(() => nav("Your triggers"), "the rail's item")).click();
    const row = await waitFor(() => rowOf("rerun-weekly-numbers"), "her trigger");

    button("Run now", row)!.click();
    const asked = await waitFor(() => rowOf("rerun-weekly-numbers")?.querySelector<HTMLElement>('[role="group"]'), "Run now asked once more");
    expect(asked.textContent).toContain("Run “rerun-weekly-numbers” now? It is one run of it, as its schedule starts one, on your budget: up to $1.00 a run. Its schedule stays as it is.");
    button("Not now", asked)!.click();
    await waitFor(() => !rowOf("rerun-weekly-numbers")?.querySelector('[role="group"]'), "not run");
    expect(harness.plane.ownTriggerAudit.filter((a) => a.action === "trigger.own.run")).toEqual([]);

    button("Run now", rowOf("rerun-weekly-numbers"))!.click();
    button("Run now", await waitFor(() => rowOf("rerun-weekly-numbers")?.querySelector<HTMLElement>('[role="group"]'), "asked again"))!.click();
    await waitFor(() => rowOf("rerun-weekly-numbers")?.textContent?.includes("rerun-weekly-numbers started."), "it started");
    await waitFor(() => rowOf("rerun-weekly-numbers")?.textContent?.match(/Last ran \w{3} \d+ \w{3}, \d\d:\d\d UTC: running/), "the row's last run is this one");
    await seesButton("Open it", rowOf("rerun-weekly-numbers"));
    expect(harness.plane.ownTriggerAudit.filter((a) => a.action === "trigger.own.run").map((a) => [a.actor, a.subject])).toEqual([["ada@example.com", "core/rerun-weekly-numbers"]]);

    button("Run now", rowOf("rerun-weekly-numbers"))!.click();
    button("Run now", await waitFor(() => rowOf("rerun-weekly-numbers")?.querySelector<HTMLElement>('[role="group"]'), "asked a third time"))!.click();
    await waitFor(() => says("rerun-weekly-numbers did not start: a run of it is still going, and a trigger of yours runs one at a time."), "the run going");
    await seesButton("Open it", rowOf("rerun-weekly-numbers"));
    expect(harness.plane.ownTriggerAudit.filter((a) => a.action === "trigger.own.run")).toHaveLength(1);

    button("Switch off", rowOf("rerun-weekly-numbers"))!.click();
    await waitFor(() => rowOf("rerun-weekly-numbers")?.textContent?.includes("Off: it does not run until you switch it on"), "switched off");
    expect(button("Run now", rowOf("rerun-weekly-numbers"))).toBeNull();
  });

  // A run's record outlives its session (troupe #1536): the runs read how each ended, what
  // it published and its finish from the record, a link to an erased session is greyed and
  // says so, and Continue in the first session copies the record's note and opens it.
  it("lists its runs from their records, greys a link to an erased session, and continues in the first session", async () => {
    await signIn();
    const note = "A run of the trigger rerun-weekly-numbers, fired 2026-11-23T06:00:00Z by schedule, ended done.\nIt published the artifact art-weekly, version 4.\n\nsummary: the numbers are rebuilt\nran: build.exs\npassed: 42 rows\nunverified: none\nneeds: none";
    harness.plane.seedOwnTrigger("ada@example.com", {
      name: "rerun-weekly-numbers",
      team: "core",
      last_run: { fired_at: "2026-11-23T06:00:00Z", state: "done", outcome: "done", session_id: "s-run-1", session_erased: true },
      runs: [
        { id: "run-2", fired_at: "2026-11-23T06:00:00Z", state: "done", outcome: "done", reason: null, session_id: "s-run-1", session_erased: true, artifact_id: "art-weekly", artifact_version: 4, finish: { summary: "the numbers are rebuilt", ran: "build.exs", passed: "42 rows", unverified: "none", needs: "none" }, note },
        { id: "run-1", fired_at: "2026-11-16T06:00:00Z", state: "failed", outcome: "interrupted", reason: "no pod held its session before the run ended: the pod lost it", session_id: "s-run-0", session_erased: false, finish: null, note: "A run of the trigger rerun-weekly-numbers ended interrupted." },
      ],
    });
    let copied: string | null = null;
    Object.defineProperty(navigator, "clipboard", { configurable: true, value: { writeText: async (text: string) => void (copied = text) } });

    (await waitFor(() => nav("Your triggers"), "the rail's item")).click();
    const row = await waitFor(() => rowOf("rerun-weekly-numbers"), "her trigger");
    expect(button("Open the last run", row)).toBeNull();
    expect(row.textContent).toContain("Open the last run (erased)");
    expect(row.querySelector('[aria-disabled="true"]')?.textContent).toBe("Open the last run (erased)");

    button("Runs", row)!.click();
    const runs = await waitFor(() => rowOf("rerun-weekly-numbers")?.querySelector<HTMLElement>("ul.own-trigger-runs"), "its runs");
    const [first, second] = [...runs.querySelectorAll("li")];
    expect(first!.textContent).toContain("Mon 23 Nov, 06:00 UTC: finished. Published art-weekly, version 4.");
    expect(first!.textContent).toContain("Open its session (erased)");
    expect(first!.textContent).toContain("unverifiednone");
    expect(first!.textContent).toContain("summarythe numbers are rebuilt");
    expect(second!.textContent).toContain("interrupted: no pod held its session before the run ended: the pod lost it");
    await seesButton("Open its session", second);

    button("Continue in the first session", first)!.click();
    await waitFor(() => copied === note, "the record's note copied");
    await waitFor(() => !rowOf("rerun-weekly-numbers"), "the first session opened");
  });

  // What a run did is counted by Troupe and what it reports is the agent's: two headings.
  it("a run shows what it did and what the agent reported apart", async () => {
    await signIn();
    harness.plane.seedOwnTrigger("ada@example.com", {
      name: "forward-invoices",
      team: "core",
      runs: [
        {
          id: "run-1",
          fired_at: "2026-11-23T06:00:00Z",
          state: "done",
          outcome: "done",
          session_id: "s-run-1",
          problems: 1,
          actions: [
            { server: "mail", tool: "send", ok: 7, failed: 1, refused: 0, stopped: 0 },
            { server: "mail", tool: "search", ok: 1, failed: 0, refused: 0, stopped: 0 },
          ],
          finish: { summary: "I forwarded everything" },
        },
      ],
    });
    (await waitFor(() => nav("Your triggers"), "the rail's item")).click();
    const row = await waitFor(() => rowOf("forward-invoices"), "the trigger");
    button("Runs", row)!.click();
    const runs = await waitFor(() => rowOf("forward-invoices")?.querySelector<HTMLElement>("ul.own-trigger-runs"), "its runs");
    const text = runs.querySelector("li")!.textContent!;
    expect(text).toContain("finished with problems.");
    expect(text).toContain("What it did, counted by Troupemail: send 7 done, 1 failed; search 1 done");
    expect(text).toContain("What the agent reportedsummaryI forwarded everything");
  });

  it("on a plane from before them, says so and offers nothing", async () => {
    await signIn({ plane: { beforeOwnTriggers: true } });
    (await waitFor(() => nav("Your triggers"), "the rail's item")).click();
    await waitFor(() => says("This plane does not let you change your own triggers yet"), "the sentence");
    expect(button("Switch off")).toBeNull();
  });
});
