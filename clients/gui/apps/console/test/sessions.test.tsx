// Sessions: every session an administrator may see, as `admin.sessions.list` describes it
// (owner, profile, state, what it holds, whether it is pinned) and never what was said in
// it; searched, filtered and paged; and erased behind `admin.session.erase.preview`, typed
// by the session's own id.

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { PEOPLE, button, field, freshBrowser, opener, says, sees, seesButton, startFake, type, waitFor } from "./support";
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

const rows = (): HTMLTableRowElement[] => [...document.querySelectorAll<HTMLTableRowElement>("table.sessions tbody tr")];
const row = (id: string): HTMLTableRowElement | null => rows().find((r) => says(id, r)) ?? null;

const { open, close } = opener(() => fake);

/** The move's To, once it lists `agent` among those the profile offers. */
/** A filter's select once it offers `value`, which a read of its own fills in. */
const offers = (label: string, value: string): Promise<HTMLSelectElement> =>
  waitFor(() => {
    const select = field(label) as HTMLSelectElement | null;
    return select && [...select.options].some((o) => o.value === value) ? select : null;
  }, `the ${label} filter offering ${value}`);

const offering = (agent: string): Promise<HTMLSelectElement> =>
  waitFor(() => {
    const select = field("To") as HTMLSelectElement | null;
    return select && [...select.options].some((o) => o.value === agent) ? select : null;
  }, `the agents offered, ${agent} among them`);

describe("sessions", () => {
  it("lists every session a platform admin may see, newest first, with owner, profile, state, size and pin", async () => {
    await open("#/sessions");
    await waitFor(() => row("s-7f3a9c21"), "the sessions");
    expect(rows()).toHaveLength(10);
    await sees("s-7f3a9c21", rows()[0]!);
    const pinned = row("s-7f3a9c22")!;
    await sees("dan@example.com", pinned);
    await sees("Asleep", pinned);
    await sees("pinned by dan@example.com", pinned);
    // The owner by name, as the plane's identity record has it, the subject on hover.
    expect(pinned.querySelector("td[title='dan@example.com']")?.textContent).toBe("Dan");
    await sees("171.7 MiB", () => row("s-7f3a9c21"));
    await sees("Metadata only");
  });

  // Whether the harness offered a session a rerun, when and what its owner answered
  // (troupe #1355), from the audit trail; a session never asked says no.
  it("says whether a session was offered a rerun, when, and what was answered", async () => {
    await open("#/sessions");
    await waitFor(() => row("s-7f3a9c21"), "the sessions");
    await sees("asked 2026-10-12 · not now", row("s-7f3a9c21")!);
    await sees("asked for 2026-10-12 · not answered", row("s-7f3a9c22")!);
    const cell = [...row("s-7f3a9c21")!.querySelectorAll("td span")].find((e) => e.textContent === "asked 2026-10-12 · not now");
    expect(cell?.getAttribute("title")).toBe("Asked 2026-10-12 09:14 UTC about art-weekly: not now (2026-10-12 09:20 UTC)");
    expect(says("asked", row("s-7f3a9c23")!)).toBe(false);
  });

  // A running pod session whose last turn read an older version of its memory
  // than the one in force is marked; one that read the version in force is not.
  it("marks a running session whose last turn read memory older than the version in force", async () => {
    await open("#/sessions");
    await waitFor(() => row("s-7f3a9c21"), "the sessions");
    await sees("memory: behind", row("s-7f3a9c21")!);
    expect(says("memory: behind", row("s-7f3a9c23")!)).toBe(false);
  });

  it("searches, filters by state and profile at the plane, and says what to do when nothing matches", async () => {
    await open("#/sessions");
    await waitFor(() => row("s-7f3a9c21"), "the sessions");
    type(field("State")!, "dormant");
    await waitFor(() => rows().length === 5, "the dormant sessions");
    type(await offers("Profile", "ux"), "ux");
    await waitFor(() => rows().length === 3 && row("s-7f3a9c27") !== null, "the dormant sessions on ux");
    type(document.querySelector<HTMLInputElement>('[aria-label="Search sessions"]')!, "fay@");
    await waitFor(() => rows().length === 1 && row("s-4b81d004") !== null, "the search");
    type(document.querySelector<HTMLInputElement>('[aria-label="Search sessions"]')!, "nobody-at-all");
    await waitFor(() => says('No session matches "nobody-at-all"'), "the empty search");
  });

  it("shows what a session did on GitHub: its draft pull request as a link, or its branch, and that it stopped", async () => {
    await open("#/sessions");
    await waitFor(() => row("s-7f3a9c24"), "the sessions");
    const fixed = row("s-7f3a9c24")!;
    const link = fixed.querySelector<HTMLAnchorElement>("a[href]")!;
    expect(link.getAttribute("href")).toBe("https://github.example.com/example-org/widgets/pull/7");
    await sees("#7", fixed);
    await sees("troupe/issue-7-fix-login", fixed);
    await sees("stopped after its red CI rounds", fixed);
    const pushed = row("s-7f3a9c23")!;
    await sees("9e8d7c6", pushed);
    await sees("troupe/session-s-7f3a9c23", pushed);
    expect(pushed.querySelector("a[href]")).toBeNull();
    await sees("—", () => row("s-7f3a9c21"));
  });

  // A session holding several repositories (troupe #1207): the first in the row, every
  // other one under "+N more", each with its own branch and last commit.
  it("shows every repository a session holds, the first in the row and the rest under +N more", async () => {
    await open("#/sessions");
    await waitFor(() => row("s-7f3a9c23"), "the sessions");
    const several = row("s-7f3a9c23")!;
    await sees("example-org/gadgets", several);
    await sees("+1 more", several);
    const more = several.querySelector("details")!;
    expect(more.querySelector("summary")!.textContent).not.toContain("example-org/docs");
    await sees("example-org/docs", several);
    await sees("0b9a8f7", several);
    // One repository and nothing pushed says so, with no +N.
    const one = row("s-7f3a9c24")!;
    await sees("example-org/widgets", one);
    expect(says("more", one)).toBe(false);
  });

  it("shows a team admin their own team's sessions and none of another's", async () => {
    await open("#/sessions", PEOPLE.bob);
    await waitFor(() => row("s-4b81d003"), "the design team's sessions");
    expect(rows()).toHaveLength(3);
    expect(row("s-7f3a9c21")).toBeNull();
  });

  it("erases a session behind what it holds and the forks that survive it, confirmed by its id", async () => {
    await open("#/sessions");
    await waitFor(() => row("s-7f3a9c22"), "the sessions");
    button("Erase", row("s-7f3a9c22")!)!.click();
    await waitFor(() => says("What will happen") && says("s-7f3a9c25"), "the preview, with the fork that survives");
    await sees("1 fork survives");
    await sees("Its key is destroyed");
    // The owner by name, from the preview's own answer.
    await sees("can recover what Dan's session said");
    expect((await seesButton("Erase s-7f3a9c22")).disabled).toBe(true);
    type(field("Type s-7f3a9c22 to confirm")!, "s-7f3a9c2");
    expect((await seesButton("Erase s-7f3a9c22")).disabled).toBe(true);
    type(field("Type s-7f3a9c22 to confirm")!, "s-7f3a9c22");
    await waitFor(() => !button("Erase s-7f3a9c22")!.disabled, "the confirmation");
    expect(fake.admin.sessions.find((s) => s.id === "s-7f3a9c22")!.state).toBe("dormant");
    button("Erase s-7f3a9c22")!.click();

    await waitFor(() => says("Recorded in the audit as session.erase on s-7f3a9c22"), "the audit's note");
    expect(fake.admin.sessions.find((s) => s.id === "s-7f3a9c22")!.state).toBe("erased");
    await waitFor(() => row("s-7f3a9c22") === null, "the list without it");
    await waitFor(() => row("s-7f3a9c25"), "the session left in the list");
  });

  it("pages through more sessions than one page holds", async () => {
    for (let i = 0; i < 30; i++) {
      fake.admin.sessions.push({ ...fake.admin.sessions[0]!, id: `s-extra-${String(i).padStart(2, "0")}`, last_active_at: `2026-10-01T00:${String(i).padStart(2, "0")}:00Z` });
    }
    await open("#/sessions");
    await waitFor(() => row("s-7f3a9c21"), "the sessions");
    expect(rows()).toHaveLength(25);
    await sees("1–25 of 40");
    button("Next")!.click();
    await waitFor(() => says("26–40 of 40"), "the second page");
    expect(rows()).toHaveLength(15);
  });
  // A session parked because its pod would not run it as its agent (troupe #1267): each row
  // says the agent it runs as, the parked one that its agent is gone; the list narrows by
  // agent at the plane; and narrowed to a profile and an agent, every session there moves to
  // another agent the profile offers, the parked one asleep again.
  it("says each session's agent, narrows by agent, and moves a profile's sessions off a gone one", async () => {
    await open("#/sessions");
    await waitFor(() => row("s-7f3a9c26"), "the sessions");
    const parked = row("s-7f3a9c26")!;
    await sees("pr-reviewer", parked);
    await sees("its agent is gone", parked);
    await sees("build", () => row("s-7f3a9c21"));
    expect(says("its agent is gone", row("s-7f3a9c21")!)).toBe(false);

    type(field("Agent")!, "pr-reviewer");
    await waitFor(() => rows().length === 1 && row("s-7f3a9c26") !== null, "the sessions running as pr-reviewer");
    type(field("Agent")!, "");
    await waitFor(() => rows().length === 10, "every session again");

    // Its row's Move moves this one session.
    button("Move", row("s-7f3a9c26")!)!.click();
    await waitFor(() => says("s-7f3a9c26 ran as pr-reviewer, which dev no longer offers"), "the move of one");
    type(await offering("build"), "build");
    (await seesButton("Move s-7f3a9c26 to build")).click();

    await waitFor(() => says("Moved to build."), "what it did");
    const moved = fake.admin.sessions.find((s) => s.id === "s-7f3a9c26")!;
    expect(moved.state).toBe("dormant");
    expect(moved.agent).toBe("build");
    expect(fake.admin.audit.filter((a) => a.action === "session.agent.set" && a.subject_id === "s-7f3a9c26")).toHaveLength(1);
    await waitFor(() => !says("its agent is gone", row("s-7f3a9c26")!), "the row asleep again");
  });

  it("moves every session on a profile running as one agent, narrowed to both", async () => {
    fake.admin.sessions.push({ ...fake.admin.sessions.find((s) => s.id === "s-7f3a9c22")!, id: "s-renamed-1", agent: "pr-reviewer", pinned: false });
    await open("#/sessions");
    await waitFor(() => row("s-7f3a9c26"), "the sessions");
    // The profiles are a read of their own, answered after the sessions as often as not: a
    // select set to a profile it does not offer yet stays on "any", so the option is waited for.
    type(await offers("Profile", "dev"), "dev");
    type(field("Agent")!, "pr-reviewer");
    await waitFor(() => rows().length === 2 && says("Move every session on dev running as pr-reviewer"), "the move, narrowed");
    type(await offering("build"), "build");
    (await seesButton("Move them to build")).click();

    await waitFor(() => says("2 sessions on dev moved from pr-reviewer to build."), "what it did");
    for (const id of ["s-7f3a9c26", "s-renamed-1"]) {
      expect(fake.admin.sessions.find((s) => s.id === id)!.agent).toBe("build");
      expect(fake.admin.audit.some((a) => a.action === "session.agent.set" && a.subject_id === id && (a.detail as { via?: string }).via === "bulk")).toBe(true);
    }
    await waitFor(() => says("No session matches these filters"), "none left running as pr-reviewer");
  });
});
