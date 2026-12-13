// Sessions: every session an administrator may see, as `admin.sessions.list` describes it,
// one line a row (title or id, owner, agent, state, last active) and never what was said in
// it; searched, filtered and paged; the rest of the row (what it holds, whether it is
// pinned, GitHub, reruns asked) read in the session's sheet, which a row opens; erased from
// the sheet behind `admin.session.erase.preview`, typed by the session's own id.

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { PEOPLE, button, field, freshBrowser, opener, says, sees, seesButton, seesEnabled, seesField, startFake, type, waitFor } from "./support";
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
const sheet = (): HTMLElement | null => document.querySelector<HTMLElement>("aside.sheet");

const { open, close } = opener(() => fake);

/** Click a row's title and answer the session's sheet. */
async function openSheet(id: string): Promise<HTMLElement> {
  (await waitFor(() => button(id, row(id)!), `the row ${id}`)).click();
  return waitFor(() => sheet(), "the sheet");
}

/** The sheet's On GitHub field, once it says `text`. */
const onGitHub = (within: HTMLElement, text: string): Promise<HTMLElement> =>
  waitFor(() => [...within.querySelectorAll<HTMLElement>(".fields dd li")].find((li) => says(text, li)), `the repository ${text}`);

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
  it("lists every session a platform admin may see, newest first, one line each with owner, agent and state; what it holds and its pin are in its sheet", async () => {
    await open("#/sessions");
    await waitFor(() => row("s-7f3a9c21"), "the sessions");
    expect(rows()).toHaveLength(10);
    await sees("s-7f3a9c21", rows()[0]!);
    const pinned = row("s-7f3a9c22")!;
    await sees("Asleep", pinned);
    await sees("build", pinned);
    // The owner by name, as the plane's identity record has it, the subject on hover.
    expect(pinned.querySelector("td[title='dan@example.com']")?.textContent).toBe("Dan");
    expect(pinned.querySelectorAll("td")).toHaveLength(5);
    expect(says("pinned", pinned)).toBe(false);
    await sees("Metadata only");
    const opened = await openSheet("s-7f3a9c22");
    await sees("pinned by dan@example.com", opened);
    await sees("2.3 MiB", opened);
    await sees("171.7 MiB", opened);
  });

  // Whether the harness offered a session a rerun, when and what its owner answered
  // (troupe #1355), from the audit trail, in the sheet; a session never asked says no.
  it("says whether a session was offered a rerun, when, and what was answered", async () => {
    await open("#/sessions");
    const asked = await openSheet("s-7f3a9c21");
    await sees("Asked 2026-10-12 09:14 UTC about art-weekly: not now (2026-10-12 09:20 UTC)", asked);
    (await seesButton("Close", asked)).click();
    const askedFor = await openSheet("s-7f3a9c22");
    await sees("Asked for 2026-10-12 16:58 UTC about art-deals: not answered", askedFor);
    (await seesButton("Close", askedFor)).click();
    const never = await openSheet("s-7f3a9c23");
    await sees("Rerun asked", never);
    expect(says("Asked", never)).toBe(false);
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

  it("shows in the sheet what a session did on GitHub: its draft pull request as a link, or its branch, and that it stopped", async () => {
    await open("#/sessions");
    const fixed = await openSheet("s-7f3a9c24");
    const widgets = await onGitHub(fixed, "example-org/widgets");
    expect(widgets.querySelector<HTMLAnchorElement>("a[href]")?.getAttribute("href")).toBe("https://github.example.com/example-org/widgets/pull/7");
    await sees("#7", widgets);
    await sees("troupe/issue-7-fix-login", widgets);
    await sees("stopped after its red CI rounds", widgets);
    (await seesButton("Close", fixed)).click();
    const pushed = await openSheet("s-7f3a9c23");
    const gadgets = await onGitHub(pushed, "example-org/gadgets");
    await sees("9e8d7c6", gadgets);
    await sees("troupe/session-s-7f3a9c23", gadgets);
    expect(gadgets.querySelector("a[href]")).toBeNull();
  });

  // A session holding several repositories (troupe #1207): each listed in the sheet with
  // its own branch and last commit.
  it("lists every repository a session holds in its sheet", async () => {
    await open("#/sessions");
    const several = await openSheet("s-7f3a9c23");
    await onGitHub(several, "example-org/gadgets");
    const docs = await onGitHub(several, "example-org/docs");
    await sees("0b9a8f7", docs);
    (await seesButton("Close", several)).click();
    // None says so with a dash.
    const none = await openSheet("s-7f3a9c21");
    await waitFor(() => [...none.querySelectorAll(".fields > div")].find((d) => d.querySelector("dt")?.textContent === "On GitHub")?.querySelector("dd")?.textContent === "—", "no repository");
  });

  it("shows a team admin their own team's sessions and none of another's", async () => {
    await open("#/sessions", PEOPLE.bob);
    await waitFor(() => row("s-4b81d003"), "the design team's sessions");
    expect(rows()).toHaveLength(3);
    expect(row("s-7f3a9c21")).toBeNull();
  });

  it("erases a session from its sheet's menu behind what it holds and the forks that survive it, confirmed by its id in a modal", async () => {
    await open("#/sessions");
    await waitFor(() => row("s-7f3a9c22"), "the sessions");
    expect(button("Erase", row("s-7f3a9c22")!)).toBeNull();
    const opened = await openSheet("s-7f3a9c22");
    (await seesButton("More actions", opened)).click();
    (await seesButton("Erase", opened)).click();
    const modal = await waitFor(() => document.querySelector<HTMLElement>('.modal[role="dialog"]'), "the modal");
    await waitFor(() => says("What will happen", modal) && says("s-7f3a9c25", modal), "the preview, with the fork that survives");
    await sees("1 fork survives", modal);
    await sees("Its key is destroyed", modal);
    // The owner by name, from the preview's own answer.
    await sees("can recover what Dan's session said", modal);
    expect((await seesButton("Erase s-7f3a9c22", modal)).disabled).toBe(true);
    type(await seesField("Type s-7f3a9c22 to confirm", modal), "s-7f3a9c2");
    expect((await seesButton("Erase s-7f3a9c22", modal)).disabled).toBe(true);
    type(await seesField("Type s-7f3a9c22 to confirm", modal), "s-7f3a9c22");
    expect(fake.admin.sessions.find((s) => s.id === "s-7f3a9c22")!.state).toBe("dormant");
    (await seesEnabled("Erase s-7f3a9c22", modal)).click();

    await waitFor(() => says("Recorded in the audit as session.erase on s-7f3a9c22"), "the audit's note");
    expect(fake.admin.sessions.find((s) => s.id === "s-7f3a9c22")!.state).toBe("erased");
    await waitFor(() => row("s-7f3a9c22") === null && sheet() === null, "the list without it, the sheet closed");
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
  // agent at the plane; the parked one is moved from its sheet's menu; and narrowed to a
  // profile and an agent, every session there moves to another agent the profile offers,
  // the parked one asleep again.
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

    // Its sheet's menu moves this one session.
    const parkedSheet = await openSheet("s-7f3a9c26");
    (await seesButton("More actions", parkedSheet)).click();
    (await seesButton("Move to another agent", parkedSheet)).click();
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
