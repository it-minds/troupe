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

import { TroupeRpcError } from "./connection.js";
import { planeCapabilities } from "./lifespan.js";
import type { PlaneAsker } from "./lifespan.js";
import type { ProposalState } from "./proposals.js";
import { scheduleWords } from "./proposals.js";
import { cronOf, cronProblem, scheduleOf } from "./proposals.js";
import type { ScheduleChoice } from "./proposals.js";
import { ruleText } from "./profile.js";
import type { ProfileViewRule } from "./profile.js";
import { ErrorCodes } from "./types.js";
import { errorText, moneyWords } from "./words.js";

/** How the last run went, as the plane says a run's state. */
export interface OwnTriggerRun {
  fired_at: string;
  /** `created`, `running`, `waiting`, `done`, `failed` or `skipped`. */
  state: string;
  session_id: string | null;
  /** Why a skipped run started nothing. */
  reason?: string | null;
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
  /** The session whose yes made it, and the artifact it reruns. */
  session_id: string | null;
  artifact_id: string | null;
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

/** The last run and how it went: `Last ran Mon 23 Nov, 06:00 UTC: finished`, or `Not run yet`. */
export function lastRunWords(t: Pick<OwnTrigger, "last_run">): string {
  const run = t.last_run;
  if (!run) return "Not run yet";
  const how = RUN_WORDS[run.state] ?? run.state.replace(/_/g, " ");
  return `Last ran ${utcWords(run.fired_at)}: ${how}${run.state === "skipped" && run.reason ? `, ${run.reason}` : ""}`;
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
}

/** A new one's fields: the first profile and its first team, every weekday at 07:00 UTC, $1 a run. */
export function blankOwnTrigger(profile: string, team: string): OwnTriggerFields {
  return { team, name: "", profile, agent: "", schedule: scheduleOf("0 7 * * 1-5"), prompt: "", budget: "1", allow: [], tell: false };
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
 * What a put sends: every field for a new one, `notify_on_end` only when it is asked for, so a
 * plane from before it still takes the rest; for an edit, the team, the name and what changed.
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
  };
  if (!editing) {
    if (f.tell) return whole;
    const { notify_on_end: _untold, ...rest } = whole;
    return rest;
  }
  const same = (a: unknown, b: unknown): boolean => JSON.stringify(a) === JSON.stringify(b);
  const was: Record<string, unknown> = { profile: editing.profile, agent: editing.agent ?? null, cron: editing.cron, prompt: editing.prompt, budget_micros: editing.budget_micros, allow: editing.allow ?? [], notify_on_end: editing.notify_on_end ?? false };
  const put: OwnTriggerPut = { team: f.team, name: f.name };
  for (const key of ["profile", "agent", "cron", "prompt", "budget_micros", "allow", "notify_on_end"] as const) {
    if (!same(whole[key], was[key])) (put as unknown as Record<string, unknown>)[key] = whole[key];
  }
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
