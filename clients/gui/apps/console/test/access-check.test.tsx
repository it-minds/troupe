// Check access (troupe #1567): the page above the map's groups that answers which tools a set
// of sessions can reach, against one server, as the plane composes it (`admin.access.check`).
// The pickers, the one-line answer, the exceptions first, the sessions × tools grid, a row
// opening its session's sheet, the export (the answer verbatim as JSON, the grid with each
// row's toolkit version and hash as CSV) and the link, which carries the filter and the
// server. A session answered as of now where its last turn was asked is marked and never
// shown as its last turn.

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import type { AccessCheck } from "@troupe/client";
import { accessHref, parseAccess } from "../src/route";
import { evidenceCsv, evidenceJson, evidenceName, filterOf, idsOf, serversOffered } from "../src/views/AccessCheck";
import { PEOPLE, button, field, freshBrowser, link, opener, says, sees, seesButton, seesField, seesLink, startFake, type, waitFor } from "./support";
import type { FakeDeployment } from "./support";

let fake: FakeDeployment;
let copied: string[] = [];

beforeEach(async () => {
  freshBrowser();
  copied = [];
  Object.defineProperty(globalThis.navigator, "clipboard", {
    value: {
      writeText: async (text: string) => {
        copied.push(text);
      },
    },
    configurable: true,
  });
  fake = await startFake();
});

afterEach(async () => {
  close();
  await fake.stop();
});

const { open, close } = opener(() => fake);

const rows = (): HTMLTableRowElement[] => [...document.querySelectorAll<HTMLTableRowElement>("table.access-grid tbody tr")];
const row = (id: string): HTMLTableRowElement | null => rows().find((r) => says(id, r)) ?? null;
const columns = (): string[] => [...document.querySelectorAll<HTMLTableCellElement>("table.access-grid thead th")].map((th) => th.textContent ?? "");
const exceptions = (): HTMLLIElement[] => [...document.querySelectorAll<HTMLLIElement>("ul.exceptions li")];
const rail = (): HTMLElement => document.querySelector<HTMLElement>("nav.rail")!;
const answer = (): string => document.querySelector(".card.answer .answer-line")?.textContent ?? "";
/** A row's verdicts, the chips' words without their glyphs. */
const verdicts = (r: HTMLTableRowElement): string[] => [...r.querySelectorAll(".status.chip")].map((c) => (c.textContent ?? "").replace(/^[^\s]+\s/, "").trim());

/**
 * The page whole at an address: the answer is that question's and every list is in, so the
 * pickers offer their names, the server tabs are every server and Check asks. Every test
 * waits for this before it reads or picks: each read is its own and lands in any order.
 */
const whole = (at: string): Promise<Element> =>
  waitFor(() => {
    const page = document.querySelector<HTMLElement>('.access-check[aria-busy="false"]');
    return page && decodeURIComponent(page.dataset["question"] ?? "") === at ? page : null;
  }, `the page whole at ${at}`);
async function opened(at: string, who?: (typeof PEOPLE)[keyof typeof PEOPLE]): Promise<void> {
  await open(at, who);
  await whole(at);
}
/** Check asks the question; the page is whole again at the address it wrote. */
async function check(to: string): Promise<void> {
  await waitFor(() => button("Check")?.disabled === false, "Check enabled");
  button("Check")!.click();
  await waitFor(() => decodeURIComponent(globalThis.location.hash) === to, `the address ${to}`);
  await whole(to);
}
/** A picker picked from its list, once the list is in. */
async function pick(label: string, value: string): Promise<void> {
  const select = await seesField(label);
  await waitFor(() => select.querySelector(`option[value="${value}"]`), `${value} among ${label}`);
  type(select, value);
}

/** The fake's own answer, as the page is given it. */
async function planeAnswer(filter: Record<string, unknown>, server: string, as_of = "last_turn"): Promise<AccessCheck> {
  const reply = await fake.admin.call(PEOPLE.alice.subject, "admin.access.check", { filter, server, as_of });
  return (reply as { result: AccessCheck }).result;
}

describe("Check access", () => {
  it("is above the map's groups for an administrator, and reads the core team's sessions against jira: the answer, then the grid with a verdict a tool", async () => {
    await opened("#/access/team/core/server/jira");
    const entry = await waitFor(() => link("Check access", document.querySelector("nav.rail") ?? undefined), "the map's entry");
    expect(entry.getAttribute("aria-current")).toBe("page");
    // Above the groups, not within one.
    expect(entry.closest(".group")).toBeNull();
    expect(rail().querySelector(".top-slot + .group .screen")?.textContent).toBe("Look up");
    await waitFor(() => document.querySelector("h1")?.textContent === "Check access", "the page");
    await sees("5 sessions; of jira's 2 tools, 0 allowed for every session, 2 ask a person first in at least one, 0 refused in at least one");
    await waitFor(() => rows().length === 5, "the grid");
    expect(columns()).toEqual(["Session", "Agent", "Toolkit", "search_issues", "get_issue"]);
    const release = row("s-7f3a9c21")!;
    await sees("Release notes for 0.17", release);
    await sees("Alice", release);
    await sees("v2", release);
    expect(verdicts(release)).toEqual(["ask", "ask"]);
    // The server tabs: the harness's own first, then every server the sessions' toolkits carry, jira chosen.
    const tabs = [...document.querySelectorAll<HTMLButtonElement>('.server-tabs [role="tab"]')];
    expect(tabs.map((t) => t.textContent)).toEqual(["built-in tools", "jira", "wiki"]);
    expect(tabs.find((t) => t.textContent === "jira")?.getAttribute("aria-selected")).toBe("true");
    // The private session is named as unread, with the plane's reason, and is in no row.
    await sees("1 session the plane could not answer for");
    await sees("s-7f3a9c27");
    expect(row("s-7f3a9c27")).toBeNull();
  });

  it("puts the exceptions before the grid, marks a session behind the current toolkit, and narrows the grid to the sessions an exception names", async () => {
    await opened("#/access/team/core/server/jira");
    await waitFor(() => rows().length === 5, "the grid");
    await sees("Exceptions · 1");
    const [behind] = exceptions();
    await sees("Behind", behind!);
    await sees("2 sessions are last ran on toolkit v1, behind the current v2", behind!);
    // Before the grid in reading order.
    expect(behind!.compareDocumentPosition(document.querySelector("table.access-grid")!) & Node.DOCUMENT_POSITION_FOLLOWING).toBeTruthy();
    const flaky = row("s-7f3a9c22")!;
    await sees("v1", flaky);
    await sees("behind", flaky);
    expect(says("behind", row("s-7f3a9c21")!)).toBe(false);
    button("Show the 2", behind!)!.click();
    await waitFor(() => rows().length === 2, "the two behind");
    await sees("Showing 2 sessions of 5, those the exception names.");
    button("Show every session")!.click();
    await waitFor(() => rows().length === 5, "every session again");
  });

  it("shows a team admin their teams' sessions alone, with the sensitive one refused what its profile names, and links one session's exception to its sheet", async () => {
    await opened("#/access/server/jira", PEOPLE.bob);
    await waitFor(() => rows().length === 3, "the design team's sessions");
    expect(row("s-7f3a9c21")).toBeNull();
    await sees("3 sessions; of jira's 2 tools, 0 allowed for every session, 2 ask a person first in at least one, 2 refused in at least one");
    const notes = row("s-4b81d004")!;
    await sees("sensitive", notes);
    expect(verdicts(notes)).toEqual(["refused", "refused"]);
    await sees("Exceptions · 3");
    const kinds = exceptions().map((e) => e.querySelector(".chip")?.textContent);
    expect(kinds).toEqual(["Behind", "Sensitive", "Differs"]);
    const sensitive = exceptions()[1]!;
    await sees("1 session is sensitive; jira's search_issues, get_issue refused for them", sensitive);
    expect(link("Open session", sensitive)?.getAttribute("href")).toBe("#/sessions/s-4b81d004");
    // Differs says why, in the plane's words.
    await sees("1 session is answered differently from the profile's plain answer", exceptions()[2]!);
    await sees("1 sensitive", exceptions()[2]!);
  });

  it("opens a session's sheet when its row is clicked", async () => {
    await opened("#/access/team/core/server/jira");
    const release = await waitFor(() => row("s-7f3a9c21"), "the grid");
    expect(release.querySelector("a")?.getAttribute("href")).toBe("#/sessions/s-7f3a9c21");
    release.querySelector("td:nth-child(2)")!.dispatchEvent(new MouseEvent("click", { bubbles: true }));
    await waitFor(() => globalThis.location.hash === "#/sessions/s-7f3a9c21", "the sheet's address");
  });

  it("marks a session answered as of now where its last turn was asked, says why above the grid, and never shows now as its last turn", async () => {
    // Read-only too: s-7f3a9c26 has no recorded turn.
    await opened("#/access/team/core/state/all/server/jira");
    await waitFor(() => rows().length === 6, "the grid, read-only sessions too");
    const parked = row("s-7f3a9c26")!;
    await sees("now", parked);
    expect(parked.querySelector<HTMLElement>(".now")?.getAttribute("title")).toBe("the session has no recorded turn, so this is what it would get now");
    expect(says("now", row("s-7f3a9c21")!)).toBe(false);
    await sees("1 session answered as of now, not as of a last turn, and marked now in the Toolkit column: the session has no recorded turn, so this is what it would get now.");
    await sees("as of each session's last turn");
    // Asked as of now, nothing is marked: the whole answer is what each would get if it woke.
    type(await seesField("As of"), "now");
    await check("#/access/team/core/state/all/as_of/now/server/jira");
    await sees("as of now, if they woke");
    expect(rows().length).toBe(6);
    expect(says("answered as of now, not as of a last turn")).toBe(false);
    expect(says("behind")).toBe(false);
  });

  it("says when the toolkit does not list a server's tools, and offers a test call from the profile's page", async () => {
    await opened("#/access/team/core/server/wiki");
    await sees("the toolkit does not list wiki's tools and no rule or agent names one, so there is no tool to judge");
    await sees("The toolkit does not list every tool of wiki by name");
    expect(link("Test a call on dev")?.getAttribute("href")).toBe("#/profiles/dev");
    await seesLink("Test a call on ux");
    expect(columns()).toEqual(["Session", "Agent", "Toolkit"]);
  });

  it("writes the filter and the server into the address, which Copy link copies, and reads a pasted list of ids", async () => {
    await opened("#/access");
    await waitFor(() => rows().length > 0, "every session against the built-in tools");
    expect(answer()).toMatch(/^8 sessions; of the harness's 24 built-in tools, /);
    type(await seesField("Sessions of"), "team");
    await pick("Team", "core");
    type(await seesField("State"), "all");
    await check("#/access/team/core/state/all");
    expect(rows().length).toBe(6);
    (await seesButton("Copy link to this check")).click();
    await waitFor(() => copied.length === 1, "the link copied");
    expect(copied[0]).toContain("#/access/team/core/state/all");
    await seesButton("Link copied");
    // Nothing chosen is not a question: Check is disabled and the address stays.
    type(await seesField("Team"), "");
    const held = await seesButton("Check");
    await waitFor(() => held.disabled, "Check held");
    held.click();
    expect(globalThis.location.hash).toBe("#/access/team/core/state/all");
    await pick("Team", "core");
    // A pasted list, one a line or by commas, each once; the address joins them by commas,
    // and the state chosen before stays chosen.
    type(await seesField("Sessions of"), "ids");
    type(await seesField("Session ids"), "s-7f3a9c21\ns-4b81d003, s-7f3a9c21");
    await check("#/access/ids/s-7f3a9c21,s-4b81d003/state/all");
    expect(rows().length).toBe(2);
    // The same question in another order is the same address.
    expect(accessHref(parseAccess(["server", "jira", "team", "core"]))).toBe("#/access/team/core/server/jira");
    expect(parseAccess(["ids", "a,b", "state", "all", "as_of", "now", "server", "jira"])).toEqual({ by: "ids", value: "a,b", state: "all", asOf: "now", server: "jira" });
    expect(parseAccess(["state", "nonsense", "as_of", "yesterday"])).toEqual({ by: "everyone", value: "", state: "active_asleep", asOf: "last_turn", server: "built_in" });
    expect(filterOf(parseAccess(["ids", "a,b"]))).toEqual({ state: "active_asleep", session_ids: ["a", "b"] });
    expect(idsOf(" a\n b, a ,,c ")).toEqual(["a", "b", "c"]);
  });

  it("exports the answer verbatim as JSON and the grid as CSV with each row's toolkit version and hash under what was read", async () => {
    const given = await planeAnswer({ team: "core" }, "jira");
    expect(JSON.parse(evidenceJson(given))).toEqual(given);
    const csv = evidenceCsv(given).split("\n");
    expect(csv[0]).toBe("# server,jira");
    expect(csv[1]).toBe("# as_of,last_turn");
    expect(csv[2]).toBe(`# read_at,${given.read.at}`);
    expect(csv.filter((l) => l.startsWith("# profile,")).map((l) => l.split(",").slice(0, 2).join(","))).toEqual(["# profile,dev", "# profile,ux"]);
    const header = csv.findIndex((l) => l.startsWith("session_id,"));
    expect(csv[header]).toBe("session_id,title,owner,profile,agent,as_of,reason,toolkit_version,toolkit_hash,toolkit_standing,sensitive,search_issues,get_issue");
    expect(csv[header + 1]).toBe("s-7f3a9c21,Release notes for 0.17,alice@example.com,dev,build,last_turn,,2,sha256:5d1c0b7e,current,false,ask,ask");
    expect(csv).toContain("s-7f3a9c22,Flaky test in the gadgets build,dan@example.com,dev,build,last_turn,,1,sha256:9b2f41aa,behind,false,ask,ask");
    expect(evidenceName(given, "csv")).toMatch(/^access-check-jira-\d{12}\.csv$/);
    // A cell with a comma is quoted.
    const quoted = evidenceCsv({ ...given, sessions: [{ ...given.sessions[0]!, title: 'Notes, "final"' }] });
    expect(quoted).toContain('s-7f3a9c21,"Notes, ""final""",alice@example.com');

    // The buttons hand the browser each file by name.
    const saved: Array<{ name: string; type: string }> = [];
    const createObjectURL = (blob: Blob): string => {
      saved.push({ name: "", type: blob.type });
      return "blob:evidence";
    };
    Object.defineProperty(URL, "createObjectURL", { value: createObjectURL, configurable: true });
    Object.defineProperty(URL, "revokeObjectURL", { value: () => undefined, configurable: true });
    const click = HTMLAnchorElement.prototype.click;
    HTMLAnchorElement.prototype.click = function (this: HTMLAnchorElement) {
      saved[saved.length - 1]!.name = this.download;
    };
    try {
      await opened("#/access/team/core/server/jira");
      (await seesButton("Export JSON")).click();
      (await seesButton("Export CSV")).click();
      await waitFor(() => saved.length === 2, "the two files");
      expect(saved.map((s) => s.type)).toEqual(["application/json", "text/csv"]);
      expect(saved[0]!.name).toMatch(/^access-check-jira-\d{12}\.json$/);
      expect(saved[1]!.name).toMatch(/^access-check-jira-\d{12}\.csv$/);
    } finally {
      HTMLAnchorElement.prototype.click = click;
    }
  });

  it("offers the servers of the chosen profiles' toolkits beside the harness's own, and keeps a server a link asked for", () => {
    const channels = [
      { channel: "stable", current: { channel: "stable", version: 2, hash: "h", summary: { mcp_servers: ["jira", "wiki"] }, published_at: null, published_by: null, retired_at: null }, followers: ["dev", "ux"], gitops: null },
      { channel: "canary", current: { channel: "canary", version: 1, hash: "h", summary: { mcp_servers: ["tracker"] }, published_at: null, published_by: null, retired_at: null }, followers: ["heavy"], gitops: null },
    ];
    expect(serversOffered(channels, null, "built_in")).toEqual(["built_in", "jira", "tracker", "wiki"]);
    expect(serversOffered(channels, [{ name: "heavy", channel: "canary" }], "built_in")).toEqual(["built_in", "tracker"]);
    expect(serversOffered(channels, [{ name: "dev", channel: null }], "gone")).toEqual(["built_in", "jira", "wiki", "gone"]);
  });

  it("is not a member's: the entry is not drawn, and the address opens their sessions and says so", async () => {
    await open("#/access", PEOPLE.carol);
    await waitFor(() => document.querySelector("h1")?.textContent === "Sessions", "their sessions");
    expect(link("Check access", rail())).toBeNull();
    await sees("That page is for administrators.");
  });

  it("is reached from a screen for the plane's coverage: the page calls admin.access.check and nothing else of the plane's", async () => {
    const calls: string[] = [];
    const original = globalThis.fetch;
    globalThis.fetch = (input: RequestInfo | URL, init?: RequestInit) => {
      if (typeof init?.body === "string") {
        try {
          const m = (JSON.parse(init.body) as { method?: unknown }).method;
          if (typeof m === "string") calls.push(m);
        } catch {
          // The provider's form body.
        }
      }
      return original(input, init);
    };
    try {
      await opened("#/access/team/core/server/jira");
      await waitFor(() => rows().length === 5, "the grid");
      expect(calls).toContain("admin.access.check");
      expect(calls.filter((m) => m.startsWith("admin."))).toEqual(expect.arrayContaining(["admin.access.check", "admin.bundle.channels", "admin.teams.list", "admin.profiles.list"]));
      expect(calls).not.toContain("admin.session.access");
    } finally {
      globalThis.fetch = original;
    }
  });

  // The pickers' words are their labels, and nothing named is taken from the mockup's organisation.
  it("names its pickers by their labels, with a person asked for by subject", async () => {
    await opened("#/access");
    type(await seesField("Sessions of"), "owner");
    const person = await seesField("Person");
    expect(person.getAttribute("aria-describedby")).toBeTruthy();
    await sees("Their subject, as Sessions lists the owner.");
    type(person, "dan@example.com");
    await check("#/access/owner/dan@example.com");
    expect(rows().length).toBe(2);
    await sees("s-7f3a9c22");
    await sees("s-7f3a9c25");
    expect(field("Team")).toBeNull();
  });
});
