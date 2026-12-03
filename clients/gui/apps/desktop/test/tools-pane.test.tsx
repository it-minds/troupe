// The backstage's Tools pane (troupe #1380): each tool the session's agents called and each
// skill they read, with how many times, ordered by count, an MCP server's tools under its
// name, a failed count only where there is one; it rises as calls end, and a session opened
// from its checkpoint says the numbers one opened from its first event says. The app
// rendered, the fake daemon on a real socket.

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { WebSocket as NodeWebSocket } from "ws";
import { FakeDaemon } from "../../../packages/client/test/support/daemon.js";
import { longSession } from "../../../packages/client/test/support/long.js";
import { button, sessionOpener, showBackstage, startOnTheList, waitFor } from "./support";

Element.prototype.scrollIntoView = function scrollIntoView() {};
globalThis.WebSocket = NodeWebSocket as unknown as typeof WebSocket;

const WORKSPACE = "/home/ada/notes";

let daemon: FakeDaemon;
const page = sessionOpener(() => daemon);

beforeEach(async () => {
  localStorage.clear();
  localStorage.setItem("troupe.pref.localOnly", "yes");
  startOnTheList();
  daemon = new FakeDaemon({ osUser: "ada" });
  await daemon.start();
  location.hash = `#daemon=${daemon.port}:${daemon.token}`;
});

afterEach(async () => {
  page.close();
  location.hash = "";
  await daemon.stop();
});

type Log = ReturnType<FakeDaemon["seed"]>["log"];

let n = 0;
function call(log: Log, agent: string[], name: string, done: Record<string, unknown>): void {
  const id = `c-${++n}`;
  log.append("tool_call_started", { call_id: id, name, args: {} }, undefined, agent);
  log.append("tool_call_completed", { call_id: id, name, content: "", ...done }, undefined, agent);
}

/** The Tools pane, opened: its rows as name and count, in the order drawn. */
async function toolsPane(): Promise<HTMLElement> {
  const backstage = await showBackstage();
  const tab = await waitFor(() => button("Tools", backstage), "the Tools tab");
  tab.click();
  return waitFor(() => [...backstage.querySelectorAll<HTMLElement>("section")].find((s) => s.querySelector("h3")?.textContent === "Tools") ?? null, "the Tools pane");
}

const rows = (pane: HTMLElement): string[][] =>
  [...pane.querySelectorAll(".tool-counts li")].map((li) => [li.querySelector(".tool-name")?.textContent ?? "", li.querySelector(".tool-count")?.textContent ?? ""]);

describe("the Tools pane", () => {
  it("says no tool was called yet in a session with none", async () => {
    daemon.seed(WORKSPACE);
    await page.open(WORKSPACE);
    const pane = await toolsPane();
    await waitFor(() => pane.textContent?.includes("No tool called yet.") || null, "the empty pane");
    expect(pane.querySelector(".tool-counts")).toBeNull();
  });

  it("lists each tool by count, a server's under it, the failed where any, the skills read, and rises live", async () => {
    const session = daemon.seed(WORKSPACE);
    const log = session.log;
    for (let i = 0; i < 3; i++) call(log, ["root"], "shell", { ok: true, exit_status: 0 });
    call(log, ["root"], "shell", { ok: true, timed_out: true });
    call(log, ["root"], "read_file", { ok: true });
    call(log, ["root", "general#1"], "read_file", { ok: false });
    call(log, ["root"], "mcp.jira.search_issues", { ok: true });
    call(log, ["root"], "skill", { ok: true, skill: "release-notes" });
    call(log, ["root"], "skill", { ok: true, skill: "release-notes" });
    log.append("turn_ended", {});
    await page.open(WORKSPACE);

    const pane = await toolsPane();
    await waitFor(() => rows(pane).length === 5 || null, "five rows");
    expect(rows(pane)).toEqual([
      ["shell", "4 calls · 1 failed"],
      ["read_file", "2 calls · 1 failed"],
      ["skill", "2 calls"],
      ["search_issues", "1 call"],
      ["release-notes", "2 reads"],
    ]);
    const headings = [...pane.querySelectorAll("h4")].map((h) => h.textContent);
    expect(headings).toEqual(["MCP server jira · 1 call", "Skills read"]);
    expect(pane.textContent).toContain("Every call in this session since it started, its subagents' too.");

    // A call that ends while the pane is open raises its row.
    call(log, ["root"], "mcp.jira.search_issues", { ok: true });
    await waitFor(() => rows(pane).find(([name, count]) => name === "search_issues" && count === "2 calls") ?? null, "the row raised");
  });

  it("says the same numbers for a session opened from its checkpoint as for one read from its start", async () => {
    longSession(daemon.seed("/home/ada/whole").log, 20);
    const compacted = daemon.seed("/home/ada/compacted");
    longSession(compacted.log, 20, { compactAt: 15 });
    expect(compacted.log.latestCheckpoint()).not.toBeNull();

    await page.open("/home/ada/whole");
    const whole = await toolsPane();
    await waitFor(() => rows(whole).length > 0 || null, "the whole session's rows");
    expect(rows(whole)).toEqual([["read_file", "60 calls"]]);
    page.close();

    await page.open("/home/ada/compacted");
    const opened = await toolsPane();
    await waitFor(() => rows(opened).length > 0 || null, "the compacted session's rows");
    expect(rows(opened)).toEqual([["read_file", "60 calls"]]);
    expect(daemon.subscribedFrom.at(-1)?.from).toBe("checkpoint");
  });
});
