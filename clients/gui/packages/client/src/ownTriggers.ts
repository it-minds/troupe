// A person's own triggers (troupe #1235, #1281), in the words both web apps say them: the
// ones a yes of theirs to a proposal made, and the ones they put themselves, a prompt of
// theirs on a schedule, which run as their own principal in a team and spend their budget,
// so they are theirs to switch off, switch on again and remove, without asking an
// administrator. The plane lists them (`trigger.own.list`), makes or edits one of their
// own (`trigger.own.put`) and changes one (`trigger.own.disable`, `.enable`, `.delete`),
// and says it has them in `initialize`'s `own_triggers`; a client offers the controls only
// then. A plane of the release before answers a put `method_not_found`, which the form says.
// Run now (`trigger.own.run`, #1490) runs one there and then, one ordinary run of it; a plane
// before 0.61 answers it `method_not_found`, which the row says.
// A run is a temporary session by default (#1536): the trigger's lifespan says how long its
// runs' sessions last, and each run's record (`trigger.own.runs`) says how it ended, what it
// published and the finish its root reported, read the same after the sweep erased its
// session; a link to an erased session is greyed and says so.

import { TroupeRpcError } from "./connection.js";
import { needsYes } from "./connections.js";
import type { TriggerConnection } from "./connections.js";
import { lifespanOf, planeCapabilities } from "./lifespan.js";
import type { Lifespan, PlaneAsker } from "./lifespan.js";
import type { ProposalState } from "./proposals.js";
import { scheduleWords } from "./proposals.js";
import { cronOf, cronProblem, scheduleOf } from "./proposals.js";
import type { ScheduleChoice } from "./proposals.js";
import { ruleText } from "./profile.js";
import type { ProfileViewRule } from "./profile.js";
import { ErrorCodes } from "./types.js";
import { countWords, errorText, moneyWords } from "./words.js";

/** The calls a run made to one tool of one server (`server` null for a built-in, `tool` `*` for those past the first hundred), by how they ended. */
export interface RunAction {
  server: string | null;
  tool: string;
  ok: number;
  failed: number;
  refused: number;
  stopped: number;
}

/** How the last run went, as the plane says a run's state. */
export interface OwnTriggerRun {
  fired_at: string;
  /** `created`, `running`, `waiting`, `done`, `failed` or `skipped`. */
  state: string;
  session_id: string | null;
  /** Why a skipped run started nothing, or why one ended as it did. */
  reason?: string | null;
  /** How it ended, from its record: `done`, `failed`, `stopped` or `interrupted`; null while it runs, absent from a plane before records. */
  outcome?: string | null;
  ended_at?: string | null;
  /** What it did, by server and tool, and how many of those calls failed; absent from a plane before the counts. */
  actions?: RunAction[];
  problems?: number;
  /** The artifact its session last published, and the version. */
  artifact_id?: string | null;
  artifact_version?: number | null;
  /** Whether its session has been erased, so a link to it opens nothing. */
  session_erased?: boolean;
  /** `rerun` or `prompt`; absent from a plane before it. */
  kind?: "rerun" | "prompt" | (string & {}) | null;
  /** The session and archive it started on a copy of the files of; null where it started empty. */
  started_from?: { session_id: string; seq: number } | null;
}

/** One run as `trigger.own.runs` answers it: its record, with the finish its root reported and the note to continue from. */
export interface OwnTriggerRunRecord extends OwnTriggerRun {
  id: string;
  trigger: string;
  team?: string;
  source?: string | null;
  published_at?: string | null;
  /** `summary`, `ran`, `passed`, `unverified` and `needs`, as its root reported them; null where it reported none. */
  finish?: Record<string, unknown> | null;
  /** The record as a note a session reads, in the shape a delegation's report takes. */
  note?: string | null;
}

/** What `trigger.own.runs` answers. */
export interface OwnTriggerRuns {
  runs: OwnTriggerRunRecord[];
  /** The session whose yes made the trigger, to continue in; null for one the person put. */
  made_from_session: string | null;
}

/** One of the person's own triggers, as `trigger.own.list` answers it. */
export interface OwnTrigger {
  /**
   * `rerun` where a yes to a proposal made it, `own` where the person put it; absent from a
   * plane before puts, whose every row is a rerun.
   */
  kind?: "rerun" | "own";
  id: string;
  team: string;
  name: string;
  /** Their own principal in the team, `svc:<team>/own-<handle>`. */
  principal: string;
  enabled: boolean;
  source: Record<string, unknown> | null;
  /** The schedule, five fields in UTC; null for a trigger with none. */
  cron: string | null;
  /** When it fires next by itself; null when it is off or has no schedule. */
  next_run_at: string | null;
  last_run: OwnTriggerRun | null;
  budget_micros: number | null;
  profile: string | null;
  /** Whether the person is told on their own clients when a run ends (#1312); absent from a plane before it. */
  notify_on_end?: boolean;
  /** How long its runs' sessions last (#1536); absent from a plane before it, whose runs were normal. */
  lifespan?: Lifespan;
  /** The session whose yes made it, and the artifact it reruns. */
  session_id: string | null;
  artifact_id: string | null;
  /** The session and archive a rerun's next run starts on a copy of; null where it has none, absent from a plane before it. */
  starts_from?: { session_id: string; seq: number } | null;
  /** The servers its runs may act as the person at, and whether each has their yes; absent from a plane before them. */
  connections?: TriggerConnection[];
  /** Whether its runs are the person's alone: it names connections, or reruns files such a run held. */
  private_runs?: boolean;
  /** An own one's: the agent its runs start as (null for the profile's default), its prompt, and what it may do unasked. */
  agent?: string | null;
  prompt?: string;
  allow?: string[];
}

export interface OwnTriggers {
  triggers: OwnTrigger[];
  /** How many a person may turn on in one team, on or off alike. */
  most_per_team: number;
}

/** What a person does to one: the buttons' words. */
export type OwnTriggerAction = "off" | "on" | "remove";

export const OWN_TRIGGER_ACTIONS: Record<OwnTriggerAction, { label: string; busy: string }> = {
  off: { label: "Switch off", busy: "Switching off…" },
  on: { label: "Switch on", busy: "Switching on…" },
  remove: { label: "Remove", busy: "Removing…" },
};

/** What Remove asks once more, saying the consequence. */
export function removeConfirm(t: Pick<OwnTrigger, "name">): string {
  return `Remove “${t.name}”? It stops for good: its runs go from the list, the sessions they made stay, and it frees one of the triggers you may turn on in the team. This cannot be undone.`;
}

/** Whether a server's `initialize` capabilities say it takes `trigger.own.*`. */
export function knowsOwnTriggers(capabilities: Record<string, unknown> | null | undefined): boolean {
  return capabilities?.["own_triggers"] === true;
}

/** Whether the plane lets a person change their own triggers, from its `initialize`, asked once a sign-in. */
export function planeKnowsOwnTriggers(auth: PlaneAsker): Promise<boolean> {
  return planeCapabilities(auth).then(knowsOwnTriggers);
}

/** A time as a schedule's clock says it, in UTC as the schedule is: `Mon 30 Nov, 06:00 UTC`. */
export function utcWords(iso: string): string {
  const at = new Date(iso);
  if (!Number.isFinite(at.getTime())) return iso;
  const day = at.toLocaleDateString("en-GB", { weekday: "short", day: "numeric", month: "short", timeZone: "UTC" });
  const time = at.toLocaleTimeString("en-GB", { hour: "2-digit", minute: "2-digit", hour12: false, timeZone: "UTC" });
  return `${day.replace(",", "")}, ${time} UTC`;
}

/** Whether it is on, and when it fires: `On, every Monday at 06:00 UTC; next Mon 30 Nov, 06:00 UTC`, or that it is off. */
export function ownTriggerState(t: Pick<OwnTrigger, "enabled" | "cron" | "next_run_at">): string {
  if (!t.enabled) return "Off: it does not run until you switch it on";
  const when = t.cron ? scheduleWords(t.cron) : "when it is fired";
  return t.next_run_at ? `On, ${when}; next ${utcWords(t.next_run_at)}` : `On, ${when}`;
}

const RUN_WORDS: Record<string, string> = {
  created: "starting",
  running: "running",
  waiting: "waiting for room",
  done: "finished",
  failed: "failed",
  skipped: "skipped",
};

/** The last run and how it went, from its record where it has one: `Last ran Mon 23 Nov, 06:00 UTC: finished`, or `Not run yet`. */
export function lastRunWords(t: Pick<OwnTrigger, "last_run">): string {
  const run = t.last_run;
  if (!run) return "Not run yet";
  if (run.outcome) {
    const failed = run.problems ? `, ${countWords(run.problems, "failed call")}` : "";
    return `Last ran ${utcWords(run.fired_at)}: ${runOutcomeWords(run)}${failed}`;
  }
  const how = RUN_WORDS[run.state] ?? run.state.replace(/_/g, " ");
  const why = (run.state === "skipped" || run.state === "failed") && run.reason ? `, ${run.reason}` : "";
  return `Last ran ${utcWords(run.fired_at)}: ${how}${why}`;
}

/** Which of the two kinds a trigger is, and for a rerun from before runs carried files, that it starts with none. */
export function kindWords(t: Pick<OwnTrigger, "kind" | "starts_from">): string {
  if (t.kind === "own") return "A prompt of yours";
  return t.starts_from === null ? "Rerun of a session, starts with no files" : "Rerun of a session";
}

/** Whether a run is still on its way: the record line asks again while it is. */
export function runGoing(run: Pick<OwnTriggerRun, "state" | "outcome"> | null | undefined): boolean {
  return !!run && !run.outcome && ["created", "running", "waiting"].includes(run.state);
}

/** How the trigger's last run stands, for the line that replaces the card; null where it has not run. */
export function checkRunLine(t: Pick<OwnTrigger, "last_run">): string | null {
  const run = t.last_run;
  if (!run) return null;
  if (runGoing(run)) return "Its run is going.";
  const published = runPublishedWords(run);
  return `${lastRunWords(t)}.${published ? ` ${published}.` : ""}`;
}

/** What one run may spend: `up to $1.00 a run`. */
export function ownBudgetWords(t: Pick<OwnTrigger, "budget_micros">): string {
  return typeof t.budget_micros === "number" ? `up to ${moneyWords(t.budget_micros)} a run` : "no budget of its own";
}

/** The one a proposal's yes made, among the person's own, by its team and name. */
export function triggerOfProposal(p: Pick<ProposalState, "result">, own: OwnTrigger[]): OwnTrigger | undefined {
  const team = p.result?.team;
  const name = p.result?.name;
  return team && name ? own.find((t) => t.team === team && t.name === name) : undefined;
}

/**
 * What the proposal's record line adds of the trigger as it stands: on with its next run,
 * switched off, or removed. `undefined` where the list is not known, so nothing is said.
 */
export function proposalTriggerLine(t: OwnTrigger | null | undefined): string | null {
  if (t === undefined) return null;
  if (t === null) return "It has been removed.";
  if (!t.enabled) return "It is switched off.";
  return t.next_run_at ? `It is on; next run ${utcWords(t.next_run_at)}.` : "It is on.";
}

/** What an administrator's Triggers page says of a person's own, a rerun or a prompt they put: whose, and that it is theirs to stop. */
export function ownByLine(subject: string, name?: string | null): string {
  return `${name ?? subject}'s own: it runs as them, on their budget, and is theirs to switch off or remove`;
}

// -- a trigger of the person's own: the form ----------------------------------------

/** What `trigger.own.put` takes. An edit sends the team and the name, and the rest it changes. */
export interface OwnTriggerPut {
  team: string;
  name: string;
  profile?: string;
  agent?: string | null;
  cron?: string;
  prompt?: string;
  budget_micros?: number;
  allow?: string[];
  notify_on_end?: boolean;
  lifespan?: Lifespan;
  /** The servers acting as the person that its runs may use: naming them is the yes. */
  connections?: string[];
}

/** The form's fields, as a person fills them in. */
export interface OwnTriggerFields {
  team: string;
  name: string;
  profile: string;
  /** Empty for the profile's default agent. */
  agent: string;
  schedule: ScheduleChoice;
  prompt: string;
  /** In dollars, as typed. */
  budget: string;
  allow: string[];
  /** Whether the person is told when a run ends. */
  tell: boolean;
  /** How long a run's session lasts. */
  lifespan: Lifespan;
  /** The connections its runs may use, ticked. */
  connections: string[];
}

/** A new one's fields: the first profile and its first team, every weekday at 07:00 UTC, $1 a run. */
export function blankOwnTrigger(profile: string, team: string): OwnTriggerFields {
  return { team, name: "", profile, agent: "", schedule: scheduleOf("0 7 * * 1-5"), prompt: "", budget: "1", allow: [], tell: false, lifespan: "throwaway", connections: [] };
}

/** An own one's fields, to edit. */
export function ownTriggerFields(t: OwnTrigger): OwnTriggerFields {
  return {
    team: t.team,
    name: t.name,
    profile: t.profile ?? "",
    agent: t.agent ?? "",
    schedule: scheduleOf(t.cron ?? "0 7 * * 1-5"),
    prompt: t.prompt ?? "",
    budget: String((t.budget_micros ?? 1_000_000) / 1_000_000),
    allow: t.allow ?? [],
    tell: t.notify_on_end ?? false,
    lifespan: lifespanOf(t.lifespan),
    connections: (t.connections ?? []).map((c) => c.server),
  };
}

/** Whether a row is one the person put, and so one a put edits. */
export function editableOwnTrigger(t: Pick<OwnTrigger, "kind">): boolean {
  return t.kind === "own";
}

/** What a run may do unasked: the profile's own `allow` rules, as `profile.get` says them, each once. */
export function autoRules(rules: ProfileViewRule[] | null | undefined): string[] {
  return [...new Set((rules ?? []).filter((r) => r.access === "allow").map(ruleText))];
}

const NAME = /^[a-z0-9][a-z0-9-]{0,62}$/;

/** What is wrong with the fields before they are sent, in the form's words; null when nothing. */
export function ownTriggerProblem(f: OwnTriggerFields): string | null {
  if (!NAME.test(f.name)) return "A name is lowercase letters, digits and dashes, such as morning-summary.";
  if (!f.profile) return "Choose the profile its runs start on.";
  if (f.schedule.every === "custom") {
    const problem = cronProblem(cronOf(f.schedule));
    if (problem) return problem;
  }
  if (!f.prompt.trim()) return "Say what each run is asked.";
  const micros = Math.round(Number(f.budget) * 1_000_000);
  if (!Number.isFinite(micros) || micros < 1) return "A run's budget is an amount above nothing, in dollars.";
  return null;
}

/**
 * What a put sends: every field for a new one, `notify_on_end` only when it is asked for and
 * `lifespan` only when it is not the default, so a plane from before either still takes the
 * rest; for an edit, the team, the name and what changed.
 */
export function ownTriggerPut(f: OwnTriggerFields, editing?: OwnTrigger): OwnTriggerPut {
  const whole: Required<OwnTriggerPut> = {
    team: f.team,
    name: f.name,
    profile: f.profile,
    agent: f.agent || null,
    cron: cronOf(f.schedule),
    prompt: f.prompt,
    budget_micros: Math.round(Number(f.budget) * 1_000_000),
    allow: f.allow,
    notify_on_end: f.tell,
    lifespan: f.lifespan,
    connections: [...f.connections].sort(),
  };
  if (!editing) {
    const { notify_on_end: _untold, lifespan: _default, connections: _none, ...rest } = whole;
    return { ...rest, ...(f.tell ? { notify_on_end: true } : {}), ...(f.lifespan !== "throwaway" ? { lifespan: f.lifespan } : {}), ...(f.connections.length ? { connections: whole.connections } : {}) };
  }
  const same = (a: unknown, b: unknown): boolean => JSON.stringify(a) === JSON.stringify(b);
  const was: Record<string, unknown> = { profile: editing.profile, agent: editing.agent ?? null, cron: editing.cron, prompt: editing.prompt, budget_micros: editing.budget_micros, allow: editing.allow ?? [], notify_on_end: editing.notify_on_end ?? false, lifespan: lifespanOf(editing.lifespan) };
  const put: OwnTriggerPut = { team: f.team, name: f.name };
  for (const key of ["profile", "agent", "cron", "prompt", "budget_micros", "allow", "notify_on_end", "lifespan"] as const) {
    if (!same(whole[key], was[key])) (put as unknown as Record<string, unknown>)[key] = whole[key];
  }
  // Named, the connections are a yes: sent when the ticks changed, or when one ticked still
  // wants the yes, which the sentence above Save says.
  const was_named = (editing.connections ?? []).map((c) => c.server).sort();
  if (!same(whole.connections, was_named) || (whole.connections.length > 0 && needsYes(editing.connections))) put.connections = whole.connections;
  return put;
}

/** Why a put did not go through, in words under the form: the plane's own, or that this plane cannot. */
export function ownTriggerPutRefusal(e: unknown, editing: boolean): string {
  const lead = editing ? "It was not saved" : "It was not made";
  if (e instanceof TroupeRpcError && e.code === ErrorCodes.method_not_found) return `${lead}: this plane does not take a trigger of your own yet; a team admin can make one, on the console's Triggers page.`;
  if (e instanceof TroupeRpcError && e.code === ErrorCodes.managed_by_gitops) {
    const data = (e.data ?? {}) as { path?: string };
    return `${lead}: triggers on this plane are kept in a repository; commit the file below there${data.path ? `, as ${data.path}` : ""}.`;
  }
  return `${lead}: ${errorText(e)}.`;
}

/** On a gitops plane, the `Trigger` resource a refused put hands back to commit; null otherwise. */
export function ownTriggerYaml(e: unknown): string | null {
  if (!(e instanceof TroupeRpcError) || e.code !== ErrorCodes.managed_by_gitops) return null;
  const yaml = (e.data as { yaml?: unknown } | undefined)?.yaml;
  return typeof yaml === "string" ? yaml : null;
}

// -- run now (troupe #1490) -----------------------------------------------------------

/** What `trigger.own.run` answers: the run it started, its session and state, and the trigger as it now is. */
export interface OwnTriggerRan {
  run: { id: string; source: string; fired_at: string; state: string; session_id: string | null; reason?: string | null };
  session_id: string | null;
  /** `created`, `running` or `waiting` for a run that started; `skipped` where a cap said no. */
  state: string;
  trigger: OwnTrigger;
}

/** Run now's words on its button. */
export const OWN_TRIGGER_RUN = { label: "Run now", busy: "Starting…" } as const;

/** What Run now asks once more, saying what a run is and what it may spend. */
export function runNowConfirm(t: Pick<OwnTrigger, "name" | "budget_micros">): string {
  return `Run “${t.name}” now? It is one run of it, as its schedule starts one, on your budget: ${ownBudgetWords(t)}. Its schedule stays as it is.`;
}

/** What Run now answered, in a sentence: it started, or why it did not. */
export function ownRunWords(name: string, ran: Pick<OwnTriggerRan, "state" | "run">): string {
  return ran.state === "skipped" ? `${name} did not start: ${ran.run.reason ?? "the plane gave no reason"}.` : `${name} started.`;
}

/** Why Run now started nothing, in words for the row; a plane from before it says so. */
export function ownRunRefusal(e: unknown, name: string): string {
  if (e instanceof TroupeRpcError && e.code === ErrorCodes.method_not_found) return `${name} did not start: this plane does not run a trigger of yours by hand yet; a team admin can, on the console's Triggers page.`;
  return `${name} did not start: ${errorText(e)}.`;
}

/** The session of the run still going that a refused Run now named, to open; null otherwise. */
export function ownRunGoing(e: unknown): string | null {
  if (!(e instanceof TroupeRpcError) || e.code !== ErrorCodes.conflict) return null;
  const session = (e.data as { session_id?: unknown } | undefined)?.session_id;
  return typeof session === "string" ? session : null;
}

/** Why a switch or a removal did not go through, in words for the row. */
export function ownTriggerRefusal(e: unknown, action: OwnTriggerAction): string {
  const lead = { off: "It was not switched off", on: "It was not switched on", remove: "It was not removed" }[action];
  if (e instanceof TroupeRpcError && e.code === ErrorCodes.method_not_found) return `${lead}: this plane does not let you change your own triggers yet; a team admin can, on the console's Triggers page.`;
  return `${lead}: ${errorText(e)}.`;
}

// -- a run's record (troupe #1536) ------------------------------------------------------

/** What the form says of the lifespan of a trigger's runs, for each choice. */
export const RUN_LIFESPAN_WORDS: Record<Lifespan, string> = {
  throwaway: "Throwaway: each run's session is erased a day after it rests, and its record stays",
  normal: "Normal: each run's session sleeps when idle and stays until you erase it",
  persistent: "Persistent: each run's session is kept until you erase it",
};

const OUTCOME_WORDS: Record<string, string> = {
  done: "finished",
  failed: "failed",
  stopped: "stopped",
  interrupted: "interrupted",
};

/** How a run ended, from its record: `finished`, `failed: its tools failed too often`; how it stands while it runs. */
export function runOutcomeWords(run: Pick<OwnTriggerRun, "state" | "outcome" | "reason" | "problems">): string {
  const ended = run.outcome === "done" && run.problems ? "finished with problems" : run.outcome ? (OUTCOME_WORDS[run.outcome] ?? run.outcome) : null;
  const how = ended !== null ? ended : (RUN_WORDS[run.state] ?? run.state.replace(/_/g, " "));
  return run.reason && (run.outcome || run.state === "skipped" || run.state === "failed") ? `${how}: ${run.reason}` : how;
}

const ACTION_PARTS = [
  ["ok", "done"],
  ["failed", "failed"],
  ["refused", "refused"],
  ["stopped", "stopped"],
] as const;

/** What a run did, one line a server: `mail: send 7 done, 1 failed; search 1 done`. Counted by Troupe, not said by the agent. */
export function runActionsLines(run: Pick<OwnTriggerRun, "actions">): string[] {
  const servers = new Map<string, string[]>();
  for (const a of run.actions ?? []) {
    const server = a.server ?? (a.tool === "*" ? "others" : "built-in");
    const how = ACTION_PARTS.filter(([key]) => a[key] > 0).map(([key, word]) => `${a[key]} ${word}`);
    const tools = servers.get(server) ?? [];
    tools.push(`${a.tool === "*" ? "further tools" : a.tool} ${how.join(", ")}`);
    servers.set(server, tools);
  }
  return [...servers].map(([server, tools]) => `${server}: ${tools.join("; ")}`);
}

/** A link to a run's session: the session to open, or that it was erased, which a link greys and says. */
export function runSessionLink(run: Pick<OwnTriggerRun, "session_id" | "session_erased">): { id: string; erased: boolean } | null {
  return run.session_id ? { id: run.session_id, erased: run.session_erased === true } : null;
}

/** What a run published, from its record: `Published art-1, version 2`; null where it published nothing. */
export function runPublishedWords(run: Pick<OwnTriggerRun, "artifact_id" | "artifact_version">): string | null {
  if (!run.artifact_id) return null;
  return typeof run.artifact_version === "number" ? `Published ${run.artifact_id}, version ${run.artifact_version}` : `Published ${run.artifact_id}`;
}

/** The finish a run's root reported, part by part in the order a report gives them; empty where it reported none. */
export function runFinishParts(run: Pick<OwnTriggerRunRecord, "finish">): Array<{ part: string; text: string }> {
  const finish = run.finish ?? {};
  return ["summary", "ran", "passed", "unverified", "needs"].filter((part) => typeof finish[part] === "string" && finish[part] !== "").map((part) => ({ part, text: String(finish[part]) }));
}

/** The words of Continue in the session the trigger came from, and what it says once the note is copied. */
export const CONTINUE_IN_FIRST = {
  label: "Continue in the first session",
  copied: "The run's record is copied as a note: paste it into the first session to go on from it.",
} as const;
