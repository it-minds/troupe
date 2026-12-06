// The backstage's Tasks pane (troupe #1473): headed Tasks, as its tab is, and under the
// list a table of the subagents the session started: the brief each was handed, where it
// stands and the calls it made, counted from its own tool calls.

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { WebSocket as NodeWebSocket } from "ws";
import { App } from "../src/App";
import { FakeDaemon } from "../../../packages/client/test/support/daemon.js";
import { render, sees, showBackstage, startOnTheList, waitFor } from "./support";

Element.prototype.scrollIntoView = function scrollIntoView() {};
globalThis.WebSocket = NodeWebSocket as unknown as typeof WebSocket;

let daemon: FakeDaemon;
let unmount: (() => void) | null = null;

beforeEach(async () => {
  localStorage.clear();
  localStorage.setItem("troupe.pref.localOnly", "yes");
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

async function openSession(path: string): Promise<ReturnType<FakeDaemon["seed"]>> {
  startOnTheList();
  const session = daemon.seed(path);
  unmount = render(<App />).unmount;
  const row = await waitFor(() => [...document.querySelectorAll<HTMLButtonElement>("button.row")].find((b) => b.textContent?.includes(path)), "the session in the list");
  row.click();
  await waitFor(() => daemon.calls.some((c) => c.method === "session.loop.get"), "the screen attached");
  await showBackstage();
  return session;
}

const pane = (): HTMLElement | null => document.querySelector<HTMLElement>(".backstage");
const rows = (): string[][] => [...document.querySelectorAll(".subagents tbody tr")].map((tr) => [...tr.querySelectorAll("td")].map((td) => td.textContent ?? ""));

describe("the Tasks pane", () => {
  it("is headed Tasks and lists no subagents where none started", async () => {
    await openSession("/home/ada/alone");
    await sees("No task list yet.");
    expect([...document.querySelectorAll(".backstage h3")].map((h) => h.textContent)).toContain("Tasks");
    expect([...document.querySelectorAll(".backstage h3")].map((h) => h.textContent)).not.toContain("Running order");
    expect(pane()?.querySelector(".subagents")).toBeNull();
    expect(pane()?.textContent).not.toContain("Their tool calls are in the Tools tally.");
  });

  it("lists each subagent with its brief, its state and the calls it made", async () => {
    const session = await openSession("/home/ada/delegating");
    const first = ["root", "explore#1"];
    const second = ["root", "general#2"];
    session.log.append("user_input", { source: "user", text: "look into it" }, { kind: "user", subject: "ada" });
    session.log.append("delegation_started", {
      call_id: "d1",
      agent: "explore",
      child_path: first,
      task: "Goal: find the retry",
      brief: { goal: "find the retry", context: "the worker", constraints: "none", deliverable: "a path", do_not: "none" },
    });
    session.log.append("delegation_started", { call_id: "d2", agent: "general", child_path: second, task: "count the\nfiles slowly", wait: false });
    session.log.append("tool_call_completed", { call_id: "c1", name: "grep", ok: true, content: "x" }, undefined, first);
    session.log.append("tool_call_completed", { call_id: "c2", name: "read", ok: true, content: "x" }, undefined, first);
    session.log.append("tool_call_completed", { call_id: "c3", name: "shell", ok: true, content: "x" }, undefined, second);
    session.log.append("agent_done", { reason: "finished", summary: "found it" }, undefined, first);

    await waitFor(() => rows().length === 2, "both subagents");
    expect(rows()).toEqual([
      ["explore", "find the retry", "done", "2"],
      ["general", "count the files slowly", "running", "1"],
    ]);
    expect([...document.querySelectorAll(".subagents th")].map((h) => h.textContent)).toEqual(["Subagent", "Doing", "State", "Calls"]);
    await sees("Their tool calls are in the Tools tally.");
  });
});
