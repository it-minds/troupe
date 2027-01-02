// Runs and review: every run of the teams a person administers, with the repository and
// issue a GitHub run worked on, its state, its draft pull request and its CI rounds, and
// what it spent; a run's page with its record, a link to its session, and marking it read.
// Against the fake plane's `admin.runs.list` and `admin.run.review`, as both roles.

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { PEOPLE, button, field, freshBrowser, link, opener, says, sees, startFake, type, visit, waitFor } from "./support";
import type { FakeDeployment } from "./support";

let fake: FakeDeployment;

beforeEach(async () => {
  freshBrowser();
  fake = await startFake();
});

afterEach(async () => {
  close();
  await fake.stop();
});

const heading = (): string => document.querySelector("h1")?.textContent ?? "";
const rows = (): HTMLTableRowElement[] => [...document.querySelectorAll<HTMLTableRowElement>("table.runs tbody tr")];
const row = (trigger: string, fired: string): HTMLTableRowElement | null =>
  rows().find((r) => (r.cells[1]?.textContent ?? "").startsWith(trigger) && (r.cells[0]?.textContent ?? "").startsWith(fired)) ?? null;

const { open, close } = opener(() => fake);

describe("the runs", () => {
  it("lists every team's runs for a platform admin, with the repository, issue, pull request and spend", async () => {
    await open("#/runs");
    await waitFor(() => row("nightly-deps", "2026-10-15 03:00"), "the runs");
    expect(heading()).toBe("Runs and review");
    expect(rows().length).toBe(5);

    const fix = row("nightly-deps", "2026-10-15 03:00")!;
    await sees("example-org/widgets", fix);
    expect(link("#7", fix)!.href).toBe("https://github.example.com/example-org/widgets/issues/7");
    expect(link("#21", fix)!.href).toBe("https://github.example.com/example-org/widgets/pull/21");
    await sees("2 CI rounds, 1 red", fix);
    await sees("3.40", fix);
    expect(link("nightly-deps", fix)!.getAttribute("href")).toBe("#/triggers/core/nightly-deps");

    // A run that ended and nobody has read is said to be unread; one somebody read, by whom.
    await sees("not yet", () => row("nightly-deps", "2026-10-14 03:00"));
    await sees("failed", () => row("nightly-deps", "2026-10-14 03:00"));
    await sees("by dan@example.com", () => row("nightly-deps", "2026-10-13 03:00"));
    await sees("waiting on a person", () => row("weekly-digest", "2026-10-12 08:00"));

    type(field("Showing")!, "github");
    await waitFor(() => rows().length === 1, "only the GitHub run");
    type(field("Showing")!, "unread");
    await waitFor(() => rows().length === 3, "the unread runs");
    // A run whose prompt was never run is failed, and somebody has read it.
    type(field("Showing")!, "");
    // The team filter is drawn once the plane has said which teams there are, which can
    // come after the rows.
    type(await waitFor(() => field("Team"), "the team filter"), "design");
    await waitFor(() => rows().length === 1 && row("weekly-digest", "2026-10-12"), "design's run");
  });

  it("shows a team admin their own team's runs and nothing of another's", async () => {
    await open("#/runs", PEOPLE.bob);
    await waitFor(() => row("weekly-digest", "2026-10-12"), "design's run");
    expect(rows().length).toBe(1);
    expect(says("example-org/widgets")).toBe(false);

    // Nor another team's run by its address.
    visit("#/runs/run-fix-7");
    await waitFor(() => says("No such run"), "the refusal");
  });
});

describe("what a run did", () => {
  it("is a run done with problems where a call failed, counted, and found by its filter", async () => {
    await open("#/runs");
    const fix = await waitFor(() => row("nightly-deps", "2026-10-15 03:00"), "the run");
    await sees("done with problems", fix);
    await sees("10, 1 failed", fix);
    await sees("failed", () => row("nightly-deps", "2026-10-11 03:00"));

    type(field("Showing")!, "problems");
    await waitFor(() => rows().length === 1 && row("nightly-deps", "2026-10-15 03:00"), "the run with problems alone");
  });

  it("has the calls by server and tool on its page, and not the agent's finish", async () => {
    await open("#/runs/run-fix-7");
    await waitFor(() => document.querySelector("table.actions-counted"), "the calls");
    const cells = [...document.querySelectorAll("table.actions-counted tbody tr")].map((r) => r.textContent);
    expect(cells).toEqual(["trackercomment2100", "built-inshell6000", "built-inweb_fetch0010"]);
    expect(says("What the agent reported")).toBe(false);
  });

  it("says why a run whose prompt was never run failed", async () => {
    await open("#/runs/run-nightly-12");
    await sees("its prompt was never run: its session went to sleep before a turn started");
  });
});

describe("a run", () => {
  it("reads its record, links to its session, and is marked read", async () => {
    await open("#/runs/run-fix-7");
    await waitFor(() => says("On GitHub") && says("troupe/issue-7"), "the run's page");
    await sees("example-org/widgets");
    await sees("Widgets wobble");
    expect(link("core/nightly-deps")!.getAttribute("href")).toBe("#/triggers/core/nightly-deps");
    expect(link("#21")!.href).toBe("https://github.example.com/example-org/widgets/pull/21");
    await sees("test (ubuntu)");
    const rounds = [...document.querySelectorAll<HTMLTableRowElement>("table.rounds tbody tr")];
    expect(rounds.map((r) => (r.cells[2]?.textContent ?? "").replace(/[^a-z]/g, ""))).toEqual(["red", "green"]);

    const session = link("s-run-fix-7")!;
    expect(session.getAttribute("href")).toBe("#/sessions/s-run-fix-7");

    button("Mark it read")!.click();
    await waitFor(() => says("The run stops counting as unread"), "the preview");
    button("Mark it read")!.click();
    await waitFor(() => says("Recorded in the audit as run.review on s-run-fix-7"), "the audit's note");
    expect(fake.admin.runRows.find((r) => r.id === "run-fix-7")!.reviewed_by).toBe(PEOPLE.alice.subject);
    await waitFor(() => says(`by ${PEOPLE.alice.subject}`), "the run, read");
    expect(button("Mark it read")).toBeNull();

    // Its session link opens Sessions searched for it.
    session.click();
    await waitFor(() => heading() === "Sessions", "the sessions");
    expect((document.querySelector('input[aria-label="Search sessions"]') as HTMLInputElement).value).toBe("s-run-fix-7");
  });

  // A run's record outlives its session (troupe #1536): how it ended, why and what it
  // published are the record's, and the link to a session the sweep erased is greyed.
  it("reads how it ended from its record once its session is erased, the link greyed and saying so", async () => {
    const run = fake.admin.runRows.find((r) => r.id === "run-fix-7")!;
    Object.assign(run, { state: "failed", outcome: "interrupted", reason: "no pod held its session before the run ended: the pod lost it", ended_at: "2026-11-23T07:00:00Z", artifact_id: "art-weekly", artifact_version: 3, session_erased: true });
    await open("#/runs/run-fix-7");
    await waitFor(() => says("How it ended"), "the run's page");
    await sees("interrupted: no pod held its session before the run ended: the pod lost it");
    await sees("Published art-weekly, version 3");
    expect(link("s-run-fix-7")).toBeNull();
    const erased = document.querySelector<HTMLElement>('[aria-disabled="true"]')!;
    expect(erased.textContent).toBe("s-run-fix-7 · erased");
  });

  it("says a run that started no session has nothing on GitHub", async () => {
    await open("#/runs/run-nightly-13");
    await waitFor(() => says("none: it did not start one"), "the skipped run");
    await sees("the run names no repository");
    expect(button("Mark it read")).toBeNull();
  });
});
