// What the harness proposes in a pod session (troupe #1208), in the words both web apps
// say it: `proposal_made` drawn as a card whose headline is its question, and the owner's
// answer as a line afterwards. Not a question: nothing waits for it, and only the owner
// answers. `later` and `never` go to the session (`session.proposal.answer`); a yes goes to
// the plane with the person's own token (`session.proposal.accept`), which makes what the
// proposal drafted and tells the pod.

import { TroupeRpcError } from "./connection.js";
import { ErrorCodes } from "./types.js";
import { errorText, moneyWords } from "./words.js";

/** What a trigger proposal drafts: what a yes makes, as the owner may change it. */
export interface TriggerDraft {
  name: string;
  /** The schedule in words, as the question ends: `every week`. */
  schedule: string;
  source: { kind: "schedule"; cron: string; tz: string };
  prompt_template: string;
  profile: string | null;
  agent: string | null;
  visibility: string;
  review: string;
  notify: string[];
  terms: { budget_micros?: number; approvals?: string; allow?: string[] };
  artifact: { id: string; title: string; version?: number; url?: string; visibility?: string; owner_team?: string };
  /** `session`: each run starts on a copy of the files the last published version left, the first this session's; absent from a plane before it. */
  starts_from?: "session";
  /** How many earlier steps are not in the prompt. */
  left_out?: number;
  /** The shell commands the drafted steps ran. */
  commands?: string[];
}

/** What a yes made: a trigger `{team, name, url, artifact_url}`, or on a gitops plane the resource. */
export interface ProposalResult {
  team?: string;
  name?: string;
  /** The schedule the trigger was made with, as the owner left it. */
  cron?: string;
  url?: string | null;
  artifact_url?: string | null;
  yaml?: string;
  path?: string;
  /** Whether the yes also ran it once; the run, or why it did not start. */
  run_now?: boolean;
  run?: { id: string; session_id: string | null; state: string };
  run_error?: string;
}

export type ProposalDecision = "accepted" | "later" | "never";

/** A proposal as the transcript keeps it: `proposal_made`'s data, and its answer once given. */
export interface ProposalState {
  id: string;
  /** What it proposes: `trigger`. */
  about: string;
  key: string;
  title: string;
  why: string;
  draft: TriggerDraft;
  options: ProposalDecision[];
  /** `direct` (a yes makes it), `gitops` (a yes hands over the resource), `unavailable` (with `reason`). */
  mode: "direct" | "gitops" | "unavailable";
  reason?: string;
  decision?: ProposalDecision;
  result?: ProposalResult;
  edited?: string[];
  answeredBy?: string;
  answeredByName?: string;
}

const DECISIONS: ProposalDecision[] = ["accepted", "later", "never"];

/** `proposal_made`'s data as the transcript keeps it, or null for one it cannot read. */
export function proposalOf(data: Record<string, unknown>): ProposalState | null {
  const id = typeof data["id"] === "string" ? data["id"] : "";
  const draft = data["draft"];
  if (id === "" || !draft || typeof draft !== "object") return null;
  const mode = data["mode"] === "gitops" || data["mode"] === "unavailable" ? data["mode"] : "direct";
  const options = (Array.isArray(data["options"]) ? data["options"] : DECISIONS).filter((o): o is ProposalDecision => DECISIONS.includes(o as ProposalDecision));
  return {
    id,
    about: typeof data["kind"] === "string" ? data["kind"] : "trigger",
    key: typeof data["key"] === "string" ? data["key"] : "",
    title: typeof data["title"] === "string" ? data["title"] : "Rerun this report?",
    why: typeof data["why"] === "string" ? data["why"] : "",
    draft: draft as TriggerDraft,
    options,
    mode,
    ...(typeof data["reason"] === "string" ? { reason: data["reason"] } : {}),
  };
}

// -- the schedule ---------------------------------------------------------------

/** How often, as the card offers it; `custom` is a cron the person writes. */
export type ScheduleEvery = "daily" | "weekdays" | "weekly" | "monthly" | "custom";

export interface ScheduleChoice {
  every: ScheduleEvery;
  /** The hour, 0 to 23, UTC. */
  hour: number;
  /** For `weekly`, the day: 0 Sunday to 6 Saturday. */
  day: number;
  /** For `custom`, the five fields. */
  cron: string;
}

export const SCHEDULE_CHOICES: Array<{ every: ScheduleEvery; label: string }> = [
  { every: "daily", label: "Every day" },
  { every: "weekdays", label: "Every weekday" },
  { every: "weekly", label: "Every week" },
  { every: "monthly", label: "Every month" },
  { every: "custom", label: "Custom" },
];

export const WEEKDAYS = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"];

/** A five-field cron as the card's chooser reads it: a choice it offers, or `custom`. */
export function scheduleOf(cron: string): ScheduleChoice {
  const [minute, hour, dom, month, dow] = cron.trim().split(/\s+/);
  const h = Number(hour);
  const plain = minute === "0" && Number.isInteger(h) && h >= 0 && h <= 23 && month === "*";
  if (plain && dom === "*" && dow === "*") return { every: "daily", hour: h, day: 1, cron };
  if (plain && dom === "*" && dow === "1-5") return { every: "weekdays", hour: h, day: 1, cron };
  if (plain && dom === "*" && /^[0-6]$/.test(dow ?? "")) return { every: "weekly", hour: h, day: Number(dow), cron };
  if (plain && dom === "1" && dow === "*") return { every: "monthly", hour: h, day: 1, cron };
  return { every: "custom", hour: 6, day: 1, cron };
}

/** The cron a choice is, in five fields, UTC. */
export function cronOf(choice: ScheduleChoice): string {
  switch (choice.every) {
    case "daily":
      return `0 ${choice.hour} * * *`;
    case "weekdays":
      return `0 ${choice.hour} * * 1-5`;
    case "weekly":
      return `0 ${choice.hour} * * ${choice.day}`;
    case "monthly":
      return `0 ${choice.hour} 1 * *`;
    case "custom":
      return choice.cron.trim();
  }
}

/** A cron in words, as the record line says it: `every Monday at 06:00 UTC`. */
export function scheduleWords(cron: string): string {
  const c = scheduleOf(cron);
  const at = `at ${String(c.hour).padStart(2, "0")}:00 UTC`;
  switch (c.every) {
    case "daily":
      return `every day ${at}`;
    case "weekdays":
      return `every weekday ${at}`;
    case "weekly":
      return `every ${WEEKDAYS[c.day]} ${at}`;
    case "monthly":
      return `on the first of every month ${at}`;
    case "custom":
      return `on the schedule ${cron.trim()} (UTC)`;
  }
}

/** Whether a custom cron has five fields: what the plane checks properly. */
export function cronProblem(cron: string): string | null {
  return cron.trim().split(/\s+/).length === 5 ? null : "A schedule is five fields: minute, hour, day of the month, month, day of the week.";
}

// -- what the card says ---------------------------------------------------------

/** What it runs as and costs, and what each run makes: the card's last line of the body. */
export function runsLine(draft: TriggerDraft, budgetMicros?: number): string {
  const profile = draft.profile ? `on ${draft.profile}` : "on this session's profile";
  const budget = budgetMicros ?? draft.terms?.budget_micros;
  const cost = typeof budget === "number" ? `, up to ${moneyWords(budget)} a run` : "";
  return `Runs as you, ${profile}${cost}; each run is a new version of “${draft.artifact.title}”, and you are asked to review it.`;
}

/** Where a run starts, for a draft whose runs carry the session's files. */
export function startsLine(draft: TriggerDraft): string | null {
  if (draft.starts_from !== "session") return null;
  return "Each run starts on a copy of the files the last published version left, beginning with this session's as they are now. Anybody who can open a run's session can read them: you, and the team's admins.";
}

/** `a`, `a and b`, `a, b, and c`. */
function listWords(items: string[]): string {
  if (items.length < 3) return items.join(" and ");
  return `${items.slice(0, -1).join(", ")}, and ${items[items.length - 1]}`;
}

/** What a rule of `shell(...)`, `mcp(...)`, `write_file(...)` or `edit_file(...)` holds; null for another. */
function ruleArgument(rule: string, tool: string): string | null {
  return rule.startsWith(`${tool}(`) && rule.endsWith(")") ? rule.slice(tool.length + 1, -1) : null;
}

/** What a run may do with nobody there, from the rules a yes gives it. */
export function mayLine(draft: TriggerDraft): string | null {
  const rules = draft.terms?.allow ?? [];
  const does: string[] = [];
  const mcp: string[] = [];
  const written: string[] = [];
  const edited: string[] = [];
  const programs: string[] = [];
  for (const rule of rules) {
    const tool = ruleArgument(rule, "mcp");
    const write = ruleArgument(rule, "write_file");
    const edit = ruleArgument(rule, "edit_file");
    const program = ruleArgument(rule, "shell");
    if (rule === "publish_artifact") does.push("publish the report");
    else if (rule === "web_fetch") does.push("fetch pages");
    else if (tool !== null) mcp.push(tool);
    else if (write !== null) written.push(write);
    else if (edit !== null) edited.push(edit);
    else if (program !== null) programs.push(program.replace(/["']/g, ""));
    else does.push(`use ${rule}`);
  }
  if (mcp.length > 0) does.push(`use the MCP ${mcp.length === 1 ? "tool" : "tools"} ${listWords(mcp)}`);
  if (written.length > 0) does.push(`write ${listWords(written)}`);
  if (edited.length > 0) does.push(`edit ${listWords(edited)}`);
  if (programs.length > 0) does.push(`run ${listWords([...new Set(programs)])} in the shell`);
  if (does.length === 0) return null;
  const warning = programs.length > 0 ? " A program it may run can do anything that program can." : "";
  return `Without asking, a run may ${listWords(does)}.${warning}`;
}

/** What the prompt leaves out of what the session did. */
export function leftOutLine(draft: TriggerDraft): string | null {
  const n = draft.left_out ?? 0;
  if (n < 1) return null;
  return `${n} earlier ${n === 1 ? "step is" : "steps are"} not in the prompt; add what a run needs.`;
}

/** The checkbox's words: run it once as it is turned on, up to the budget as typed. */
export function runOnceLabel(budgetMicros: number | undefined): string {
  const up = typeof budgetMicros === "number" && Number.isFinite(budgetMicros) && budgetMicros >= 1 ? `, up to ${moneyWords(budgetMicros)},` : "";
  return `Run it once now${up} to check it`;
}

/** What the card says where the yes made the trigger and its run did not start. */
export function runErrorLine(error: string): string {
  return `It is on. Its run did not start: ${error}.`;
}

/** The past-tense line where the card was, once answered. */
export function answeredLine(p: ProposalState, mine: boolean): string {
  const title = `“${p.draft.artifact?.title ?? "this report"}”`;
  const who = mine ? "You" : (p.answeredByName ?? p.answeredBy ?? "The owner");
  switch (p.decision) {
    case "accepted":
      if (p.result?.yaml) return `${who} took the Trigger resource that would rerun ${title}, to commit to the repository this plane's triggers come from. It is not on: nothing reruns it until that file is committed and applied.`;
      return `${who} turned on a rerun of ${title}, ${scheduleWords(p.result?.cron ?? p.draft.source.cron)}.`;
    case "later":
      return mine ? `Not now: asked again when ${title} is published next, or when you ask your agent.` : `${who} said not now to rerunning ${title}.`;
    case "never":
      return mine ? `You won't be asked about rerunning ${title} again.` : `${who} said never for rerunning ${title}.`;
    default:
      return p.title;
  }
}

/** What somebody who is not the owner sees while it is open. */
export function othersLine(p: ProposalState): string {
  return `Troupe asked the session's owner: ${p.title}`;
}

/** The edits a yes sends: only what the owner changed of the schedule, the prompt and the budget. */
export function editsOf(draft: TriggerDraft, cron: string, prompt: string, budgetMicros: number | undefined): Record<string, unknown> {
  return {
    ...(cron !== draft.source.cron ? { cron } : {}),
    ...(prompt !== draft.prompt_template ? { prompt_template: prompt } : {}),
    ...(budgetMicros !== undefined && budgetMicros !== draft.terms?.budget_micros ? { budget_micros: budgetMicros } : {}),
  };
}

/** Why an answer did not go through, in words for the card. */
export function proposalRefusal(e: unknown, decision: ProposalDecision): string {
  const lead = decision === "accepted" ? "It was not turned on" : "Your answer was not kept";
  if (e instanceof TroupeRpcError && e.code === ErrorCodes.method_not_found) return `${lead}: this plane does not turn on a proposed trigger yet.`;
  return `${lead}: ${errorText(e)}.`;
}

/** What a session's owner answered to a rerun, in the console's words (troupe #1355). */
export function askedAnswer(answer: string | null): string {
  switch (answer) {
    case "accepted":
      return "turned on";
    case "later":
      return "not now";
    case "never":
      return "never";
    default:
      return "not answered";
  }
}

/**
 * The line a session's last rerun question is said in: the day it was asked, whether the
 * person asked the agent for it, and the answer, `null` where it was never asked.
 */
export function askedLine(asked: Array<{ at: string; by: string | null; answer: string | null }> | undefined): string | null {
  const last = asked?.at(-1);
  if (!last) return null;
  const how = last.by === "request" ? "asked for" : "asked";
  return `${how} ${last.at.slice(0, 10)} · ${askedAnswer(last.answer)}`;
}
