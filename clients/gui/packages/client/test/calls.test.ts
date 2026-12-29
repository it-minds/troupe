// A call in a person's words, which the desktop app and the console both say (troupe #899):
// what an approval shows before it is answered, where the call runs, and who answered it.

import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { ONCE_ONLY_SENTENCE, callConsequence, callEvidence, callHeadline, callScopedLabel, emptyTranscript, fold, toolOutcome, toolTarget } from "../src/index.js";
import type { DurableEvent, Entry } from "../src/index.js";

let seq = 0;
function durable(type: string, data: Record<string, unknown>, subject = "carol@example.com"): DurableEvent {
  seq += 1;
  return { seq, prev_hash: null, ts: new Date().toISOString(), actor: { kind: "user", subject }, agent: ["root"], type, v: 1, data };
}

describe("a call in words", () => {
  it("an approval's evidence is its command and folder, its file, and a diff where it carries one", () => {
    assert.deepEqual(callEvidence({ command: "ls -la", cwd: "/work/billing" }), { command: "ls -la", cwd: "/work/billing", path: null, diff: null });
    assert.deepEqual(callEvidence({ path: "lib/a.ex", diff: "--- a\n+++ b\n" }), { command: null, cwd: null, path: "lib/a.ex", diff: "--- a\n+++ b\n" });
    assert.deepEqual(callEvidence(null), { command: null, cwd: null, path: null, diff: null });
  });

  it("says where a command runs: on the platform, or on the laptop a relayed session is on", () => {
    assert.equal(callHeadline("shell"), "Run a command?");
    assert.match(callConsequence("shell"), /runs on the platform/);
    assert.match(callConsequence("shell", "laptop"), /runs on the laptop the session is on/);
    assert.match(ONCE_ONLY_SENTENCE, /done at the laptop/);
    assert.equal(toolTarget("shell", { command: "ls   -la" }), "ls -la");
  });

  it("a call that saves its answer says where, in its approval and in its line", () => {
    const save = { path: "data/orders.csv", asks: ["mcp.sales.orders", "write_file"] };
    assert.equal(callConsequence("mcp.sales.orders", "platform", save), "The session wants to use mcp.sales.orders and write its answer to data/orders.csv.");
    assert.equal(callScopedLabel("mcp.sales.orders", save), "Allow mcp.sales.orders and saving its answers for this session");
    assert.equal(callScopedLabel("mcp.sales.orders", { path: "a", asks: ["mcp.sales.orders"] }), "Allow mcp.sales.orders for this session");

    seq = 0;
    const events = [
      durable("tool_call_started", { call_id: "c1", name: "mcp.sales.orders", args: { save_answer_to: "data/orders.csv" } }),
      durable("approval_requested", { call_id: "c1", tool: "mcp.sales.orders", args: {}, save }),
      durable("tool_call_completed", { call_id: "c1", name: "mcp.sales.orders", ok: true, content: "Saved the answer", saved: { path: "data/orders.csv", bytes: 90214, lines: 1204, hash: "sha256:0" } }),
    ];
    const state = events.reduce((s, e) => fold(s, e), emptyTranscript);
    const call = state.entries.find((e): e is Extract<Entry, { kind: "tool" }> => e.kind === "tool")!;
    assert.equal(toolOutcome(call), "saved to data/orders.csv, 88.1 KiB");
    const asked = state.entries.find((e): e is Extract<Entry, { kind: "approval" }> => e.kind === "approval");
    assert.deepEqual(asked?.save, save);
    assert.deepEqual(call.saved, { path: "data/orders.csv", bytes: 90214, lines: 1204 });
  });

  it("a malformed saved answer or save is ignored", () => {
    seq = 0;
    const events = [
      durable("tool_call_started", { call_id: "c1", name: "mcp.a.b", args: {} }),
      durable("approval_requested", { call_id: "c1", tool: "mcp.a.b", args: {}, save: { path: 7, asks: "x" } }),
      durable("tool_call_completed", { call_id: "c1", name: "mcp.a.b", ok: true, content: "two\nlines", saved: { path: "", bytes: "9" } }),
    ];
    const state = events.reduce((s, e) => fold(s, e), emptyTranscript);
    const call = state.entries.find((e): e is Extract<Entry, { kind: "tool" }> => e.kind === "tool")!;
    assert.equal(call.saved, undefined);
    assert.equal(toolOutcome(call), "2 lines");
    const asked = state.entries.find((e): e is Extract<Entry, { kind: "approval" }> => e.kind === "approval");
    assert.equal(asked?.save, undefined);
  });

  it("an answered approval names who answered it, from the decision's actor", () => {
    seq = 0;
    const asked = fold(emptyTranscript, durable("approval_requested", { call_id: "c1", tool: "shell", args: { command: "ls" } }, "ada@example.com"));
    const decided = fold(asked, durable("approval_decided", { call_id: "c1", tool: "shell", decision: "allow" }));
    const entry = decided.entries.find((e): e is Extract<Entry, { kind: "approval" }> => e.kind === "approval");
    assert.equal(entry?.decision, "allow");
    assert.equal(entry?.decidedBy, "carol@example.com");
  });
});
