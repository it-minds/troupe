// The backstage's Tools pane (troupe #1380, #1472): what the session's agent may do and what
// it has done, in one table. Each tool the session's agents called with how many times,
// ordered by count, an MCP server's tools under its name, a failed column only where one
// failed, and beside each the rules that name it; a tool a rule names that nobody called
// stands at no calls. Where the rules come from is said once above the table, with the link
// to what a pod session's profile can reach, and a rule from elsewhere says so on its row.
// Under it the skills read and the MCP servers the session has: the profile's for a pod
// session, this computer's for a local one. The counts rise as calls end, and a session
// opened from its checkpoint says the numbers one opened from its first event says. The app
// rendered, the fake daemon on a real socket; a pod session's pane alone, on its profile.

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { WebSocket as NodeWebSocket } from "ws";
import type { SessionConfig, SessionView } from "@troupe/client";
import { Tools } from "../src/views/Tools";
import { FakeDaemon } from "../../../packages/client/test/support/daemon.js";
import { longSession } from "../../../packages/client/test/support/long.js";
import { composeProfile, exampleProfiles } from "../../../packages/client/test/support/profiles.js";
import { button, render, sees, sessionOpener, showBackstage, startOnTheList, waitFor } from "./support";

Element.prototype.scrollIntoView = function scrollIntoView() {};
globalThis.WebSocket = NodeWebSocket as unknown as typeof WebSocket;

const WORKSPACE = "/home/ada/notes";

let daemon: FakeDaemon;
let unmount: (() => void) | null = null;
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
  unmount?.();
  unmount = null;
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

/** The Tools pane, opened. */
async function toolsPane(): Promise<HTMLElement> {
  const backstage = await showBackstage();
  const tab = await waitFor(() => button("Tools", backstage), "the Tools tab");
  tab.click();
  return waitFor(() => [...backstage.querySelectorAll<HTMLElement>("section")].find((s) => s.querySelector("h3")?.textContent === "Tools") ?? null, "the Tools pane");
}

/** The table's rows as their cells, an MCP server's heading as one cell, in the order drawn. */
const rows = (pane: HTMLElement): string[][] => [...pane.querySelectorAll("tbody tr")].map((tr) => [...tr.querySelectorAll("th, td")].map((c) => c.textContent ?? ""));

/** The skills read, as name and count. */
const skills = (pane: HTMLElement): string[][] =>
  [...pane.querySelectorAll(".tool-counts li")].map((li) => [li.querySelector(".tool-name")?.textContent ?? "", li.querySelector(".tool-count")?.textContent ?? ""]);

describe("the Tools pane", () => {
  it("says no tool was called yet in a session with none", async () => {
    daemon.seed(WORKSPACE);
    await page.open(WORKSPACE);
    const pane = await toolsPane();
    await waitFor(() => pane.textContent?.includes("No tool called yet") || null, "the empty pane");
    expect(pane.querySelector("table")).toBeNull();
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
    expect([...pane.querySelectorAll("thead th")].map((th) => th.textContent)).toEqual(["Tool", "Rule", "Calls", "Failed"]);
    expect(rows(pane)).toEqual([
      ["shell", "", "4", "1"],
      ["read_file", "", "2", "1"],
      ["skill", "", "2", ""],
      ["MCP server jira · 1 call"],
      ["search_issues", "", "1", ""],
    ]);
    expect(skills(pane)).toEqual([["release-notes", "2 reads"]]);
    expect(pane.textContent).toContain("Every call in this session since it started, its subagents' too.");

    // A call that ends while the pane is open raises its row.
    call(log, ["root"], "mcp.jira.search_issues", { ok: true });
    await waitFor(() => rows(pane).find(([name, , count]) => name === "search_issues" && count === "2") ?? null, "the row raised");
  });

  it("has no Failed column where nothing failed", async () => {
    const session = daemon.seed(WORKSPACE);
    call(session.log, ["root"], "read_file", { ok: true });
    session.log.append("turn_ended", {});
    await page.open(WORKSPACE);
    const pane = await toolsPane();
    await waitFor(() => rows(pane).length === 1 || null, "the row");
    expect([...pane.querySelectorAll("thead th")].map((th) => th.textContent)).toEqual(["Tool", "Rule", "Calls"]);
  });

  it("puts this computer's rules beside the tools, a denied tool at no calls, the source once, and the session's servers under it", async () => {
    daemon.permissions = [
      { action: "deny", rule: "shell(git push)", tool: "shell", pattern: "git push", scope: "user", source: "/home/ada/.config/troupe/config.yaml", ignored: null },
      { action: "deny", rule: "web_fetch", tool: "web_fetch", pattern: null, scope: "enforced", source: "https://plane.example.test", ignored: null },
    ];
    daemon.servers.push({ name: "docs", layer: "user", source: "/home/ada/.config/troupe/mcp.json", url: "https://docs.example.test/mcp" });
    const session = daemon.seed(WORKSPACE);
    call(session.log, ["root"], "shell", { ok: true });
    session.log.append("turn_ended", {});
    await page.open(WORKSPACE);

    const pane = await toolsPane();
    await waitFor(() => rows(pane).length === 2 || null, "the called tool and the denied one");
    expect(rows(pane)).toEqual([
      ["shell", "deny git push", "1"],
      ["web_fetch", "deny · set by your organisation", "0"],
    ]);
    const said = "Rules come from your config.yaml on this computer unless a row says otherwise.";
    expect(pane.textContent?.split(said)).toHaveLength(2);
    // A local session has no profile, so no link to one.
    expect(button("What this profile can reach", pane)).toBeNull();

    expect([...pane.querySelectorAll("h4")].map((h) => h.textContent)).toContain("Connected MCP servers");
    await waitFor(() => pane.querySelector('[aria-label="Your servers, connected"]')?.textContent?.includes("docs") || null, "this computer's server listed");
  });
});

describe("a pod session's Tools pane", () => {
  it("puts the profile's rules beside the tools, names the profile once with the reach link, and lists its servers", async () => {
    const view = composeProfile(exampleProfiles().find((p) => p.name === "dev")!, { teams: ["core"] }, { capacity: 2, active_sessions: 0 })!;
    // The organisation's rule beside the profile's, which says whose it is on its row.
    view.tools.rules.push({ tool: "publish_artifact", pattern: null, access: "deny", from: "organisation" });
    const asked: string[] = [];
    let reached = 0;
    const session = { config: () => Promise.reject(new Error("not asked")) as Promise<SessionConfig> } as unknown as SessionView;
    const counts = { tools: { shell: { calls: 3, failed: 0 }, "mcp.jira.search_issues": { calls: 2, failed: 0 } }, skills: {} };

    unmount = render(
      <Tools
        counts={counts}
        view={session}
        profile={{ name: "dev", read: (name) => (asked.push(name), Promise.resolve(view)) }}
        here={null}
        onReach={() => reached++}
      />,
    ).unmount;

    await sees("deny rm -rf *");
    expect(asked).toEqual(["dev"]);
    expect(rows(document.body)).toEqual([
      ["shell", "deny rm -rf *ask git push *", "3"],
      ["publish_artifact", "deny · the organisation", "0"],
      ["webfetch", "allow", "0"],
      ["MCP server jira · 2 calls"],
      ["search_issues", "", "2"],
    ]);
    const said = "Rules come from the profile dev unless a row says otherwise.";
    expect(document.body.textContent?.split(said)).toHaveLength(2);
    button("What this profile can reach", document.body)!.click();
    expect(reached).toBe(1);

    const servers = [...document.querySelectorAll(".tool-servers li")].map((li) => li.textContent);
    expect(servers).toEqual(["githubcalled as you, once you connect it", "jiracalled as the profile", "wikinot offered: your team's grant leaves it out"]);
  });
});

describe("the Tools pane's counts", () => {
  it("says the same numbers for a session opened from its checkpoint as for one read from its start", async () => {
    longSession(daemon.seed("/home/ada/whole").log, 20);
    const compacted = daemon.seed("/home/ada/compacted");
    longSession(compacted.log, 20, { compactAt: 15 });
    expect(compacted.log.latestCheckpoint()).not.toBeNull();

    await page.open("/home/ada/whole");
    const whole = await toolsPane();
    await waitFor(() => rows(whole).length > 0 || null, "the whole session's rows");
    expect(rows(whole)).toEqual([["read_file", "", "60"]]);
    page.close();

    await page.open("/home/ada/compacted");
    const opened = await toolsPane();
    await waitFor(() => rows(opened).length > 0 || null, "the compacted session's rows");
    expect(rows(opened)).toEqual([["read_file", "", "60"]]);
    expect(daemon.subscribedFrom.at(-1)?.from).toBe("checkpoint");
  });
});
