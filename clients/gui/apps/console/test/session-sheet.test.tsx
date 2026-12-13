// A session's sheet (troupe #1566): opened from its row while the list stays put, with the
// chain it runs on and four tabs. Access is `admin.session.access` drawn: the sentence, the
// sensitive note, the tools with a verdict each, the seven layers of the tool picked with
// the one that refused it, read as of the last turn or as of now and never calling now the
// turn; Test a call opens the tool-call form on the picked server and tool; Export evidence
// hands over the answer verbatim and a printable page. Activity is the audit's rows about
// the session in words, the MCP calls among them; Cost says what the plane tells, which is
// nothing per session. Erase moved into the sheet's menu and confirms in a modal.

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import type { SessionAccess } from "@troupe/client";
import { exampleMcpCalls } from "../../../packages/client/test/support/admin.js";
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

const { open, close } = opener(() => fake);

const row = (id: string): HTMLTableRowElement | null => [...document.querySelectorAll<HTMLTableRowElement>("table.sessions tbody tr")].find((r) => says(id, r)) ?? null;
const sheet = (): HTMLElement | null => document.querySelector<HTMLElement>("aside.sheet");
const chain = (): HTMLElement | null => sheet()?.querySelector<HTMLElement>('nav[aria-label="Where it runs"]') ?? null;
const trace = (): HTMLElement | null => sheet()?.querySelector<HTMLElement>(".trace") ?? null;

/** Open the sessions list as `who`, click the row's title, and answer the sheet. */
async function openSheet(id: string, who: { subject: string; name: string } = PEOPLE.alice): Promise<HTMLElement> {
  await open("#/sessions", who);
  (await waitFor(() => button(id, row(id)!), `the row ${id}`)).click();
  return waitFor(() => sheet(), "the sheet");
}

/** Open the sheet's Access tab and wait for the plane's sentence. */
async function openAccess(id: string, who: { subject: string; name: string } = PEOPLE.alice): Promise<HTMLElement> {
  const open_ = await openSheet(id, who);
  (await seesButton("Access", open_)).click();
  await sees("this session can call", open_);
  return open_;
}

describe("the session sheet", () => {
  it("opens from a row while the list stays put, with the session's id, state, owner and the chain it runs on", async () => {
    const s = await openSheet("s-7f3a9c21");
    await sees("s-7f3a9c21", s);
    await sees("Active", s);
    await sees("Alice", s);
    await sees("last turn 2026-10-13 08:52 UTC", s);
    // The list is still there, the opened row marked.
    await waitFor(() => row("s-7f3a9c21")?.getAttribute("aria-selected") === "true", "the row marked as opened");
    await waitFor(() => row("s-7f3a9c22"), "the other rows");
    // The chain: agent, profile, toolkit at the last turn with its standing, pod, host, each linked.
    const c = await waitFor(chain, "the chain");
    await sees("build", c);
    await sees("dev", c);
    await sees("v2", c);
    await sees("current", c);
    await sees("troupe-w-dev-0", c);
    await sees("a cluster node", c);
    expect([...c.querySelectorAll<HTMLAnchorElement>("a.step")].map((a) => a.getAttribute("href"))).toEqual(["#/profiles/dev", "#/profiles/dev", "#/bundles/stable/2", "#/pods", "#/pods"]);
    // Summary is the row in words.
    await sees("171.7 MiB", s);
    await sees("behind: its last turn read an older version", s);
    await sees("Asked 2026-10-12 09:14 UTC about art-weekly: not now (2026-10-12 09:20 UTC)", s);
    (await seesButton("Close", s)).click();
    await waitFor(() => sheet() === null, "the sheet closed");
  });

  it("says a toolkit behind the channel's current, and as of now with why where the row records no turn", async () => {
    const behind = await openSheet("s-7f3a9c22");
    await sees("v1", await waitFor(chain, "the chain"));
    await sees("behind the channel's current", behind);
    expect(chain()!.querySelector('a[href="#/bundles/stable/1"]')).not.toBeNull();
    (await seesButton("Close", behind)).click();
    const none = await openSheet("s-7f3a9c26");
    await sees("as of now", await waitFor(chain, "the chain"));
    await sees("no turn on a pod recorded; its next turn loads the channel's current version", none);
    await sees("no pod holds it", none);
  });

  it("draws the plane's access answer: the sentence, the sensitive note, a verdict per tool, and the layer that refused the tool picked", async () => {
    const s = await openAccess("s-7f3a9c21");
    await sees("As build, this session can call 2 MCP servers: 2 tools allowed, 5 ask first, 2 refused.", s);
    await sees("Read as of the last turn, 2026-10-13 08:52 UTC.", s);
    await sees("Not sensitive. If it turns sensitive, web_fetch, jira.create_issue become refused.", s);
    await sees("No person's own rules apply on a pod", s);
    await sees("2 servers: jira (2 tools listed), wiki (lists none by name, so its tools are learnt by a call).", s);
    // The verdicts, in the status colours.
    const chips = [...s.querySelectorAll("table.tools .status.chip")].map((c) => c.className.replace("status chip ", ""));
    expect(chips.filter((c) => c === "running")).toHaveLength(2);
    expect(chips.filter((c) => c === "waiting")).toHaveLength(5);
    expect(chips.filter((c) => c === "denied")).toHaveLength(2);
    await sees("the toolkit's tool list leaves it out", s);
    await sees("deny shell", s);

    (await seesButton("jira · create_issue", s)).click();
    const t = await waitFor(trace, "the trace");
    await sees("Why: jira · create_issue", s);
    const layers = [...t.querySelectorAll("li.layer")];
    expect(layers.map((l) => l.querySelector("b")?.textContent)).toEqual([
      "1 Server in toolkit",
      "2 Toolkit tool list",
      "3 Network reach",
      "4 Identity",
      "5 Agent permission",
      "6 Rules",
      "7 Sensitive state",
    ]);
    expect(layers.filter((l) => l.classList.contains("no")).map((l) => l.querySelector("b")?.textContent)).toEqual(["2 Toolkit tool list"]);
    await sees("not in the list of jira's tools", t);
    await sees("The strictest layer wins. Read for toolkit v2 (sha256:5d1c0b7e), profile dev generation 1, at", t);
    // The sources link to the pages they name.
    expect(t.querySelector('a.provenance[href="#/bundles/stable/2"]')).not.toBeNull();
    expect(t.querySelector('a.provenance[href="#/profiles/dev"]')).not.toBeNull();
  });

  it("reads as of now on the switch, and says so where the plane answered now for a last turn it has no record of", async () => {
    const s = await openAccess("s-7f3a9c21");
    (await seesButton("As of now", s)).click();
    await sees("Read as of now: what the session would get at its next turn.", s);
    (await seesButton("Close", s)).click();
    const none = await openAccess("s-7f3a9c26");
    await sees("Read as of now, not as of the last turn: the session has no recorded turn, so this is what it would get now.", none);
    expect(says("Read as of the last turn", none)).toBe(false);
  });

  it("refuses a sensitive session's tools at the seventh layer, and says since when", async () => {
    fake.admin.sessions.find((x) => x.id === "s-7f3a9c21")!.sensitive = { at: "2026-10-13T08:00:00Z", by: "alice@example.com", how: "person" };
    const s = await openAccess("s-7f3a9c21");
    await sees("Sensitive since 2026-10-13 08:00 UTC, marked by alice@example.com. Refused for it: web_fetch, jira.create_issue.", s);
    await sees("refused since the session turned sensitive", s);
    (await seesButton("built in · web_fetch", s)).click();
    const t = await waitFor(trace, "the trace");
    expect([...t.querySelectorAll("li.layer.no b")].map((b) => b.textContent)).toEqual(["7 Sensitive state"]);
    await sees("refused: the session is sensitive", t);
  });

  it("exports the plane's answer verbatim as JSON and opens a printable page of the table", async () => {
    const clicks: HTMLAnchorElement[] = [];
    const written: string[] = [];
    const click = HTMLAnchorElement.prototype.click;
    const openWindow = globalThis.open;
    HTMLAnchorElement.prototype.click = function (this: HTMLAnchorElement) {
      clicks.push(this);
    };
    globalThis.open = (() => ({ document: { write: (html: string) => written.push(html), close: () => undefined } })) as unknown as typeof globalThis.open;
    try {
      const s = await openAccess("s-7f3a9c21");
      (await seesButton("Export evidence", s)).click();
      await waitFor(() => clicks.length === 1 && written.length === 1, "the download and the page");
      const link = clicks[0]!;
      expect(link.download).toBe("session-s-7f3a9c21-access-last_turn.json");
      expect(link.href.startsWith("data:application/json;charset=utf-8,")).toBe(true);
      const exported = JSON.parse(decodeURIComponent(link.href.slice("data:application/json;charset=utf-8,".length))) as SessionAccess;
      const answer = (await fake.admin.call(PEOPLE.alice.subject, "admin.session.access", { session_id: "s-7f3a9c21", as_of: "last_turn" })) as { result: SessionAccess };
      // Verbatim: the plane's answer, down to its layers; only the time of reading differs.
      expect({ ...exported, read: { ...exported.read, at: null } }).toEqual({ ...answer.result, read: { ...answer.result.read, at: null } });
      expect(written[0]).toContain("<title>s-7f3a9c21: access as of last_turn</title>");
      expect(written[0]).toContain("jira · create_issue");
      expect(written[0]).toContain("the toolkit&#39;s tool list leaves it out");
    } finally {
      HTMLAnchorElement.prototype.click = click;
      globalThis.open = openWindow;
    }
  });

  it("opens the tool-call form on the picked server and tool, for a platform admin alone", async () => {
    const s = await openAccess("s-7f3a9c21");
    (await seesButton("jira · get_issue", s)).click();
    (await seesButton("Test a call", s)).click();
    const form = await waitFor(() => s.querySelector<HTMLElement>('section[aria-label="Call a tool"]'), "the call form");
    expect((await seesField("Server", form)).value).toBe("jira");
    (await seesEnabled("List jira's tools", form)).click();
    await waitFor(() => (field("Tool", form) as HTMLSelectElement | null)?.value === "get_issue", "the picked tool chosen");
    (await seesButton("Close", s)).click();

    const bob = await openAccess("s-4b81d003", PEOPLE.bob);
    await sees("As build, this session can call", bob);
    expect(button("Test a call", bob)).toBeNull();
  });

  it("lists the audit's rows about the session, its MCP calls in words", async () => {
    fake.admin.audit.push(...exampleMcpCalls());
    const s = await openSheet("s-7f3a9c21");
    (await seesButton("Activity", s)).click();
    await sees("called jira's search_issues: allowed (as build)", s);
    await sees("called jira's create_issue: asked, answered yes (as build)", s);
    await sees("called the built-in shell: refused (as build)", s);
    (await seesButton("Close", s)).click();
    const quiet = await openSheet("s-7f3a9c23");
    (await seesButton("Activity", quiet)).click();
    await sees("Nothing recorded about this session yet", quiet);
  });

  it("says what the plane tells of a session's cost, which is nothing per session today", async () => {
    const s = await openSheet("s-7f3a9c21");
    (await seesButton("Cost", s)).click();
    await sees("The plane does not say what this session spent", s);
    expect(s.querySelector('a[href="#/budgets"]')).not.toBeNull();
  });

  it("erases from the sheet's menu, confirmed in a modal by the session's id, and the list says what the audit recorded", async () => {
    const s = await openSheet("s-7f3a9c22");
    (await seesButton("More actions", s)).click();
    (await seesButton("Erase", s)).click();
    const modal = await waitFor(() => document.querySelector<HTMLElement>('.modal[role="dialog"]'), "the modal");
    await sees("What will happen", modal);
    await sees("1 fork survives", modal);
    await sees("can recover what Dan's session said", modal);
    expect((await seesButton("Erase s-7f3a9c22", modal)).disabled).toBe(true);
    type((await seesField("Type s-7f3a9c22 to confirm", modal)) as HTMLInputElement, "s-7f3a9c22");
    (await seesEnabled("Erase s-7f3a9c22", modal)).click();
    await waitFor(() => says("Recorded in the audit as session.erase on s-7f3a9c22"), "the audit's note");
    expect(fake.admin.sessions.find((x) => x.id === "s-7f3a9c22")!.state).toBe("erased");
    await waitFor(() => sheet() === null && row("s-7f3a9c22") === null, "the sheet closed and the row gone");
  });
});
