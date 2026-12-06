// The subagents a transcript knows (troupe #1473): a row each from its delegation, its
// state from its end, its calls folded from its own `tool_call_completed` by path, and a
// view opened from a checkpoint saying its count is partial.

import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { emptyTranscript, foldMany, fromCheckpoint, subagentRows } from "../src/index.js";
import type { DurableEvent } from "../src/index.js";

let seq = 0;
function durable(type: string, data: Record<string, unknown> = {}, agent = ["root"]): DurableEvent {
  seq += 1;
  return { seq, type, ts: "2026-12-06T10:00:00Z", agent, actor: { kind: "system" }, data } as unknown as DurableEvent;
}

const explore = ["root", "explore#1"];
const general = ["root", "general#2"];

describe("the subagents of a transcript", () => {
  it("has a row for each delegation, its state from its end and its calls from its own events", () => {
    const state = foldMany(emptyTranscript, [
      durable("delegation_started", { call_id: "d1", agent: "explore", child_path: explore, task: "Goal: find it", brief: { goal: "find it", context: "c" } }),
      durable("delegation_started", { call_id: "d2", agent: "general", child_path: general, task: "count\nthem", wait: false }),
      durable("tool_call_completed", { call_id: "a", name: "grep", ok: true, content: "" }, explore),
      durable("tool_call_completed", { call_id: "b", name: "read", ok: true, content: "" }, explore),
      durable("tool_call_completed", { call_id: "c", name: "read", ok: true, content: "" }, ["root"]),
      durable("agent_done", { reason: "finished" }, explore),
    ]);
    assert.deepEqual(
      subagentRows(state).map((r) => [r.name, r.doing, r.state, r.calls, r.partial]),
      [
        ["explore", "find it", "done", 2, false],
        ["general", "count them", "running", 0, false],
      ],
    );
  });

  it("says failed for a child that failed and stopped for one that was stopped", () => {
    const state = foldMany(emptyTranscript, [
      durable("delegation_started", { call_id: "d1", agent: "explore", child_path: explore, task: "x" }),
      durable("delegation_started", { call_id: "d2", agent: "general", child_path: general, task: "y" }),
      durable("agent_done", { reason: "llm_error" }, explore),
      durable("agent_done", { reason: "stopped", by: ["root"] }, general),
    ]);
    assert.deepEqual(subagentRows(state).map((r) => r.state), ["failed", "stopped"]);
  });

  it("is empty with no subagent, and partial from a checkpoint, which names the finished ones", () => {
    assert.deepEqual(subagentRows(emptyTranscript), []);
    const checkpoint = durable("checkpoint", { through: 5, shape: "session/2", summary: "s", facts: { agents: { "root/explore#1": { done: true } } } });
    const opened = fromCheckpoint(checkpoint);
    const rows = subagentRows(
      foldMany(opened, [durable("tool_call_completed", { call_id: "a", name: "grep", ok: true, content: "" }, explore)]),
    );
    assert.equal(rows.length, 1);
    assert.deepEqual([rows[0]!.path, rows[0]!.state, rows[0]!.calls, rows[0]!.partial], ["explore#1", "done", 1, true]);
  });
});
