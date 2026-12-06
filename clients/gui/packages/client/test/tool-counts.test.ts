// The session's tool and skill counts (troupe #1380), as this client folds them: the same
// cases the harness's fold is held to (`Troupe.Session.CheckpointTest`, "the session's
// calls"), and the recorded session whose calls cross its checkpoint
// (test/fixtures/checkpoints/calls.jsonl), which the harness wrote.

import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import { describe, it } from "node:test";
import { callWords, countedWords, emptyTranscript, fold, foldMany, fromCheckpoint, ruleNames, skillRows, toolGroups } from "../src/index.js";
import type { DurableEvent, TranscriptState } from "../src/index.js";

let seq = 0;
const ev = (type: string, agent: string[], data: Record<string, unknown>): DurableEvent => ({
  seq: ++seq,
  prev_hash: null,
  ts: "2026-12-03T10:00:00Z",
  actor: { kind: "system" },
  agent,
  type,
  v: 1,
  data,
});

/** One call, started and ended by `agent`, what it ended with in `done`. */
const call = (agent: string[], id: string, name: string, done: Record<string, unknown>): DurableEvent[] => [
  ev("tool_call_started", agent, { call_id: id, name, args: {} }),
  ev("tool_call_completed", agent, { call_id: id, name, content: "", ...done }),
];

const foldAll = (events: DurableEvent[]): TranscriptState => events.reduce((s, e) => fold(s, e), emptyTranscript);
const root = ["root"];
const child = ["root", "general#1"];

describe("the session's calls", () => {
  it("a session with no call counts no tool and no skill, and says so", () => {
    const counts = emptyTranscript.toolCounts;
    assert.deepEqual(counts, { tools: {}, skills: {} });
    assert.deepEqual(toolGroups(counts), []);
  });

  it("each tool by the name it was called by, every agent's, with how many failed", () => {
    const counts = foldAll([
      ...call(root, "c1", "read_file", { ok: true }),
      ...call(root, "c2", "read_file", { ok: false }),
      ...call(root, "c3", "mcp.jira.search_issues", { ok: true }),
      ...call(root, "c4", "pick_colour", { ok: true }),
      ...call(child, "c5", "read_file", { ok: true }),
      ...call([...child, "explore#1"], "c6", "mcp.jira.search_issues", { ok: false }),
      ...call(root, "c7", "shell", { ok: true, exit_status: 1 }),
      ...call(root, "c8", "shell", { ok: true, timed_out: true }),
    ]).toolCounts;
    assert.deepEqual(counts.tools, {
      read_file: { calls: 3, failed: 1 },
      "mcp.jira.search_issues": { calls: 2, failed: 1 },
      pick_colour: { calls: 1, failed: 0 },
      shell: { calls: 2, failed: 1 },
    });
    assert.deepEqual(counts.skills, {});
  });

  it("a call the harness closed is a call and no failure, and one run again counts once", () => {
    const counts = foldAll([
      ev("tool_call_started", root, { call_id: "c1", name: "shell", args: {} }),
      ev("agent_restarted", root, { interrupted: true, incomplete_calls: ["c1"] }),
      ev("tool_call_completed", root, { call_id: "c1", name: "shell", ok: false, closed: "interrupted", content: "" }),
      ev("tool_call_started", root, { call_id: "c2", name: "read_file", args: {} }),
      ev("agent_restarted", root, { interrupted: false, incomplete_calls: ["c2"] }),
      ...call(root, "c2", "read_file", { ok: true }),
      ...call(root, "c3", "read_file", { ok: false, closed: "cancelled" }),
    ]).toolCounts;
    assert.deepEqual(counts.tools, { shell: { calls: 1, failed: 0 }, read_file: { calls: 2, failed: 0 } });
  });

  it("a skill read twice counts 2, and a name the skill tool could not read counts none", () => {
    const counts = foldAll([
      ...call(root, "c1", "skill", { ok: true, skill: "deploy" }),
      ...call(child, "c2", "skill", { ok: true, skill: "deploy" }),
      ...call(root, "c3", "skill", { ok: true, skill: "release-notes" }),
      ...call(root, "c4", "skill", { ok: false }),
    ]).toolCounts;
    assert.deepEqual(counts.skills, { deploy: 2, "release-notes": 1 });
    assert.deepEqual(counts.tools, { skill: { calls: 4, failed: 1 } });
    assert.deepEqual(skillRows(counts), [
      { name: "deploy", calls: 2 },
      { name: "release-notes", calls: 1 },
    ]);
  });

  it("lists the tools no server offers first, then each server's under it, most calls first", () => {
    const counts = {
      tools: {
        read_file: { calls: 27, failed: 0 },
        shell: { calls: 41, failed: 2 },
        edit_file: { calls: 12, failed: 0 },
        "mcp.jira.search_issues": { calls: 3, failed: 0 },
        "mcp.jira.get_issue": { calls: 3, failed: 1 },
        "mcp.github.list_prs": { calls: 9, failed: 0 },
      },
      skills: {},
    };
    assert.deepEqual(
      toolGroups(counts).map((g) => [g.server, g.calls, g.rows.map((r) => r.label)]),
      [
        [null, 80, ["shell", "read_file", "edit_file"]],
        ["github", 9, ["list_prs"]],
        ["jira", 6, ["get_issue", "search_issues"]],
      ],
    );
    assert.equal(callWords({ calls: 41, failed: 2 }), "41 calls · 2 failed");
    assert.equal(callWords({ calls: 1, failed: 0 }), "1 call");
  });

  it("puts each rule beside the tool it names, and a rule's tool nobody called at no calls", () => {
    const counts = {
      tools: {
        shell: { calls: 4, failed: 0 },
        read_file: { calls: 2, failed: 0 },
        "mcp.jira.search_issues": { calls: 3, failed: 0 },
      },
      skills: {},
    };
    const rule = (tool: string, pattern: string | null, access: string, from: string | null = null) => ({ tool, pattern, access, from, ignored: null });
    const rules = [
      rule("shell", "git push", "deny"),
      rule("shell", "mix test", "allow"),
      rule("web_fetch", null, "deny", "the organisation"),
      rule("mcp", "jira.search_*", "allow"),
      rule("mcp", "github.delete_*", "deny"),
      rule("mcp", "tracker", "ask"),
    ];
    const drawn = toolGroups(counts, rules).map((g) => [g.server, g.rows.map((r) => [r.label, r.calls, r.rules.map((x) => `${x.access} ${x.pattern ?? ""}`.trim())])]);
    assert.deepEqual(drawn, [
      [
        null,
        [
          ["shell", 4, ["deny git push", "allow mix test"]],
          ["read_file", 2, []],
          ["web_fetch", 0, ["deny"]],
        ],
      ],
      ["jira", [["search_issues", 3, ["allow jira.search_*"]]]],
      ["github", [["delete_*", 0, ["deny github.delete_*"]]]],
      ["tracker", [["every tool", 0, ["ask tracker"]]]],
    ]);
    assert.equal(ruleNames({ tool: "mcp", pattern: null }, "mcp.jira.get_issue"), true);
    assert.equal(ruleNames({ tool: "mcp", pattern: "jira" }, "mcp.jira.get_issue"), true);
    assert.equal(ruleNames({ tool: "mcp", pattern: "jira.search_*" }, "mcp.jira.get_issue"), false);
    assert.equal(ruleNames({ tool: "shell", pattern: "git" }, "mcp.shell.git"), false);
  });

  it("a checkpoint that counted no calls counts on from its through, and says so", () => {
    const checkpoint = ev("checkpoint", root, { shape: "session/1", through: 40, compacted: 39, previous: null, summary: "", facts: { turns: 3, cost_micros: 500 } });
    const opened = fromCheckpoint(checkpoint);
    assert.equal(opened.costMicros, 500, "the facts of the shape before the counts are read");
    assert.deepEqual(opened.toolCounts, { tools: {}, skills: {}, after: 40 });
    const on = foldMany(opened, call(root, "c9", "read_file", { ok: true }).map((e, i) => ({ ...e, seq: 41 + i })));
    assert.deepEqual(on.toolCounts.tools, { read_file: { calls: 1, failed: 0 } });
    assert.match(countedWords(on.toolCounts), /^Counted since this session was last summarised/);
    assert.equal(countedWords(emptyTranscript.toolCounts), "Every call in this session since it started, its subagents' too.");
  });
});

const recordings = new URL("../../../../../test/fixtures/checkpoints/", import.meta.url);
const noRecordings = existsSync(recordings) ? false : "the recorded logs are at the repository's root, outside this build";

describe("the recorded session's calls", { skip: noRecordings }, () => {
  it("a failed read and a subagent's read count, from the start and from its checkpoint", () => {
    const log = readFileSync(new URL("calls.jsonl", recordings), "utf8")
      .split(/\r?\n/)
      .filter((line) => line.trim() !== "")
      .map((line) => JSON.parse(line) as DurableEvent);
    const whole = foldAll(log).toolCounts;
    assert.deepEqual(whole.tools["read_file"], { calls: 4, failed: 1 });
    assert.deepEqual(whole.tools["delegate"], { calls: 1, failed: 0 });
    const checkpoint = log.find((e) => e.type === "checkpoint")!;
    const through = checkpoint.data["through"] as number;
    const opened = foldMany(fromCheckpoint(checkpoint), log.filter((e) => e.seq > through)).toolCounts;
    assert.deepEqual(opened, whole);
  });
});
