// The fold, on its own. No sockets: a transcript is a function of the events, and the
// properties worth pinning down are the ones that make two clients agree — replaying
// the same log twice produces the same list, and an ephemeral changes nothing durable.

import assert from "node:assert/strict";
import { existsSync, readdirSync, readFileSync } from "node:fs";
import { describe, it } from "node:test";
import {
  addPending,
  BRIEF_PARTS,
  dropPending,
  emptyTranscript,
  FINISH_PARTS,
  fold,
  foldMany,
  isBusy,
  limitWords,
  loopEnding,
  needsYou,
  openApprovals,
  openQuestions,
  partsOf,
  presentMembers,
  rootState,
  settleLoop,
  stoppedSentence,
} from "../src/index.js";
import type { DurableEvent, Entry, TranscriptState, TroupeEvent } from "../src/index.js";
import { when } from "../src/remote.js";
import { changedText } from "../src/transcript.js";
import { isDurable } from "../src/types.js";

let seq = 0;
function durable(type: string, data: Record<string, unknown> = {}, agent = ["root"], subject = "alice"): DurableEvent {
  seq += 1;
  return { seq, prev_hash: null, ts: new Date().toISOString(), actor: { kind: "user", subject }, agent, type, v: 1, data };
}
function ephemeral(type: string, data: Record<string, unknown>, agent = ["root"]): TroupeEvent {
  return { ephemeral: true, type, agent, data };
}
const foldAll = (events: TroupeEvent[], from: TranscriptState = emptyTranscript) => events.reduce((s, e) => fold(s, e), from);

describe("the transcript fold", () => {
  // The curtain's divider says when the session began (troupe #929): the time its first
  // event was written, not a later one's, and none where that event carries none.
  it("keeps the time the session's first event was written as startedAt", () => {
    seq = 0;
    const first = { ...durable("session_created", { profile: "dev" }), ts: "2026-11-15T18:54:03Z" };
    const later = { ...durable("user_input", { source: "user", text: "hi" }), ts: "2026-11-15T19:10:00Z" };
    const state = foldAll([first, later]);
    assert.equal(state.startedAt, Date.parse("2026-11-15T18:54:03Z"));

    // Folding from the middle of the log knows no start yet.
    assert.equal(foldAll([later]).startedAt, undefined);
    // A replay whose first event has no time says none.
    seq = 0;
    const untimed = { ...durable("session_created", {}), ts: "" };
    assert.equal(foldAll([untimed]).startedAt, undefined);
  });

  it("turns a turn into user, tool and assistant entries in order", () => {
    seq = 0;
    const state = foldAll([
      durable("session_created", { profile: "dev", bundle_version: "3" }),
      durable("input_accepted", { command_id: "c-1", author: "alice" }),
      durable("user_input", { source: "user", text: "hello" }),
      durable("tool_call_started", { call_id: "x", name: "read", args: { path: "a.ex" } }),
      durable("tool_call_completed", { call_id: "x", name: "read", ok: true, content: "defmodule A" }),
      durable("llm_response", {
        message: { role: "assistant", content: [{ type: "text", text: "here it is" }] },
        stop_reason: "end_turn",
        model: "fake",
        gateway: { cost_micros: 250 },
      }),
    ]);

    assert.deepEqual(
      state.entries.map((e) => e.kind),
      ["system", "user", "tool", "assistant"],
    );
    const tool = state.entries[2] as Extract<Entry, { kind: "tool" }>;
    assert.equal(tool.ok, true);
    assert.equal(tool.content, "defmodule A");
    assert.equal(state.profile, "dev");
    assert.equal(state.costMicros, 250);
  });

  // A file the agent made for the person (troupe #765): a line of its own, with what the app
  // needs to read it back and save it, and where it already is on a session on this machine.
  it("draws a file_ready as a file line with its path, and where it is on this machine", () => {
    seq = 0;
    const state = foldAll([
      durable("file_ready", { path: "out/report.md", size: 5, hash: "sha256:ab" }),
      durable("file_ready", { path: "q3.csv", size: 2, hash: "sha256:cd", local_path: "/home/ada/repo/q3.csv" }),
      durable("file_ready", { size: 1 }),
    ]);

    assert.deepEqual(
      state.entries.map((e) => (e.kind === "file" ? [e.path, e.size, e.hash, e.localPath ?? null] : e.kind)),
      [
        ["out/report.md", 5, "sha256:ab", null],
        ["q3.csv", 2, "sha256:cd", "/home/ada/repo/q3.csv"],
      ],
    );
  });

  // A brief and a finish have parts (troupe Decision 847), which a client shows under their
  // names; a delegation from before briefs had them has its task alone.
  it("keeps a delegation's brief as its parts, in order, and reads a finish's the same way", () => {
    seq = 0;
    const brief = { do_not: "none", goal: "find the retry", context: "lib/", constraints: "read only", deliverable: "a path" };
    const state = foldAll([
      durable("delegation_started", { call_id: "d1", agent: "explore", child_path: ["root", "explore#1"], task: "Goal: find the retry", brief }),
      durable("delegation_started", { call_id: "d2", agent: "explore", child_path: ["root", "explore#2"], task: "find it" }),
    ]);

    const [shaped, old] = state.entries as Array<Extract<Entry, { kind: "delegation" }>>;
    assert.deepEqual(
      shaped!.brief.map(([name]) => name),
      ["goal", "context", "constraints", "deliverable", "do_not"],
    );
    assert.deepEqual(old!.brief, []);
    assert.equal(old!.task, "find it");

    assert.deepEqual(partsOf({ summary: "done", ran: "none", unverified: "the tests", extra: 1 }, FINISH_PARTS), [
      ["summary", "done"],
      ["ran", "none"],
      ["unverified", "the tests"],
    ]);
    assert.deepEqual(partsOf({ agent: "explore", task: "old" }, BRIEF_PARTS), []);
  });

  // The summary beside a finish's report ends its changed line on the read_branch call the
  // delegating agent reads the diff with (troupe #968): the finish frame says the count in
  // the person's words, and no tool call.
  it("gives a finish frame its report's count of what changed, without the model's read_branch call", () => {
    seq = 0;
    const summary =
      'add.py adds now\n\nchanged: 1 file, +2 -0; the full diff: read_branch(session_id: "s-branch", diff: true)\n  add.py +2 -0 (written whole)\nran: none\npassed: none\nunverified: none\nneeds: none';
    const report = {
      summary: "add.py adds now",
      ran: "none",
      passed: "none",
      unverified: "none",
      needs: "none",
      changed: { files: [{ path: "add.py", added: 2, removed: 0, whole: true }], added: 2, removed: 0, commands: 1, session_id: "s-branch", agent: ["root"], said: "the README too" },
    };
    const state = foldAll([
      durable("tool_call_started", { call_id: "f", name: "finish", args: { summary: "add.py adds now", ran: "none", passed: "none", unverified: "none", needs: "none", changed: "the README too" } }),
      durable("tool_call_completed", { call_id: "f", name: "finish", ok: true, content: "reported" }),
      durable("agent_done", { reason: "finished", summary, report }),
    ]);

    const finish = state.entries.find((e) => e.kind === "tool") as Extract<Entry, { kind: "tool" }>;
    assert.equal(finish.changed, "1 file, +2 −0\nadd.py +2 −0 (written whole)\nnot counted: what its 1 command changed\nit says: the README too");
    assert.ok(state.entries.every((e) => !JSON.stringify(e).includes("read_branch(")), "no entry carries the read_branch call");

    // A summary alone, from before the parts, leaves the frame as it was.
    const old = foldAll([durable("tool_call_started", { call_id: "g", name: "finish", args: { summary: "found it" } }), durable("agent_done", { reason: "finished", summary: "found it" })]);
    assert.equal((old.entries[0] as Extract<Entry, { kind: "tool" }>).changed, undefined);
    assert.equal(changedText({ files: [], commands: 0 }), "nothing");
    assert.equal(changedText(undefined), "not reported");
  });

  // A delegation a person asked to see first (troupe Decision 850) asks with what the gate
  // shows, and its decision says what the answer changed.
  it("keeps what a delegation's gate shows, and what its answer changed", () => {
    seq = 0;
    const delegation = {
      agent: "general",
      definition: { name: "general", layer: "builtin", path: "/a/general.md", description: "Edits." },
      brief: { goal: "g", context: "c", constraints: "k", deliverable: "d", do_not: "n" },
      tools: [{ name: "shell", permission: "ask" }],
      budget_share: 0.5,
      depth: 1,
      max_depth: 3,
      agents: [{ name: "explore", description: "Reads." }],
    };
    const asked = foldAll([
      durable("approval_requested", { call_id: "c7", tool: "delegate", args: { agent: "general" }, agent_path: ["root"], delegation }),
      durable("approval_requested", { call_id: "c8", tool: "write_file", args: { path: "a" }, agent_path: ["root"] }),
    ]);

    const [gate, plain] = openApprovals(asked);
    assert.equal(gate!.delegation!.agent, "general");
    assert.equal(gate!.delegation!.budgetShare, 0.5);
    assert.equal(gate!.delegation!.maxDepth, 3);
    assert.deepEqual(gate!.delegation!.brief, delegation.brief);
    assert.deepEqual(gate!.delegation!.tools, [{ name: "shell", permission: "ask" }]);
    assert.equal(gate!.delegation!.definition.layer, "builtin");
    assert.equal(plain!.delegation, undefined);

    const decided = fold(
      asked,
      durable("approval_decided", { call_id: "c7", tool: "delegate", args: {}, agent_path: ["root"], decision: "allow", agent: "explore", edited: ["constraints"] }),
    );
    const done = decided.entries.find((e) => e.kind === "approval" && e.callId === "c7") as Extract<Entry, { kind: "approval" }>;
    assert.equal(done.decision, "allow");
    assert.deepEqual(done.answered, { agent: "explore", edited: ["constraints"] });
  });

  // A child in the background (troupe Decision 853): its delegation says so, its stop says who
  // stopped it, and its end handed to its parent is a line, never the person's words.
  it("shows a child in the background, its stop, and its end handed to its parent", () => {
    seq = 0;
    const child = ["root", "general#1"];
    const state = foldAll([
      durable("delegation_started", { call_id: "d1", agent: "general", child_path: child, task: "Goal: count", wait: false }),
      durable("delegation_started", { call_id: "d2", agent: "explore", child_path: ["root", "explore#2"], task: "Goal: look" }),
      durable("agent_done", { reason: "stopped", by: ["root"], summary: "It was stopped by its parent" }, child),
      durable("user_input", { source: "subagent", text: "[You stopped root/general#1 before it finished. What it had done:]", child_path: child, ended: "stopped" }),
    ]);

    const [background, waited] = state.entries.filter((e): e is Extract<Entry, { kind: "delegation" }> => e.kind === "delegation");
    assert.equal(background!.background, true);
    assert.equal(waited!.background, false);

    const lines = state.entries.filter((e): e is Extract<Entry, { kind: "system" }> => e.kind === "system").map((e) => e.text);
    assert.deepEqual(lines, ["stopped by its parent", "root/general#1, in the background: stopped by its parent; its end reached its parent"]);
    assert.equal(state.entries.filter((e) => e.kind === "user").length, 0);
    assert.equal(state.agentState["general#1"], "done");
  });

  // A session sleeps and wakes in the reader's words (DESIGN.md §11): asleep, never dormant,
  // and never the pod it was placed on.
  it("says a session went to sleep and woke on the platform", () => {
    seq = 0;
    const state = foldAll([
      durable("session_dormant", { last_seq: 9 }),
      durable("session_activated", { epoch: 2, pod: "troupe-w-dev-0" }),
    ]);

    const lines = state.entries.filter((e): e is Extract<Entry, { kind: "system" }> => e.kind === "system").map((e) => e.text);
    assert.deepEqual(lines, ["session went to sleep", "session woke on the platform"]);
  });

  // The child's first message is that brief, from the agent that delegated it: never a
  // person's turn, in whichever order the two are written (troupe Decision 852).
  it("folds a subagent's first message into the brief it was handed, in either order", () => {
    seq = 0;
    const brief = { goal: "find the retry", context: "lib/", constraints: "read only", deliverable: "a path", do_not: "none" };
    const task = "Goal: find the retry\n\nContext: lib/";
    const delegated = durable("delegation_started", { call_id: "d1", agent: "explore", child_path: ["root", "explore#1"], task, brief });
    const first = durable("user_input", { source: "user", text: task }, ["root", "explore#1"]);

    for (const events of [
      [delegated, first],
      [first, delegated],
    ]) {
      const state = foldAll(events);
      assert.equal(state.entries.filter((e) => e.kind === "user").length, 0);
      const handed = state.entries.find((e): e is Extract<Entry, { kind: "brief" }> => e.kind === "brief")!;
      assert.deepEqual(handed.agent, ["root", "explore#1"]);
      assert.deepEqual(handed.from, ["root"]);
      assert.equal(handed.child, "explore");
      assert.equal(handed.seq, first.seq);
      assert.deepEqual(
        handed.parts.map(([name]) => name),
        ["goal", "context", "constraints", "deliverable", "do_not"],
      );
    }

    // What a person sends a subagent is theirs, and the root's input is never a brief.
    seq = 0;
    const own = foldAll([durable("user_input", { source: "user", text: "Goal: mine" }), durable("user_input", { source: "user", text: "hi" }, ["root", "explore#1"])]);
    assert.deepEqual(
      own.entries.map((e) => e.kind),
      ["user", "user"],
    );
  });

  it("is the same list whether or not the ephemerals arrived", () => {
    seq = 0;
    const durables = [
      durable("user_input", { source: "user", text: "hi" }),
      durable("llm_response", { message: { content: [{ type: "text", text: "hello" }] }, stop_reason: "end_turn" }),
    ];
    const withDeltas = [
      durables[0]!,
      ephemeral("llm_delta", { kind: "text", text: "hel" }),
      ephemeral("llm_delta", { kind: "text", text: "lo" }),
      ephemeral("agent_state", { state: "thinking" }),
      durables[1]!,
      ephemeral("agent_state", { state: "idle" }),
    ];

    // Deltas paint the answer while it is being produced and are cleared by the
    // response that supersedes them, so a client that lost every one of them has the
    // same transcript as one that saw them all.
    assert.deepEqual(foldAll(durables).entries, foldAll(withDeltas).entries);
    assert.equal(foldAll(withDeltas).streaming, "");
    assert.equal(rootState(foldAll(withDeltas)), "idle");
    assert.equal(isBusy(foldAll([durables[0]!, ephemeral("agent_state", { state: "acting" })])), true);
  });

  it("does not paint a subagent's stream into the root's answer", () => {
    seq = 0;
    const state = foldAll([ephemeral("llm_delta", { kind: "text", text: "inner" }, ["root", "explore"])]);
    assert.equal(state.streaming, "");
  });

  it("reconciles an optimistic send exactly when the server names its command id", () => {
    seq = 0;
    let state = addPending(emptyTranscript, "c-a", "mine");
    state = addPending(state, "c-b", "also mine");
    assert.equal(state.pending.length, 2);

    // Somebody else's input does not clear ours.
    state = fold(state, durable("input_accepted", { command_id: "c-other", author: "bob" }, ["root"], "bob"));
    assert.equal(state.pending.length, 2);

    // Queued mid-turn: still ours, now known to be held.
    state = fold(state, durable("input_queued", { command_id: "c-b", author: "alice", text: "also mine" }));
    assert.equal(state.pending.find((p) => p.commandId === "c-b")?.queued, true);

    state = fold(state, durable("input_accepted", { command_id: "c-a", author: "alice" }));
    assert.deepEqual(
      state.pending.map((p) => p.commandId),
      ["c-b"],
    );
    assert.deepEqual(dropPending(state, "c-b").pending, []);
  });

  // troupe #658: a per-tool rule that asked rides on its request, and a plain one has none.
  it("keeps the rule that asked on its approval", () => {
    seq = 0;
    const rule = { action: "ask", rule: "shell(git push)", tool: "shell", pattern: "git push", scope: "enforced", source: "/etc/troupe/managed.yaml" };
    const asked = foldAll([
      durable("approval_requested", { call_id: "r", tool: "shell", args: { command: "git push" }, agent_path: ["root"], rule }),
      durable("approval_requested", { call_id: "p", tool: "shell", args: { command: "ls" }, agent_path: ["root"] }),
    ]);

    const [ruled, plain] = openApprovals(asked);
    assert.deepEqual(ruled!.rule, { rule: "shell(git push)", scope: "enforced", source: "/etc/troupe/managed.yaml" });
    assert.equal(plain!.rule, undefined);
  });

  it("lets the first approval decision stand and names who resolved a later one", () => {
    seq = 0;
    let state = foldAll([durable("approval_requested", { call_id: "k", tool: "shell", args: { command: "rm" } })]);
    assert.equal(openApprovals(state).length, 1);

    state = fold(state, durable("approval_decided", { call_id: "k", tool: "shell", decision: "allow", actor: "alice" }));
    state = fold(state, durable("approval_resolved", { call_id: "k", resolved_by: "alice" }));
    const approval = state.entries.find((e) => e.kind === "approval") as Extract<Entry, { kind: "approval" }>;
    assert.equal(approval.decision, "allow");
    assert.equal(approval.resolvedBy, "alice");
    assert.equal(openApprovals(state).length, 0);
  });

  it("ends an approval with its call, or with a cancel of the agent that asked or of one above it", () => {
    seq = 0;
    const asked = foldAll([
      durable("approval_requested", { call_id: "a", tool: "shell", args: {} }),
      durable("approval_requested", { call_id: "b", tool: "shell", args: {} }, ["root", "explore"]),
      durable("approval_requested", { call_id: "c", tool: "shell", args: {} }, ["root", "other"]),
    ]);
    assert.equal(openApprovals(asked).length, 3);

    const timedOut = fold(asked, durable("tool_call_completed", { call_id: "a", name: "shell", ok: false, content: "The tool timed out after 180000ms." }));
    assert.deepEqual(
      openApprovals(timedOut).map((e) => e.callId),
      ["b", "c"],
    );

    // A subagent's cancel reaches it and what is under it, not its siblings.
    const cancelled = fold(timedOut, durable("cancelled", {}, ["root", "explore"]));
    assert.deepEqual(
      openApprovals(cancelled).map((e) => e.callId),
      ["c"],
    );
    assert.equal(cancelled.entries.at(-1)?.kind, "system", "the cancel is still said in the transcript");
    assert.deepEqual(openApprovals(fold(cancelled, durable("cancelled"))), []);
  });

  it("keeps a blob reference as a reference", () => {
    seq = 0;
    const ref = { blob: "sha256:aa", size: 40_000, preview: "first bit", truncated: true };
    const state = foldAll([
      durable("tool_call_started", { call_id: "b", name: "read", args: {} }),
      durable("tool_call_completed", { call_id: "b", name: "read", ok: true, content: ref }),
    ]);
    const tool = state.entries[0] as Extract<Entry, { kind: "tool" }>;
    assert.deepEqual(tool.content, ref);
  });

  it("records the cursor and ignores an event it has already folded", () => {
    seq = 0;
    const e = durable("user_input", { source: "user", text: "once" });
    const state = foldAll([e]);
    assert.equal(state.lastSeq, e.seq);
    // Dropping duplicates is `SessionView`'s job, so the fold is free to be pure; what
    // it must not do is move the cursor backwards.
    assert.equal(fold(state, durable("user_input", { source: "user", text: "later" })).lastSeq, e.seq + 1);
  });

  it("finishes the session on the root agent's agent_done alone, not a subagent's", () => {
    seq = 0;
    // A subagent that reports, and one a restore ended `interrupted`: each is a note in
    // the transcript and its own agent's state, and the session carries on.
    const working = foldAll([
      durable("agent_started", { mode: "build" }),
      durable("agent_started", { mode: "explore" }, ["root", "explore-1"]),
      durable("agent_done", { reason: "finished" }, ["root", "explore-1"]),
      durable("agent_done", { reason: "interrupted" }, ["root", "explore-2"]),
    ]);
    assert.equal(working.doneReason, undefined);
    assert.equal(working.agentState["explore-1"], "done");
    assert.deepEqual(
      working.entries.slice(-2).map((e) => (e.kind === "system" ? e.text : e.kind)),
      ["done: finished", "done: interrupted"],
    );

    const finished = fold(working, durable("agent_done", { reason: "finished" }));
    assert.equal(finished.doneReason, "finished");
    // A subagent starting afterwards does not take it back; the root starting again does.
    assert.equal(fold(finished, durable("agent_started", { mode: "explore" }, ["root", "explore-3"])).doneReason, "finished");
    assert.equal(fold(finished, durable("agent_started", { mode: "build" })).doneReason, undefined);
  });
});

// After a budget stop the harness drops what is sent and writes `input_after_done`; only a
// root that finished is woken, with `agent_woken` (troupe #987). The two read as what they are.
describe("input after the agent is done", () => {
  const texts = (s: TranscriptState) => s.entries.map((e) => (e.kind === "system" ? e.text : e.kind));

  it("says a message sent after a budget stop was not taken, why, and what to do", () => {
    seq = 0;
    const state = foldAll([
      durable("agent_started", { mode: "build" }),
      durable("budget_warning", { dimension: "wall", used: 1_440_000, limit: 1_800_000, fraction: 0.8, detail: "working time 24m/30m (80%)" }),
      durable("agent_done", { reason: "budget_exhausted", limit: "wall_clock" }),
      durable("budget_exhausted", { limit: "wall_clock" }),
      durable("input_after_done", { source: "user" }),
    ]);
    const last = state.entries.at(-1)!;
    assert.equal(last.kind === "system" && last.type, "input_after_done");
    assert.equal(
      last.kind === "system" && last.text,
      "Your message was not taken: the session had stopped (its 30-minute working limit is spent). Start a new session to continue.",
    );
    assert.ok(!texts(state).some((t) => /picked/.test(String(t))));
    assert.equal(stoppedSentence(state), "This session has stopped: its 30-minute working limit is spent. Start a new session to continue.");
  });

  it("names the limit from the budget_exhausted after an agent_done that did not, without a number it never heard", () => {
    seq = 0;
    const state = foldAll([
      durable("agent_done", { reason: "budget_exhausted" }),
      durable("budget_exhausted", { limit: "max_turns" }),
      durable("input_after_done", { source: "user" }),
    ]);
    const last = state.entries.at(-1)!;
    assert.equal(
      last.kind === "system" && last.text,
      "Your message was not taken: the session had stopped (its turn limit is spent). Start a new session to continue.",
    );
  });

  it("says the size of each limit where the session said it", () => {
    assert.equal(limitWords("wall_clock", { wall: 1_800_000 }), "its 30-minute working limit");
    assert.equal(limitWords("wall_clock", { wall: 7_200_000 }), "its 2-hour working limit");
    assert.equal(limitWords("max_turns", { turns: 40 }), "its 40-turn limit");
    assert.equal(limitWords("max_input_tokens", { input: 6_000_000 }), "its 6M input-token limit");
    assert.equal(limitWords("max_output_tokens", { output: 200_000 }), "its 200k output-token limit");
    assert.equal(limitWords("turns", {}), "its turn limit");
    assert.equal(limitWords(undefined, {}), "its budget");
  });

  it("says a finished agent picked the conversation back up on agent_woken, and takes input", () => {
    seq = 0;
    const done = foldAll([durable("agent_started", { mode: "build" }), durable("agent_done", { reason: "finished" })]);
    assert.equal(stoppedSentence(done), undefined);
    const woken = fold(done, durable("agent_woken", { from: "finished", source: "user" }));
    const last = woken.entries.at(-1)!;
    assert.equal(last.kind === "system" && last.type, "agent_woken");
    assert.equal(last.kind === "system" && last.text, "the agent had finished; new input picked the conversation back up");
    assert.equal(woken.doneReason, undefined);
  });

  it("leaves input open after a root's model error, and stops it after a refusal", () => {
    seq = 0;
    assert.equal(stoppedSentence(foldAll([durable("agent_done", { reason: "llm_error" })])), undefined);
    assert.equal(
      stoppedSentence(foldAll([durable("agent_done", { reason: "refused" })])),
      "This session has stopped: the model refused to go on. Start a new session to continue.",
    );
  });
});

// Logs real sessions wrote against the scripted model (test/fixtures/approvals at the
// repository's root), so the inbox is held to what the daemon actually writes (#142): a
// cancel closes each call it stops with a `tool_call_completed` and then says
// `cancelled`; a tool that timed out waiting is closed the same way; a subagent the cancel
// took down says nothing at all. `open` stops while the approval is still waiting.
const recordings = new URL("../../../../../test/fixtures/approvals/", import.meta.url);

// The image build (clients/gui/Dockerfile) sees clients/gui alone, so these logs are not
// there; the GUI job in ci.yml has the whole repository and runs them.
const noRecordings = existsSync(recordings)
  ? false
  : "the recorded logs are at the repository's root, outside this build";

function recorded(name: string, from: URL = recordings): DurableEvent[] {
  return readFileSync(new URL(`${name}.jsonl`, from), "utf8")
    .split(/\r?\n/)
    .filter((line) => line.trim() !== "")
    .map((line) => JSON.parse(line) as DurableEvent);
}

describe("an approval in a recorded log", { skip: noRecordings }, () => {
  it("is not open once its turn was cancelled or its tool timed out", () => {
    for (const name of ["cancelled", "timed_out", "subagent_cancelled"]) {
      const state = foldAll(recorded(name));
      assert.deepEqual(openApprovals(state), [], name);
      assert.equal(needsYou(state), false, name);
    }
  });

  it("is closed by its decision, and open while nobody has answered it", () => {
    const decided = foldAll(recorded("decided"));
    assert.deepEqual(openApprovals(decided), []);
    const approval = decided.entries.find((e) => e.kind === "approval") as Extract<Entry, { kind: "approval" }>;
    assert.equal(approval.decision, "allow");
    assert.equal(approval.closed, false, "an answered approval is a decision, not one that ended unanswered");

    const open = foldAll(recorded("open"));
    assert.equal(openApprovals(open).length, 1);
    assert.equal(needsYou(open), true);
  });
});

// The same for questions (test/fixtures/questions, #162): an `ask_user` whose tool timed
// out, or whose turn was cancelled, by the agent that asked or by one above it; the
// failure guard's and the budget's question in a session with nobody to ask, which the
// harness answers itself; and those two cancelled while they waited. `budget_asked_again`
// goes on from `budget_cancelled`: the next message makes the gate ask again, under the
// same id. `open` stops while the question is still waiting.
const questionRecordings = new URL("../../../../../test/fixtures/questions/", import.meta.url);
const noQuestionRecordings = existsSync(questionRecordings)
  ? false
  : "the recorded logs are at the repository's root, outside this build";

describe("a question in a recorded log", { skip: noQuestionRecordings }, () => {
  it("is not open once its tool timed out, or a cancel reached the agent that asked", () => {
    for (const name of ["timed_out", "cancelled", "subagent_cancelled", "failures_cancelled", "budget_cancelled"]) {
      const state = foldAll(recorded(name, questionRecordings));
      assert.deepEqual(openQuestions(state), [], name);
      assert.equal(needsYou(state), false, name);
      const question = state.entries.find((e) => e.kind === "question") as Extract<Entry, { kind: "question" }>;
      assert.equal(question.closed, true, name);
      assert.equal(question.answer, undefined, `${name}: nobody answered it`);
    }
  });

  it("is closed by the harness's own answer when nobody is there to ask", () => {
    for (const [name, answer] of [
      ["failures_unattended", "stop"],
      ["budget_unattended", "deny"],
    ] as const) {
      const state = foldAll(recorded(name, questionRecordings));
      assert.deepEqual(openQuestions(state), [], name);
      const question = state.entries.find((e) => e.kind === "question") as Extract<Entry, { kind: "question" }>;
      assert.equal(question.answer, answer, name);
    }
  });

  it("is closed by its answer, open while nobody has answered it, and open again when the gate asks again", () => {
    const answered = foldAll(recorded("answered", questionRecordings));
    assert.deepEqual(openQuestions(answered), []);
    const question = answered.entries.find((e) => e.kind === "question") as Extract<Entry, { kind: "question" }>;
    assert.equal(question.answer, "blue");
    assert.equal(question.closed, false, "an answered question is an answer, not one that ended unanswered");

    const open = foldAll(recorded("open", questionRecordings));
    assert.equal(openQuestions(open).length, 1);
    assert.equal(needsYou(open), true);

    const again = foldAll(recorded("budget_asked_again", questionRecordings));
    assert.deepEqual(
      openQuestions(again).map((q) => [q.callId, q.asked]),
      [["budget-1", "budget"]],
    );
    assert.equal(needsYou(again), true);
  });
});

describe("questions, and what the daemon says about limits (troupe-remote Decisions 658-660)", () => {
  it("folds an ask_user into an open question, and the answer closes it", () => {
    seq = 0;
    const asked = foldAll([
      durable("question_asked", {
        call_id: "q1",
        agent_path: ["root"],
        question: "Which colour?",
        options: [{ label: "red", description: null }, { label: "blue", description: "calm" }, "green"],
        multiple: true,
      }),
    ]);

    const [q] = openQuestions(asked);
    assert.ok(q);
    assert.equal(q.asked, "agent");
    assert.equal(q.question, "Which colour?");
    assert.equal(q.multiple, true);
    assert.deepEqual(
      q.options.map((o) => o.label),
      ["red", "blue", "green"],
    );
    assert.equal(needsYou(asked), true);

    const answered = fold(asked, durable("question_answered", { call_id: "q1", text: "blue, green" }));
    assert.deepEqual(openQuestions(answered), []);
    assert.equal((answered.entries[0] as Extract<Entry, { kind: "question" }>).answer, "blue, green");
    assert.equal(needsYou(answered), false);
  });

  // A workspace's command asks before it is first sent while auto_approve is on (troupe
  // Decision 814): the prompt rides as the question's preview, and one not sent says why.
  it("keeps a question's preview, and says a command was not sent in the harness's words", () => {
    seq = 0;
    const asked = foldAll([
      durable("question_asked", {
        call_id: "command-1",
        agent_path: ["root"],
        question: "/review comes with this workspace, in .troupe/commands/review.md, and auto_approve is on: nothing will ask before the tools its prompt leads to run. Send the prompt below?",
        options: [{ label: "deny" }, { label: "once" }, { label: "allow" }],
        multiple: false,
        preview: "Review the change.\n\nLook hardest at the parser.",
      }),
    ]);

    const [q] = openQuestions(asked);
    assert.ok(q);
    assert.equal(q.asked, "agent");
    assert.equal(q.preview, "Review the change.\n\nLook hardest at the parser.");

    const declined = foldAll([
      durable("question_answered", { call_id: "command-1", text: "deny" }),
      durable("command_declined", { name: "review", command_id: "c-1", reason: "/review was not sent. Run /review again to be asked again." }),
    ], asked);
    const last = declined.entries.at(-1);
    assert.equal(last?.kind, "system");
    assert.equal(last?.kind === "system" ? last.text : "", "/review was not sent. Run /review again to be asked again.");

    // A question without one has none.
    const plain = foldAll([durable("question_asked", { call_id: "q9", agent_path: ["root"], question: "Which?", options: [], multiple: false })]);
    assert.equal(openQuestions(plain)[0]?.preview, undefined);
  });

  it("ends a question with its call, or with a cancel of the agent that asked or of one above it", () => {
    seq = 0;
    const ask = (call_id: string, agent: string[]) => durable("question_asked", { call_id, agent_path: agent, question: `${call_id}?`, options: [], multiple: false }, agent);
    const asked = foldAll([ask("a", ["root"]), ask("b", ["root", "explore"]), ask("c", ["root", "other"])]);
    assert.equal(openQuestions(asked).length, 3);

    const timedOut = fold(asked, durable("tool_call_completed", { call_id: "a", name: "ask_user", ok: false, content: "The tool timed out after 180000ms." }));
    assert.deepEqual(
      openQuestions(timedOut).map((e) => e.callId),
      ["b", "c"],
    );

    // A subagent's cancel reaches it and what is under it, not its siblings.
    const cancelled = fold(timedOut, durable("cancelled", {}, ["root", "explore"]));
    assert.deepEqual(
      openQuestions(cancelled).map((e) => e.callId),
      ["c"],
    );
    assert.deepEqual(openQuestions(fold(cancelled, durable("cancelled"))), []);
  });

  it("makes one budget question of the harness's own event and the question it rides on, whichever comes first", () => {
    // The question's words and options are the harness's (troupe-remote Decision 699):
    // what the limit is for and what it has cost, and sizes and scopes to pick from.
    const question = "turns 40/40 (100%): the turn limit is a safety net against runaway loops and runaway spend.";
    const options = [
      { label: "+10 turns this run", description: "for the run in flight" },
      { label: "no limit this session", description: "lift the turn limit" },
      { label: "stop", description: "stop here" },
    ];

    seq = 0;
    const first = foldAll([
      durable("budget_ask_started", { call_id: "budget-1", dimension: "turns", used: 40, limit: 40, detail: "turns 40/40 (100%)" }),
      durable("question_asked", { call_id: "budget-1", agent_path: ["root"], question, options, multiple: false }),
    ]);

    assert.equal(openQuestions(first).length, 1, "one entry, not two");
    const [q] = openQuestions(first);
    assert.equal(q!.asked, "budget");
    assert.equal(q!.question, question);
    assert.deepEqual(
      q!.options.map((o) => o.label),
      ["+10 turns this run", "no limit this session", "stop"],
    );

    // The other order — a client that subscribed between the two — is the same entry,
    // with the same words and options.
    seq = 0;
    const other = foldAll([
      durable("question_asked", { call_id: "budget-1", agent_path: ["root"], question, options, multiple: false }),
      durable("budget_ask_started", { call_id: "budget-1", dimension: "turns", used: 40, limit: 40, detail: "turns 40/40 (100%)" }),
    ]);
    assert.equal(openQuestions(other).length, 1);
    assert.equal(openQuestions(other)[0]!.asked, "budget");
    assert.equal(openQuestions(other)[0]!.question, question);
    assert.equal(openQuestions(other)[0]!.options.length, 3);

    // A daemon from before the question carried its options sends none; the entry says
    // so, and the panel falls back to the three answers it listens for.
    seq = 0;
    const bare = foldAll([durable("budget_ask_started", { call_id: "budget-1", dimension: "turns", used: 40, limit: 40, detail: "turns 40/40 (100%)" })]);
    assert.equal(openQuestions(bare)[0]!.question, "turns 40/40 (100%)");
    assert.deepEqual(openQuestions(bare)[0]!.options, []);

    // Either answer event closes it; the second changes nothing.
    const closed = foldAll(
      [durable("budget_ask_answered", { call_id: "budget-1", decision: "allow", grant: { turns: 40 } }), durable("question_answered", { call_id: "budget-1", text: "allow" })],
      first,
    );
    assert.deepEqual(openQuestions(closed), []);
    assert.equal((closed.entries[0] as Extract<Entry, { kind: "question" }>).answer, "allow");
  });

  it("shows the harness's notes as notes, not as the person's words", () => {
    seq = 0;
    const state = foldAll([
      durable("user_input", { source: "harness", text: "Your previous reply was cut off" }),
      durable("truncated", { reason: "max_tokens", note: "…" }),
      durable("truncated", { reason: "empty", final: true }),
      durable("truncated", { reason: "max_tokens", calls: 2 }),
      durable("compacted", { summary: "s", reason: "context_overflow" }),
      durable("budget_warning", { dimension: "turns", used: 32, limit: 40, fraction: 0.8, detail: "turns 32/40 (80%)" }),
      durable("compacted", { summary: "s", reason: "manual", command_id: "c-1" }),
    ]);

    assert.deepEqual(
      state.entries.map((e) => e.kind),
      ["system", "system", "system", "system", "system", "system", "system"],
    );
    const texts = state.entries.map((e) => (e as Extract<Entry, { kind: "system" }>).text);
    assert.equal(texts[0], "the harness said: Your previous reply was cut off");
    assert.equal(texts[1], "the reply was cut at the output cap; asking again");
    assert.equal(texts[2], "the reply had no text and no tool call; giving up");
    assert.match(texts[3]!, /2 tool call\(s\) answered with an error/);
    assert.match(texts[4]!, /no longer fit/);
    assert.equal(texts[5], "nearly out: turns 32/40 (80%)");
    assert.equal(texts[6], "conversation compacted, as asked with /compact");
  });

  // troupe #1272: the summary the agent now remembers the folded part by was not shown.
  it("keeps a compaction's summary, the range it folded and the model that wrote it on its line", () => {
    seq = 0;
    const state = foldAll([
      durable("compacted", { summary: "Asked for a release.\n\nChanged mix.exs.", reason: "manual", command_id: "c-1", model: "cheap-model", folded_through: 412 }),
      durable("compacted", { summary: "Later work.", reason: "threshold", folded_through: 900 }),
    ]);

    const [manual, threshold] = state.entries as Extract<Entry, { kind: "system" }>[];
    assert.equal(manual!.text, "conversation compacted, as asked with /compact: cheap-model summarised everything through event 412");
    assert.deepEqual(manual!.compaction, { summary: "Asked for a release.\n\nChanged mix.exs.", through: 412, model: "cheap-model" });
    assert.equal(threshold!.text, "conversation compacted: everything through event 900 summarised");
    assert.deepEqual(threshold!.compaction, { summary: "Later work.", through: 900, model: undefined });
  });

  // troupe #1273: a summary cut off is asked again, and only how that ended is a line.
  it("draws nothing for a summary asked again, and the cut-off failure as the one line", () => {
    seq = 0;
    const cut = (more: Record<string, unknown>) =>
      durable("compaction_failed", { reason: "threshold", truncated: true, error: "the summary was cut off at its cap of 4000 tokens twice", ...more });
    const state = foldAll([cut({ asked_again: true, error: "the summary was cut off at its cap of 2000 tokens; it is asked again" }), cut({})]);

    assert.deepEqual(
      state.entries.map((e) => (e as Extract<Entry, { kind: "system" }>).text),
      ["conversation not compacted: the summary was cut off at its cap of 4000 tokens twice; it goes on as it was"],
    );
  });

  it("names the person and the tools when somebody's own tools are offered to the session (troupe #668)", () => {
    seq = 0;
    // As `Troupe.Session.ClientTools` writes it: the person is `actor`, there is no `subject`.
    const state = foldAll([
      durable(
        "session_tainted",
        { kind: "personal_connector", tools: ["client.notes.read", "client.notes.search"], actor: "ada@example.test" },
        ["root"],
        "ada@example.test",
      ),
      durable("session_tainted", { kind: "personal_connector" }),
    ]);

    assert.deepEqual(
      state.entries.map((e) => (e.kind === "system" ? e.text : e.kind)),
      [
        "ada@example.test offered tools that run on their own machine: client.notes.read, client.notes.search",
        "somebody offered tools that run on their own machine",
      ],
    );
  });

  it("names the person by their name where the taint carries one, and by their subject where not", () => {
    seq = 0;
    // A plane whose subject claim is opaque: the subject is an identifier, the name is the person.
    const state = foldAll([
      durable("session_tainted", { kind: "personal_connector", tools: ["client.notes.search"], actor: "00u1a2b3c4", display_name: "Ada Lovelace" }, ["root"], "00u1a2b3c4"),
      durable("session_tainted", { kind: "personal_connector", tools: ["client.notes.search"], actor: "00u1a2b3c4", display_name: "" }, ["root"], "00u1a2b3c4"),
    ]);

    assert.deepEqual(
      state.entries.map((e) => (e.kind === "system" ? e.text : e.kind)),
      ["Ada Lovelace offered tools that run on their own machine: client.notes.search", "00u1a2b3c4 offered tools that run on their own machine: client.notes.search"],
    );
  });

  it("says whose tools left the session, how many and why (troupe #592)", () => {
    seq = 0;
    const gone = durable("tools_unregistered", {
      tools: ["client.notes.read", "client.notes.search"],
      connection: "#PID<0.1.0>",
      reason: "disconnected",
      actor: "ada@example.test",
    });
    const state = foldAll([
      { ...gone, actor: { kind: "user", subject: "ada@example.test", display_name: "Ada" } },
      {
        ...durable("tools_unregistered", { tools: ["client.notes.read"], connection: "#PID<0.2.0>", reason: "unregistered", actor: "ada@example.test" }),
        actor: { kind: "system" },
      },
      { ...durable("tools_unregistered", { tools: ["client.mail.send"], connection: "#PID<0.3.0>", reason: "disconnected" }), actor: { kind: "system" } },
    ]);

    assert.deepEqual(
      state.entries.map((e) => (e.kind === "system" ? e.text : e.kind)),
      [
        "Ada's 2 tools are no longer offered to the session, because their client left: client.notes.read, client.notes.search",
        "ada@example.test's tool client.notes.read is no longer offered to the session, because they took their tools back",
        "somebody's tool client.mail.send is no longer offered to the session, because their client left",
      ],
    );
  });

  it("shows a config note as the harness's sentence (troupe #644)", () => {
    seq = 0;
    const message =
      "Your organisation caps a model call's output at 1,000 tokens (https://plane.example.com), so reasoning is off for this session: " +
      "reasoning_effort high asks for 16,384 tokens of thinking, and less than 1,024 is left beside the answer.";
    const state = foldAll([
      durable("config_note", { key: "max_tokens", message, source: "https://plane.example.com", limit: 1000, model: "claude-opus-5-5", effort: "high", thinking: 0 }),
    ]);

    assert.deepEqual(
      state.entries.map((e) => e.kind),
      ["system"],
    );
    assert.equal((state.entries[0] as Extract<Entry, { kind: "system" }>).text, message);
  });

  it("says a comment on an artifact the session published, with who, which and what (troupe #62)", () => {
    seq = 0;
    const state = foldAll([
      durable("artifact_commented", { artifact: { id: "art-1", title: "Plan" }, comment: { id: "c-1", author: { subject: "cy@example.test", display_name: "Cy" }, body: "Can you add last quarter?", created_at: "2026-11-16T09:00:00Z" } }),
    ]);
    assert.deepEqual(
      state.entries.map((e) => e.kind),
      ["system"],
    );
    assert.equal((state.entries[0] as Extract<Entry, { kind: "system" }>).text, "Cy commented on “Plan”: Can you add last quarter?");
  });

  it("says a session given to its team and taken back, and keeps whose it is now (troupe #1169)", () => {
    seq = 0;
    const given = foldAll([durable("session_visibility_changed", { visibility: "team", by: "ada@example.test", by_name: "Ada" })]);
    assert.equal(given.visibility, "team");
    assert.equal((given.entries[0] as Extract<Entry, { kind: "system" }>).text, "Ada gave this session to the team: everyone on it can open it");

    const taken = foldAll([
      durable("session_visibility_changed", { visibility: "team", by: "ada@example.test" }),
      durable("session_visibility_changed", { visibility: "private", by: "ada@example.test" }),
    ]);
    assert.equal(taken.visibility, "private");
    assert.equal(
      (taken.entries[1] as Extract<Entry, { kind: "system" }>).text,
      "ada@example.test took this session back from the team: only they and the people invited can open it",
    );
    assert.equal(foldAll([]).visibility, undefined);
  });

  it("says the organisation's memory changed under a running session as the harness's sentence (troupe #55)", () => {
    seq = 0;
    const message = "The organisation's memory changed: the team design's memory is now version 6 (it was 5). Read from this turn on.";
    const state = foldAll([durable("memory_changed", { changes: [{ scope: "team", name: "design", from: 5, to: 6 }], message })]);

    assert.deepEqual(
      state.entries.map((e) => e.kind),
      ["system"],
    );
    assert.equal((state.entries[0] as Extract<Entry, { kind: "system" }>).text, message);
  });

  it("streams the daemon's reasoning into the thinking pane, and a waiting agent needs you", () => {
    seq = 0;
    const state = foldAll([ephemeral("llm_delta", { kind: "reasoning", text: "let me " }), ephemeral("llm_delta", { kind: "reasoning", text: "think" })]);
    assert.equal(state.thinking, "let me think");
    assert.equal(needsYou(fold(state, ephemeral("agent_state", { state: "waiting" }))), true);
    assert.equal(isBusy(fold(state, ephemeral("agent_state", { state: "waiting" }))), false);
  });

  it("keeps the reasoning it saw stream where the reply lands, with how long it took, and a replay draws the logged reasoning (troupe #474, #659)", () => {
    seq = 0;
    const reply = durable("llm_response", {
      message: { role: "assistant", content: [{ type: "reasoning", provider: "openai", text: "the parser drops a line" }, { type: "text", text: "Fixed." }] },
    });
    let live = fold(emptyTranscript, durable("user_input", { text: "fix it", source: "user" }));
    live = fold(live, ephemeral("llm_delta", { kind: "reasoning", text: "the parser " }), { now: 1_000 });
    live = fold(live, ephemeral("llm_delta", { kind: "reasoning", text: "drops a line" }), { now: 5_000 });
    live = fold(live, reply, { now: 13_000 });
    assert.deepEqual(
      live.entries.map((e) => e.kind),
      ["user", "reasoning", "assistant"],
    );
    const thought = live.entries[1] as Extract<Entry, { kind: "reasoning" }>;
    assert.equal(thought.text, "the parser drops a line");
    assert.equal(thought.ms, 12_000);
    assert.equal(live.thinking, "");
    assert.equal(live.thinkingAt, undefined);

    // The log's reply carries its reasoning block and nothing streamed: the block is the
    // entry, with no time to say, as a replayed or late-attached session draws it.
    const replay = foldAll([durable("user_input", { text: "fix it", source: "user" }), reply]);
    assert.deepEqual(
      replay.entries.map((e) => e.kind),
      ["user", "reasoning", "assistant"],
    );
    const logged = replay.entries[1] as Extract<Entry, { kind: "reasoning" }>;
    assert.equal(logged.text, "the parser drops a line");
    assert.equal(logged.ms, undefined);
  });

  it("draws no reasoning on replay from a redacted block, an empty one or a subagent's reply (troupe #659)", () => {
    seq = 0;
    const redacted = durable("llm_response", {
      message: { role: "assistant", content: [{ type: "reasoning", provider: "anthropic", text: "", redacted: true }, { type: "reasoning", provider: "openai", text: "  " }, { type: "text", text: "Done." }] },
    });
    const child = durable("llm_response", { message: { role: "assistant", content: [{ type: "reasoning", provider: "openai", text: "the child's thought" }, { type: "text", text: "child" }] } }, ["root", "child"]);
    const replay = foldAll([durable("user_input", { text: "go", source: "user" }), redacted, child]);
    assert.equal(
      replay.entries.some((e) => e.kind === "reasoning"),
      false,
    );
  });

  it("times a call from the events that start and end it", () => {
    seq = 0;
    const started = durable("tool_call_started", { call_id: "t", name: "shell", args: { command: "mix test" } });
    const completed = durable("tool_call_completed", { call_id: "t", ok: true, content: "1 test" });
    started.ts = "2026-10-12T10:00:00.000Z";
    completed.ts = "2026-10-12T10:00:07.500Z";
    const tool = foldAll([started, completed]).entries[0] as Extract<Entry, { kind: "tool" }>;
    assert.equal(tool.endedAt! - tool.startedAt!, 7_500);
  });

  it("counts the root agent's phases of a turn for the curtain line, and starts again with the next turn", () => {
    seq = 0;
    let state = fold(emptyTranscript, durable("user_input", { text: "go", source: "user" }), { now: 500 });
    state = fold(state, ephemeral("agent_state", { state: "thinking" }), { now: 1_000 });
    state = fold(state, ephemeral("agent_state", { state: "thinking" }), { now: 2_000 });
    assert.deepEqual(state.curtain, { phases: { thinking: 1 }, since: 1_000, sentAt: 500, requestAt: undefined, byteAt: undefined, turn: 1, turnAt: 500 });
    state = fold(state, ephemeral("agent_state", { state: "acting" }), { now: 3_000 });
    state = fold(state, ephemeral("agent_state", { state: "thinking" }), { now: 4_000 });
    // A subagent's state is its own and no phase of the root's.
    state = fold(state, ephemeral("agent_state", { state: "acting" }, ["root", "helper#1"]), { now: 5_000 });
    assert.deepEqual(state.curtain, { phases: { thinking: 2, acting: 1 }, since: 4_000, sentAt: 500, requestAt: undefined, byteAt: undefined, turn: 1, turnAt: 500 });
    state = fold(state, durable("user_input", { text: "again", source: "user" }));
    assert.deepEqual(state.curtain.phases, {});
    // A turn is counted, which is what the lines' order is shuffled from; the harness's own note is none.
    assert.equal(state.curtain.turn, 2);
    state = fold(state, durable("user_input", { text: "cut", source: "harness" }));
    assert.equal(state.curtain.turn, 2);
  });

  it("stamps the prompt, the daemon's request and its first byte, for what a screen says it waits on", () => {
    seq = 0;
    let state = fold(emptyTranscript, durable("user_input", { text: "go", source: "user" }), { now: 500 });
    assert.deepEqual([state.curtain.sentAt, state.curtain.requestAt, state.curtain.byteAt], [500, undefined, undefined]);
    // The harness's own note to the model is no prompt.
    state = fold(state, durable("user_input", { text: "cut", source: "harness" }), { now: 600 });
    assert.equal(state.curtain.sentAt, 500);
    state = fold(state, durable("llm_request", { model: "m" }), { now: 1_000 });
    assert.deepEqual([state.curtain.sentAt, state.curtain.requestAt, state.curtain.byteAt], [500, 1_000, undefined]);
    state = fold(state, ephemeral("llm_delta", { kind: "text", text: "a" }), { now: 2_000 });
    state = fold(state, ephemeral("llm_delta", { kind: "text", text: "b" }), { now: 3_000 });
    assert.equal(state.curtain.byteAt, 2_000);
    // A reply that never streamed, and a model error, are bytes too; a turn's end clears all.
    state = fold(state, durable("llm_request", { model: "m" }), { now: 4_000 });
    assert.deepEqual([state.curtain.requestAt, state.curtain.byteAt], [4_000, undefined]);
    state = fold(state, durable("llm_error", { reason: "no key" }), { now: 5_000 });
    assert.equal(state.curtain.byteAt, 5_000);
    state = fold(state, durable("turn_ended", { reason: "llm_error" }), { now: 6_000 });
    assert.deepEqual([state.curtain.sentAt, state.curtain.requestAt, state.curtain.byteAt], [undefined, undefined, undefined]);
  });

  it("ends a turn the root failed as a failure, with what it raised, until the next turn starts (Decision 727)", () => {
    seq = 0;
    const raised = "** (Protocol.UndefinedError) protocol Enumerable not implemented for \"not a list\"";
    const failed = foldAll([
      durable("user_input", { text: "carry on", source: "user" }),
      ephemeral("agent_state", { state: "thinking" }),
      durable("agent_restarted", { replayed_events: 3 }),
      durable("turn_ended", { reason: "agent_failed", detail: raised }),
    ]);
    assert.deepEqual(failed.failed, { reason: "agent_failed", detail: raised });
    const last = failed.entries.at(-1) as Extract<Entry, { kind: "system" }>;
    assert.equal(last.type, "agent_failed");
    assert.equal(last.text, `the agent kept crashing and the session stopped: ${raised}`);
    // It wrote no word of being at rest before it went: the end of the turn is that word.
    assert.equal(isBusy(failed), false);

    // An ordinary end of a turn is a rest and says nothing, and neither does a subagent's.
    const rest = foldAll([durable("user_input", { text: "hi", source: "user" }), durable("turn_ended", {})]);
    assert.equal(rest.failed, undefined);
    assert.equal(rest.entries.length, 1);
    const child = foldAll([durable("turn_ended", { reason: "agent_failed", detail: "x" }, ["root", "child#1"])]);
    assert.equal(child.failed, undefined);

    // The next input starts a turn, and the failure is behind it.
    assert.equal(fold(failed, durable("user_input", { text: "again", source: "user" })).failed, undefined);
  });

  it("says where an event the agent could not read was skipped, and is no longer failed (troupe #1053)", () => {
    seq = 0;
    const before = foldAll([
      durable("user_input", { text: "copy the ledger", source: "user" }),
      durable("llm_response", { message: { role: "assistant", content: [{ type: "text", text: "Copied." }] } }),
      durable("tool_results", { results: "not a list" }),
      durable("llm_response", { message: { role: "assistant", content: [{ type: "text", text: "Checked." }] } }),
      durable("turn_ended", { reason: "agent_failed", detail: "raised" }),
    ]);
    const at = "2026-11-18T09:15:00Z";
    const repaired = fold(before, durable("log_repaired", { event: 3, at, by: "alice" }));
    assert.equal(repaired.failed, undefined);
    const i = repaired.entries.findIndex((e) => e.kind === "system" && e.type === "log_repaired");
    const line = repaired.entries[i] as Extract<Entry, { kind: "system" }>;
    assert.equal(line.text, `An event from ${when(at)} could not be read and was skipped`);
    // Where the skipped event was: after what came before it, before what came after.
    assert.ok(repaired.entries.slice(0, i).every((e) => e.seq < 3));
    assert.ok(repaired.entries.slice(i + 1).every((e) => e.seq > 3));
    assert.ok(i < repaired.entries.length - 1);
  });
});

describe("the goal and its loop (issue #59)", () => {
  it("keeps the goal until it is cleared, and says each change once in the transcript", () => {
    seq = 0;
    const set = foldAll([durable("goal_set", { text: "the notes build", command_id: "c-1" })]);
    assert.equal(set.goal, "the notes build");
    const replaced = fold(set, durable("goal_set", { text: "only the changelog", command_id: "c-2" }));
    assert.equal(replaced.goal, "only the changelog");
    const cleared = fold(replaced, durable("goal_cleared", { command_id: "c-3" }));
    assert.equal(cleared.goal, undefined);
    assert.deepEqual(
      cleared.entries.map((e) => (e as Extract<Entry, { kind: "system" }>).text),
      ["goal: the notes build", "goal: only the changelog", "goal cleared"],
    );
  });

  it("follows a loop from its start through its iterations to how it ended, in place of the loop's own input", () => {
    seq = 0;
    const running = foldAll([
      durable("goal_set", { text: "g" }),
      durable("loop_started", { loop_id: "loop-1", max_iterations: 5, max_failures: 3, goal: "g" }),
      durable("loop_iteration_started", { loop_id: "loop-1", iteration: 1, command_id: "l-1" }),
      durable("input_accepted", { command_id: "l-1" }),
      durable("user_input", { source: "loop", text: "Work towards the goal.", command_id: "l-1" }),
      durable("loop_iteration_finished", { loop_id: "loop-1", iteration: 1, outcome: "failed", detail: "model request failed" }),
      durable("loop_iteration_started", { loop_id: "loop-1", iteration: 2, command_id: "l-2" }),
    ]);
    assert.deepEqual(
      { id: running.loop?.id, state: running.loop?.state, iteration: running.loop?.iteration, max: running.loop?.max },
      { id: "loop-1", state: "running", iteration: 2, max: 5 },
    );
    assert.deepEqual(
      running.entries.map((e) => (e.kind === "system" ? e.text : e.kind)),
      ["goal: g", "loop: up to 5 iterations towards the goal", "loop iteration 1/5", "loop iteration 1 failed — model request failed", "loop iteration 2/5"],
    );

    const done = fold(running, durable("loop_stopped", { loop_id: "loop-1", reason: "goal_complete", iterations: 2, summary: "the build is green" }));
    assert.equal(done.loop?.state, "stopped");
    assert.equal(loopEnding(done.loop!), "loop done after 2 iterations: the goal is met — the build is green");
    const asked = fold(running, durable("loop_stopped", { loop_id: "loop-1", reason: "requested", iterations: 2 }));
    assert.equal((asked.entries.at(-1) as Extract<Entry, { kind: "system" }>).text, "loop stopped after 2 iterations: stopped on request");
  });

  it("takes the session's word that a loop the log still has running is over, and only for that loop", () => {
    seq = 0;
    const state = foldAll([durable("loop_started", { loop_id: "loop-2", max_iterations: 3 }), durable("loop_iteration_started", { loop_id: "loop-2", iteration: 1 })]);
    const answer = { loop_id: "loop-2", state: "stopped", iteration: 1, max_iterations: 3, reason: "interrupted" };
    const settled = settleLoop(state.loop, answer);
    assert.equal(settled?.state, "stopped");
    assert.equal(loopEnding(settled!), "loop stopped after 1 iteration: the session stopped while it ran");
    assert.equal(settleLoop(state.loop, { ...answer, loop_id: "loop-1" }), state.loop);
    assert.equal(settleLoop(state.loop, { ...answer, state: "running" }), state.loop);
    assert.equal(settleLoop(state.loop, null), state.loop);
  });
});

describe("the files a session did not read (troupe Decision 826)", () => {
  it("says which agent and skill files a start left out, how many, and why, as a note", () => {
    seq = 0;
    const bundle = "the session's bundle has an agent named build, and on a pod the bundle's beats a repository's unless the profile allows the repository's";
    const shipped = "plan is an agent Troupe ships, and on a pod Troupe's own beats a repository's unless the profile allows the repository's";
    const state = foldAll([
      durable("files_skipped", {
        files: [
          { kind: "agent", name: "build", path: "/w/.troupe/agents/build.md", reason: bundle },
          { kind: "agent", name: "plan", path: "/w/.troupe/agents/plan.md", reason: shipped },
        ],
      }),
    ]);
    const note = state.entries.at(-1);
    assert.equal(note?.kind, "system");
    assert.equal(note?.kind === "system" ? note.text : "", `2 agents not read here: agent build (/w/.troupe/agents/build.md): ${bundle}; agent plan (/w/.troupe/agents/plan.md): ${shipped}`);

    // A worktree's: one reason for every file the main checkout has not committed, said once.
    const uncommitted = "not committed in /main, the checkout this worktree belongs to, and a worktree reads only what the checkout has committed: commit it to use it here";
    const worktree = foldAll([
      durable("files_skipped", {
        files: [
          { kind: "agent", name: "draft", path: "/main/.troupe/agents/draft.md", reason: uncommitted },
          { kind: "skill", name: "tidy", path: "/main/.troupe/skills/tidy/SKILL.md", reason: uncommitted },
        ],
      }),
    ]);
    const said = worktree.entries.at(-1);
    assert.equal(
      said?.kind === "system" ? said.text : "",
      `1 agent and 1 skill not read here: agent draft (/main/.troupe/agents/draft.md), skill tidy (/main/.troupe/skills/tidy/SKILL.md): ${uncommitted}`,
    );

    // An empty list is the files gone, or read now.
    const gone = foldAll([durable("files_skipped", { files: [] })]);
    const empty = gone.entries.at(-1);
    assert.equal(empty?.kind === "system" ? empty.text : "", "no agent or skill file is skipped now");
  });
});

describe("who is here (#58)", () => {
  const presence = (subject: string, state: string, via?: string) =>
    ephemeral("presence", { subject, display_name: subject, state, ...(via ? { via } : {}) });

  it("keeps a person attached twice under the same via as one entry while either is attached", () => {
    const twice = foldAll([presence("bo", "joined", "plane"), presence("bo", "joined", "plane")]);
    assert.deepEqual(presentMembers(twice).map((p) => p.subject), ["bo"]);

    const once = fold(twice, presence("bo", "left", "plane"));
    assert.deepEqual(presentMembers(once).map((p) => p.subject), ["bo"]);

    const gone = fold(once, presence("bo", "left", "plane"));
    assert.deepEqual(presentMembers(gone), []);
  });

  it("keeps the same person under another via apart, and a state change does not count as an attachment", () => {
    const state = foldAll([presence("bo", "joined"), presence("bo", "joined", "plane"), presence("bo", "typing", "plane"), presence("bo", "left", "plane")]);
    assert.deepEqual(
      presentMembers(state).map((p) => [p.subject, p.via ?? "here"]),
      [["bo", "here"]],
    );
  });
});

// A replay folded at once works on a list of its own, changed in place (troupe #1274): the
// state it comes to is the one folding each event in turn comes to, and the list is frozen
// once it is handed back, so nothing after it writes to a state already set.
describe("a replay folded at once", () => {
  const NOW = Date.parse("2026-11-28T12:00:00Z");
  const oneByOne = (events: TroupeEvent[], from: TranscriptState = emptyTranscript) => events.reduce((s, e) => fold(s, e, { now: NOW }), from);

  // Every kind of event that changes an entry already drawn, found by its call, its name,
  // its id or its path, many times over.
  function longReplay(turns: number): TroupeEvent[] {
    seq = 0;
    const events: TroupeEvent[] = [durable("session_created", { profile: "dev" })];
    for (let t = 0; t < turns; t++) {
      const call = (c: string) => `t${t}-${c}`;
      const child = ["root", `helper-${t % 3}`];
      events.push(
        durable("user_input", { source: "user", text: `turn ${t}` }),
        ephemeral("llm_delta", { kind: "thinking", text: "hm" }),
        durable("llm_response", { message: { content: [{ type: "text", text: `on it ${t}` }] }, model: "m" }),
        durable("tool_call_started", { call_id: call("read"), name: "read_file", args: { path: "a" } }),
        durable("approval_requested", { call_id: call("bash"), tool: "bash", args: { command: "ls" } }),
        durable("tool_call_completed", { call_id: call("read"), ok: true, content: "a" }),
        durable("approval_decided", { call_id: call("bash"), decision: t % 2 === 0 ? "allow" : "deny" }),
        durable("approval_resolved", { call_id: call("bash"), resolved_by: "bo" }),
        durable("question_asked", { call_id: call("ask"), question: "which?", options: ["a", "b"] }),
        ...(t % 4 === 0 ? [] : [durable("question_answered", { call_id: call("ask"), text: "a" })]),
        durable("tool_call_started", { call_id: call("show"), name: "show", args: { name: `doc-${t % 5}`, content: "x" } }),
        durable("scratch_updated", { call_id: call("show"), name: `doc-${t % 5}`, version: t + 1, size: 1 }),
        durable("tool_call_completed", { call_id: call("show"), ok: true, content: "shown" }),
        durable("scratch_updated", { name: `doc-${t % 5}`, version: t + 2, size: 2 }),
      );
      // A delegation and its child's first message, in either order.
      const brief = { call_id: call("task"), agent: child[1], child_path: child, task: `job ${t}`, wait: t % 2 === 0 };
      if (t % 2 === 0) events.push(durable("delegation_started", brief), durable("user_input", { source: "user", text: `job ${t}` }, child));
      else events.push(durable("user_input", { source: "user", text: `job ${t}` }, child), durable("delegation_started", brief));
      events.push(
        durable("approval_requested", { call_id: call("child"), tool: "bash", args: {} }, child),
        durable("tool_call_started", { call_id: call("finish"), name: "finish", args: {} }, child),
        durable("tool_call_completed", { call_id: call("finish"), ok: true, content: "done" }, child),
        durable("agent_done", { reason: "finished", report: { ran: true, changed: { files: [`f${t}.ts`] } } }, child),
        durable("tool_call_completed", { call_id: call("task"), ok: true, content: "done" }),
      );
      // A budget question asked, cancelled and asked again under the same id.
      if (t % 3 === 0) {
        events.push(
          durable("budget_ask_started", { call_id: `budget-${t}`, detail: "turns", limit: "turns" }),
          durable("question_asked", { call_id: `budget-${t}`, question: "more?", options: ["allow", "deny"] }),
          durable("cancelled", { reason: "user" }),
          durable("budget_ask_started", { call_id: `budget-${t}`, detail: "turns", limit: "turns" }),
          durable("question_asked", { call_id: `budget-${t}`, question: "more again?", options: ["allow", "deny"] }),
          durable("budget_ask_answered", { call_id: `budget-${t}`, decision: "allow" }),
        );
      }
      const draft = { name: `report-${t % 2}`, schedule: "0 9 * * 1" };
      events.push(
        durable("proposal_made", { id: `p${t % 7}`, kind: "trigger", draft }),
        durable("proposal_made", { id: `p${t % 7}`, kind: "trigger", draft }),
        ...(t % 7 === 6 ? [durable("proposal_answered", { id: `p${t % 7}`, decision: "never" })] : []),
        durable("turn_ended", { turn: { calls: 2, input_tokens: 10, output_tokens: 5, cost_micros: 3 } }),
      );
      if (t % 10 === 9) events.push(durable("log_repaired", { at: "2026-11-28T11:00:00Z", event: seq - 20 }));
    }
    return events;
  }

  it("comes to the state folding each event in turn comes to", () => {
    const events = longReplay(400);
    assert.ok(events.length > 10_000);
    const once = foldMany(emptyTranscript, events, { now: NOW });
    assert.deepEqual(once, oneByOne(events));
    // The events above change entries, not only add them.
    assert.ok(once.entries.some((en) => en.kind === "brief"));
    assert.ok(once.entries.some((en) => en.kind === "approval" && en.resolvedBy === "bo"));
    assert.ok(once.entries.some((en) => en.kind === "question" && en.asked === "budget" && en.question === "more again?" && !en.closed));
    assert.ok(once.entries.some((en) => en.kind === "proposal" && en.decision === "never"));
    assert.ok(once.entries.some((en) => en.kind === "tool" && en.name === "finish" && en.changed !== undefined));
    // And again on top of a state that already has entries, and one with history before it.
    const tail = longReplay(20).map((e) => (isDurable(e) ? { ...e, seq: e.seq + 100_000 } : e));
    assert.deepEqual(foldMany(once, tail, { now: NOW }), oneByOne(tail, once));
    const fromCheckpoint: TranscriptState = { ...emptyTranscript, earlier: { through: 100_000, from: 100_001, more: true, events: [], drawn: 0, late: [], seeded: [] } };
    const answers = [...tail, durable("tool_call_completed", { call_id: "before-the-checkpoint", ok: true, content: "late" })];
    const paged = foldMany(fromCheckpoint, answers, { now: NOW });
    assert.deepEqual(paged, oneByOne(answers, fromCheckpoint));
    assert.equal(paged.earlier?.late.at(-1)?.data["call_id"], "before-the-checkpoint");
  });

  // Every log the repository's root records, which the image build is not given.
  const fixtures = new URL("../../../../../test/fixtures/", import.meta.url);
  it("comes to the state each recorded log folds to one event at a time", { skip: existsSync(fixtures) ? false : "the recorded logs are at the repository's root, outside this build" }, () => {
    const root = fixtures;
    const logs = readdirSync(root, { recursive: true, encoding: "utf8" }).filter((f) => f.endsWith(".jsonl"));
    assert.ok(logs.length > 10);
    for (const name of logs) {
      const events = readFileSync(new URL(name.replaceAll("\\", "/"), root), "utf8")
        .split(/\r?\n/)
        .filter((line) => line.trim() !== "")
        .map((line) => JSON.parse(line) as TroupeEvent);
      assert.deepEqual(foldMany(emptyTranscript, events, { now: NOW }), oneByOne(events), name);
    }
  });

  it("hands back a frozen list that a later fold copies rather than changes", () => {
    seq = 0;
    const started = foldMany(emptyTranscript, [durable("user_input", { source: "user", text: "go" }), durable("tool_call_started", { call_id: "c1", name: "read_file", args: {} })]);
    assert.ok(Object.isFrozen(started.entries));
    const before = structuredClone(started.entries);
    const later = fold(started, durable("tool_call_completed", { call_id: "c1", ok: true, content: "read" }));
    const again = foldMany(started, [durable("llm_response", { message: { content: [{ type: "text", text: "done" }] } })]);
    assert.deepEqual(started.entries, before);
    assert.notEqual(later.entries, started.entries);
    assert.notEqual(again.entries, started.entries);
    assert.equal(later.entries.find((en) => en.kind === "tool")?.ok, true);
    assert.equal(again.entries.length, 3);
  });
});

describe("several questions asked at once", () => {
  const questions = [
    { id: "a", question: "A?", options: [{ label: "x", description: null }], multiple: false, required: true },
    { id: "b", question: "B?", options: [], multiple: true, required: false },
  ];
  const asked = () => durable("question_asked", { call_id: "q-batch", question: "2 questions:", options: [], multiple: false, questions });
  const entryOf = (state: TranscriptState) => state.entries.find((e) => e.kind === "question") as Extract<Entry, { kind: "question" }>;

  it("fold into one open question with its parts, and the answers close it", () => {
    const open = foldMany(emptyTranscript, [asked()]);
    assert.equal(openQuestions(open).length, 1);
    assert.deepEqual(entryOf(open).questions, questions);

    const done = fold(open, durable("question_answered", { call_id: "q-batch", text: "a: x", answers: { a: "x" } }));
    assert.deepEqual(openQuestions(done), []);
    assert.deepEqual(entryOf(done).answers, { a: "x" });
  });

  it("leave a list that is not questions to the prompt that says them all", () => {
    const state = foldMany(emptyTranscript, [durable("question_asked", { call_id: "q-bad", question: "2 questions:", options: [], multiple: false, questions: [{ id: "a" }] })]);
    assert.equal(entryOf(state).questions, undefined);
    assert.equal(entryOf(state).question, "2 questions:");
  });
});
