// A person's own triggers on the console (troupe #1235): Your triggers under Your sessions on
// Sessions' Mine, for a member as for an administrator, each saying whether it is on and
// when it runs next and how its last run went, with Switch off or on and Remove asked once
// more, and nobody else's; every call one the person's own client makes, never `admin.*`.
// An administrator's Triggers page marks a person's own as theirs.

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { PEOPLE, button, enabled, freshBrowser, opener, recordCalls, sees, startFake, type, waitFor } from "./support";
import type { FakeDeployment } from "./support";

let fake: FakeDeployment;
let restore: (() => void) | null = null;

beforeEach(async () => {
  freshBrowser();
  fake = await startFake();
});

afterEach(async () => {
  close();
  restore?.();
  restore = null;
  await fake.stop();
});

const { open, close } = opener(() => fake);
const section = (): HTMLElement | null => document.querySelector<HTMLElement>('[aria-label="Your triggers"]');
const rowOf = (name: string): HTMLTableRowElement | null => [...(section()?.querySelectorAll<HTMLTableRowElement>("tbody tr") ?? [])].find((r) => r.cells[0]?.textContent === name) ?? null;
const theForm = (): HTMLFormElement | null => section()?.querySelector<HTMLFormElement>("form.own-trigger-form") ?? null;
const fieldOf = <T extends Element>(form: HTMLElement, label: string): T => {
  const at = [...form.querySelectorAll("label")].find((l) => l.textContent === label)!;
  return form.querySelector<T>(`#${CSS.escape(at.htmlFor)}`)!;
};

describe("Your triggers", () => {
  it("lists a member's own, switches one off and removes it, through no administrative call", async () => {
    fake.plane.seedOwnTrigger(PEOPLE.carol.subject, {
      name: "rerun-icons-report",
      team: "core",
      last_run: { fired_at: "2026-11-23T06:00:00Z", state: "failed", session_id: "s-run" },
    });
    fake.plane.seedOwnTrigger(PEOPLE.alice.subject, { name: "alices-rerun", team: "core" });
    const recorded = recordCalls();
    restore = recorded.restore;
    await open("#/sessions/mine", PEOPLE.carol);

    const row = await waitFor(() => rowOf("rerun-icons-report"), "her trigger");
    expect(rowOf("alices-rerun")).toBeNull();
    expect(row.textContent).toMatch(/On, every Monday at 06:00 UTC; next \w{3} \d+ \w{3}, 06:00 UTC/);
    expect(row.textContent).toContain("Last ran Mon 23 Nov, 06:00 UTC: failed");
    expect(row.textContent).toContain("up to $1.00 a run, as you");

    button("Switch off", row)!.click();
    await sees("Off: it does not run until you switch it on", () => rowOf("rerun-icons-report"));
    expect(fake.admin.triggerRows.find((t) => t.name === "rerun-icons-report")?.enabled).toBe(false);

    button("Remove", rowOf("rerun-icons-report")!)!.click();
    const asked = await waitFor(() => rowOf("rerun-icons-report")?.querySelector<HTMLElement>('[role="group"]'), "Remove asked once more");
    expect(asked.textContent).toContain("This cannot be undone.");
    button("Remove", asked)!.click();
    await sees("No triggers of yours", section);
    expect(fake.admin.triggerRows.some((t) => t.name === "rerun-icons-report")).toBe(false);
    expect(fake.admin.audit.filter((a) => a.detail?.["via"] === "own").map((a) => [a.actor, a.action, a.subject_id])).toEqual([
      [PEOPLE.carol.subject, "trigger.put", "core/rerun-icons-report"],
      [PEOPLE.carol.subject, "trigger.delete", "core/rerun-icons-report"],
    ]);

    const methods = recorded.calls.filter((c) => c.url.startsWith(fake.plane.baseUrl)).map((c) => c.method).filter((m): m is string => m !== null);
    expect(methods).toEqual(expect.arrayContaining(["trigger.own.list", "trigger.own.disable", "trigger.own.delete"]));
    expect(methods.filter((m) => m.startsWith("admin.") && m !== "admin.teams.list")).toEqual([]);
  });

  it("puts a prompt of a member's own on a schedule, edits it, and says a refusal in the plane's words", async () => {
    fake.plane.seedOwnTrigger(PEOPLE.carol.subject, { name: "rerun-icons-report", team: "core" });
    const recorded = recordCalls();
    restore = recorded.restore;
    await open("#/sessions/mine", PEOPLE.carol);
    await waitFor(() => rowOf("rerun-icons-report"), "her rerun");
    expect(button("Edit", rowOf("rerun-icons-report")!)).toBeNull();

    button("New", section()!)!.click();
    const form = await waitFor(() => (theForm()?.querySelector("select") ? theForm() : null), "the form with the profiles");
    type(fieldOf<HTMLInputElement>(form, "Name"), "rerun-icons-report");
    type(fieldOf<HTMLTextAreaElement>(form, "What each run is asked"), "List the icons that changed this week.");
    (await waitFor(() => enabled(button("Make it", form)), "Make it")).click();
    await sees("It was not made: rerun-icons-report reruns a report a session of yours published", theForm);

    type(fieldOf<HTMLInputElement>(form, "Name"), "weekly-icons");
    type(fieldOf<HTMLInputElement>(form, "Budget of one run, in dollars"), "3");
    (await waitFor(() => enabled(button("Make it", form)), "Make it again")).click();
    const row = await waitFor(() => rowOf("weekly-icons"), "her new trigger");
    expect(row.textContent).toContain("up to $3.00 a run, as you");
    const made = fake.admin.triggerRows.find((t) => t.name === "weekly-icons")!;
    expect(made.prompt_template).toBe("List the icons that changed this week.");
    expect(made.terms?.["approvals"]).toBe("deny");
    // Its runs are temporary sessions unless she says otherwise (troupe #1536).
    expect(made.lifespan).toBe("throwaway");

    button("Edit", row)!.click();
    const edit = await waitFor(() => theForm(), "the form on it");
    expect(fieldOf<HTMLSelectElement>(edit, "How long a run's session lasts").value).toBe("throwaway");
    type(fieldOf<HTMLTextAreaElement>(edit, "What each run is asked"), "Only the new icons.");
    type(fieldOf<HTMLSelectElement>(edit, "How long a run's session lasts"), "persistent");
    button("Save", edit)!.click();
    await waitFor(() => !theForm(), "the form closed");
    expect(fake.admin.triggerRows.find((t) => t.name === "weekly-icons")?.prompt_template).toBe("Only the new icons.");
    expect(fake.admin.triggerRows.find((t) => t.name === "weekly-icons")?.lifespan).toBe("persistent");

    const methods = recorded.calls.filter((c) => c.url.startsWith(fake.plane.baseUrl)).map((c) => c.method).filter((m): m is string => m !== null);
    expect(methods).toEqual(expect.arrayContaining(["trigger.own.put", "profiles.list", "profile.get"]));
    expect(methods.filter((m) => m.startsWith("admin.") && m !== "admin.teams.list")).toEqual([]);
  });

  it("reads the last run from its record once its session is erased (troupe #1536)", async () => {
    fake.plane.seedOwnTrigger(PEOPLE.carol.subject, {
      name: "rerun-icons-report",
      team: "core",
      last_run: { fired_at: "2026-11-23T06:00:00Z", state: "failed", outcome: "interrupted", reason: "no pod held its session before the run ended: the pod lost it", session_id: "s-run", session_erased: true },
    });
    await open("#/sessions/mine", PEOPLE.carol);
    const row = await waitFor(() => rowOf("rerun-icons-report"), "her trigger");
    expect(row.textContent).toContain("Last ran Mon 23 Nov, 06:00 UTC: interrupted: no pod held its session before the run ended: the pod lost it");
    expect(row.textContent).toContain("its session erased, its record kept");
  });

  it("on a gitops plane, says what the refusal said beside the row", async () => {
    fake.admin.mode = "gitops";
    fake.plane.seedOwnTrigger(PEOPLE.carol.subject, { name: "rerun-icons-report", team: "core" });
    await open("#/sessions/mine", PEOPLE.carol);
    button("Switch off", await waitFor(() => rowOf("rerun-icons-report"), "her trigger"))!.click();
    await sees("It was not switched off: this plane is in gitops mode: a Trigger is a resource a repository holds", () => rowOf("rerun-icons-report"));
  });

  // Run now (troupe #1490): asked once more, then one run, as the person; a second while it
  // goes is refused in the plane's words beside the row.
  it("runs one now, asked once more, and says why a second does not start", async () => {
    fake.plane.seedOwnTrigger(PEOPLE.carol.subject, { name: "rerun-icons-report", team: "core" });
    const recorded = recordCalls();
    restore = recorded.restore;
    await open("#/sessions/mine", PEOPLE.carol);

    button("Run now", await waitFor(() => rowOf("rerun-icons-report"), "her trigger"))!.click();
    const asked = await waitFor(() => rowOf("rerun-icons-report")?.querySelector<HTMLElement>('[role="group"]'), "Run now asked once more");
    expect(asked.textContent).toContain("Run “rerun-icons-report” now? It is one run of it, as its schedule starts one, on your budget: up to $1.00 a run.");
    button("Run now", asked)!.click();
    await sees("rerun-icons-report started.");
    await waitFor(() => /Last ran \w{3} \d+ \w{3}, \d\d:\d\d UTC: running/.test(rowOf("rerun-icons-report")?.textContent ?? ""), "the row's last run is this one");

    button("Run now", rowOf("rerun-icons-report")!)!.click();
    button("Run now", await waitFor(() => rowOf("rerun-icons-report")?.querySelector<HTMLElement>('[role="group"]'), "asked again"))!.click();
    await sees("rerun-icons-report did not start: a run of it is still going, and a trigger of yours runs one at a time.", () => rowOf("rerun-icons-report"));

    expect(fake.admin.audit.filter((a) => a.action === "trigger.own.run").map((a) => [a.actor, a.subject_id])).toEqual([[PEOPLE.carol.subject, "core/rerun-icons-report"]]);
    const methods = recorded.calls.filter((c) => c.url.startsWith(fake.plane.baseUrl)).map((c) => c.method);
    expect(methods.filter((m) => m === "trigger.own.run")).toHaveLength(2);
    expect(methods.filter((m) => m?.startsWith("admin.") && m !== "admin.teams.list")).toEqual([]);
  });
});

describe("an administrator's Triggers page", () => {
  it("marks a person's own trigger as theirs, in the list and on its page", async () => {
    fake.plane.seedOwnTrigger(PEOPLE.carol.subject, { name: "rerun-icons-report", team: "core" });
    await open("#/triggers");
    const row = await waitFor(
      () => [...document.querySelectorAll<HTMLTableRowElement>("table.triggers tbody tr")].find((r) => r.cells[0]?.textContent === "rerun-icons-report") ?? null,
      "the own trigger on core's list",
    );
    expect(row.textContent).toContain("carol@example.com's own: it runs as them, on their budget, and is theirs to switch off or remove");
    const nightly = [...document.querySelectorAll<HTMLTableRowElement>("table.triggers tbody tr")].find((r) => r.cells[0]?.textContent === "nightly-deps");
    expect(nightly?.textContent).not.toContain("'s own");
  });
});

describe("Your triggers that act as you", () => {
  it("says what one acts as the person at, takes their yes and withdraws it", async () => {
    fake.plane.seedConnection(PEOPLE.carol.subject, { server: "mail", connected: true });
    fake.plane.seedOwnTrigger(PEOPLE.carol.subject, { name: "triage", team: "core", connections: ["mail"] });
    await open("#/sessions/mine", PEOPLE.carol);

    await sees("Mail (needs your yes)", () => rowOf("triage"));
    button("Give your yes", rowOf("triage")!)!.click();
    const asked = await waitFor(() => rowOf("triage")?.querySelector<HTMLElement>('[role="group"]'), "asked once more");
    expect(asked.textContent).toContain("Runs of this trigger will act as you at Mail");
    button("Yes", asked)!.click();
    await waitFor(() => rowOf("triage") && !rowOf("triage")!.textContent!.includes("needs your yes"), "the yes taken");

    button("Withdraw", rowOf("triage")!)!.click();
    await waitFor(() => rowOf("triage") && !rowOf("triage")!.textContent!.includes("act as you at"), "withdrawn");
  });
});
