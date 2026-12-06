// The subagents a session started, one row each, for the backstage's Tasks pane: who it is,
// what it was asked, where it stands and how many calls it made. The delegations say who and
// what; `agent_state` and `agent_done` say where it stands; its `tool_call_completed` events
// say the calls, counted here by agent path because a checkpoint's counts are the session's.

import type { TranscriptState } from "./transcript.js";

export type SubagentState = "running" | "done" | "failed" | "stopped";

export interface SubagentRow {
  /** The agent's path below the root, as `agentState` keys it: `explore#1`. */
  path: string;
  /** The agent's name; the path where no delegation was seen (one before a checkpoint). */
  name: string;
  /** Its brief's goal, else its first brief part, else the task it was handed: one line, whole. */
  doing: string;
  state: SubagentState;
  /** The calls of its the events folded counted. */
  calls: number;
  /** Whether the calls before the checkpoint this view opened from are not in `calls`. */
  partial: boolean;
}

const oneLine = (s: string): string => s.replace(/\s+/g, " ").trim();

const STOPPED = new Set(["stopped", "cancelled", "interrupted"]);

/** A subagent's end in four words: it finished, failed, or was stopped; `undefined` while it runs. */
function stateOf(done: boolean, ended: string | undefined): SubagentState {
  if (!done && ended === undefined) return "running";
  if (ended === undefined || ended === "finished") return "done";
  return STOPPED.has(ended) ? "stopped" : "failed";
}

/** Every subagent the transcript knows, in the order it was started; one a checkpoint alone names comes first. */
export function subagentRows(state: TranscriptState): SubagentRow[] {
  const rows = new Map<string, SubagentRow>();
  const partial = state.earlier !== undefined;
  const row = (path: string): SubagentRow => {
    const was = rows.get(path);
    if (was) return was;
    const made: SubagentRow = { path, name: path, doing: "", state: "running", calls: 0, partial };
    rows.set(path, made);
    return made;
  };
  for (const path of Object.keys(state.agentState)) if (path !== "") row(path);
  for (const en of state.entries) {
    if (en.kind !== "delegation") continue;
    const r = row(en.childPath.slice(1).join("/"));
    const parts = en.brief.filter(([, text]) => text.trim() !== "");
    const goal = parts.find(([name]) => name === "goal") ?? parts[0];
    r.name = en.child;
    r.doing = oneLine(goal ? goal[1] : en.task);
  }
  for (const r of rows.values()) {
    const facts = state.agentFacts[r.path];
    r.state = stateOf(state.agentState[r.path] === "done", facts?.ended);
    r.calls = facts?.calls ?? 0;
  }
  return [...rows.values()];
}
