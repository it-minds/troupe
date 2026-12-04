// The schedules on this computer (troupe #1282), in the words the desktop app says them: a
// prompt the daemon starts a session on at the times a cron says (five fields, UTC), while
// it is up, with its own allow list, budget and turn cap, and a record of its last run.
// The daemon keeps them (`schedule.list`, `.put`, `.set`, `.remove`, `.run`) and says a
// change as `schedules.changed`; nothing here asks a plane. A listing says too whether the
// daemon starts at login, since a schedule fires only while it is up.

import { TroupeRpcError } from "./connection.js";
import { cronOf, cronProblem, scheduleOf, scheduleWords } from "./proposals.js";
import type { ScheduleChoice } from "./proposals.js";
import { errorText, moneyWords } from "./words.js";

/** How a run ended, as the daemon writes it. */
export type LocalRunEnded = "running" | "done" | "refused" | "over_budget" | "turns_spent" | "ended_short" | "failed" | "cancelled" | "interrupted" | "not_started";

/** A schedule's last run: when it fired, its session, and how it ended. */
export interface LocalScheduleRun {
  at: string;
  session_id: string | null;
  ended: LocalRunEnded | string;
  detail?: string | null;
  ended_at?: string | null;
  spent_micros?: number | null;
}

/** A firing that started nothing, because the last run was still awake. */
export interface LocalScheduleSkip {
  at: string;
  reason: string;
  session_id?: string | null;
}

/** One schedule on this computer, as `schedule.list` answers it. */
export interface LocalSchedule {
  name: string;
  cron: string;
  workspace: string;
  agent?: string | null;
  prompt: string;
  allow: string[];
  budget_micros: number;
  max_turns: number;
  enabled: boolean;
  created_at: string;
  /** When it fires next by itself, ISO in UTC; null when it is off. */
  next_at?: string | null;
  last_run?: LocalScheduleRun | null;
  last_skip?: LocalScheduleSkip | null;
}

/** What `schedule.list` answers. */
export interface LocalSchedules {
  schedules: LocalSchedule[];
  /** Whether the daemon starts at login; where it does not, a schedule fires only while something keeps it up. */
  at_login: boolean;
}

/** What `schedule.run` answers: a session started, or why none. */
export interface LocalScheduleRunNow {
  name: string;
  outcome: "started" | "skipped" | "not_started";
  session_id?: string;
  reason?: string;
}

/** The form's fields, as the person types them. */
export interface LocalScheduleFields {
  name: string;
  schedule: ScheduleChoice;
  workspace: string;
  agent: string;
  prompt: string;
  /** One allow rule a line: `shell(git)`, `web_fetch`, `mcp(server.tool)`. */
  allow: string;
  /** Dollars a run. */
  budget: string;
  maxTurns: string;
}

/** What `schedule.put` is sent from the form. */
export interface LocalSchedulePut {
  name: string;
  cron: string;
  workspace: string;
  prompt: string;
  allow: string[];
  budget_micros: number;
  max_turns: number;
  agent?: string;
}

/** The mark beside the list where the daemon does not start at login. */
export const DAEMON_UP_MARK = "Runs only while the daemon is up: turn on start at login";

/** A new schedule's fields: every weekday at 07:00 UTC, in `workspace`, a dollar and 40 turns a run. */
export function blankLocalSchedule(workspace = ""): LocalScheduleFields {
  return { name: "", schedule: { every: "weekdays", hour: 7, day: 1, cron: "0 7 * * 1-5" }, workspace, agent: "", prompt: "", allow: "", budget: "1.00", maxTurns: "40" };
}

/** One listed, as the form edits it. */
export function localScheduleFields(s: LocalSchedule): LocalScheduleFields {
  return {
    name: s.name,
    schedule: scheduleOf(s.cron),
    workspace: s.workspace,
    agent: s.agent ?? "",
    prompt: s.prompt,
    allow: s.allow.join("\n"),
    budget: (s.budget_micros / 1_000_000).toFixed(2),
    maxTurns: String(s.max_turns),
  };
}

const NAME = /^[a-z0-9](?:[a-z0-9-]{0,62}[a-z0-9])?$/;

/** What stops the form being sent, in a sentence; the daemon checks the rest and says it. */
export function localScheduleProblem(f: LocalScheduleFields): string | null {
  if (!NAME.test(f.name)) return "A name is lower-case letters, digits and hyphens, such as nightly-tests.";
  const cron = f.schedule.every === "custom" ? cronProblem(f.schedule.cron) : null;
  if (cron) return cron;
  if (!f.workspace.trim()) return "Choose the folder a run works in.";
  if (!f.prompt.trim()) return "Say what each run is asked.";
  const budget = Number(f.budget.replace(/^\$/, ""));
  if (!Number.isFinite(budget) || budget <= 0 || budget > 50) return "A run's budget is more than $0 and at most $50.";
  const turns = Number(f.maxTurns);
  if (!Number.isInteger(turns) || turns < 1 || turns > 200) return "A run's turns are a whole number from 1 to 200.";
  return null;
}

/** What `schedule.put` is sent. */
export function localSchedulePut(f: LocalScheduleFields): LocalSchedulePut {
  const agent = f.agent.trim();
  return {
    name: f.name.trim(),
    cron: cronOf(f.schedule),
    workspace: f.workspace.trim(),
    prompt: f.prompt,
    allow: f.allow
      .split("\n")
      .map((r) => r.trim())
      .filter((r) => r !== ""),
    budget_micros: Math.round(Number(f.budget.replace(/^\$/, "")) * 1_000_000),
    max_turns: Number(f.maxTurns),
    ...(agent ? { agent } : {}),
  };
}

/** How a run ended, in a word or two. */
export function localRunEndedWords(ended: string): string {
  switch (ended) {
    case "running":
      return "running";
    case "done":
      return "done";
    case "refused":
      return "refused";
    case "over_budget":
      return "stopped at its budget";
    case "turns_spent":
      return "stopped at its turns";
    case "ended_short":
      return "ended short";
    case "failed":
      return "failed";
    case "cancelled":
      return "cancelled";
    case "interrupted":
      return "interrupted";
    case "not_started":
      return "not started";
    default:
      return ended;
  }
}

function atWords(iso: string): string {
  const d = new Date(iso);
  if (Number.isNaN(d.getTime())) return iso;
  return `${d.toISOString().slice(0, 10)} ${d.toISOString().slice(11, 16)} UTC`;
}

/** Whether it is on, and when: "On, every weekday at 07:00 UTC; next 2026-12-07 07:00 UTC". */
export function localScheduleState(s: LocalSchedule): string {
  const when = scheduleWords(s.cron);
  if (!s.enabled) return `Off; ${when} when on`;
  return s.next_at ? `On, ${when}; next ${atWords(s.next_at)}` : `On, ${when}`;
}

/** Where a run works and what it may do: "In ~/code/app; may run shell(mix test) unasked; up to $1.00 and 40 turns a run". */
export function localScheduleTerms(s: LocalSchedule): string {
  const agent = s.agent ? `, as ${s.agent}` : "";
  const allow = s.allow.length > 0 ? `may run ${s.allow.join(", ")} unasked` : "may do nothing unasked";
  return `In ${s.workspace}${agent}; ${allow}; up to ${moneyWords(s.budget_micros)} and ${s.max_turns} turns a run`;
}

/** The last run in words, and the skip after it where there was one. */
export function localLastRunWords(s: LocalSchedule): string {
  const run = s.last_run;
  const ran = run ? `Last run ${atWords(run.at)}: ${localRunEndedWords(run.ended)}${run.detail ? `, ${run.detail}` : ""}` : "No run yet";
  const skip = s.last_skip ? `. Skipped ${atWords(s.last_skip.at)}: ${s.last_skip.reason}` : "";
  return ran + skip;
}

/** What run now answered, in a sentence. */
export function localRunNowWords(r: LocalScheduleRunNow): string {
  return r.outcome === "started" ? `${r.name} started.` : `${r.name} did not start: ${r.reason ?? "the daemon gave no reason"}.`;
}

/** A refusal of the daemon's, in its own words: the reason a field was refused, or the error. */
export function localScheduleRefusal(e: unknown): string {
  if (e instanceof TroupeRpcError) {
    const data = (e.data ?? {}) as Record<string, unknown>;
    if (typeof data["reason"] === "string") return data["reason"];
  }
  return errorText(e);
}

/** A session row a schedule started: "On a schedule: nightly", or null. */
export function scheduledMark(row: { origin?: { kind?: string; [k: string]: unknown } | null }): string | null {
  const o = row.origin;
  return o && o.kind === "schedule" && typeof o["schedule"] === "string" ? `On a schedule: ${o["schedule"]}` : null;
}
