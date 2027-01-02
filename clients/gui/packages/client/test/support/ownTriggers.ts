// A person's own triggers as the plane answers them (troupe #1235, #1281): `trigger.own.list`,
// `.put`, `.disable`, `.enable`, `.delete` and `.run`, over the rows a fake keeps, the administrative
// half's where there is one, so the console's Triggers page and a person's own list are one set.
// A put is checked as `Troupe.Plane.Triggers.Own.put/2` checks it, in its words: the team,
// the name, the profile and its agents, the schedule, the prompt, the budget, a rule the
// profile asks before or denies, the five, the team's switch and a gitops plane.
// A trigger is a person's own where its `own_by` is them; any other in their teams is
// refused `forbidden` saying whose it is, and one outside them is `not_found`, as
// `Troupe.Plane.Triggers.Own` answers.

import type { FakeTrigger } from "./admin.js";

type Answer = { result: unknown } | { error: { code: number; message: string; data?: unknown } };

export interface OwnTriggerPlane {
  rows: FakeTrigger[];
  /** The teams the caller is in. */
  teams: string[];
  /** On a gitops plane, the refusal of a write to what a repository holds, the attempt recorded; null on a direct one. */
  held: (subject: string, action: string, name: string) => Answer | null;
  record: (actor: string, action: string, subject: string, detail: Record<string, unknown>) => void;
  now?: () => Date;
  /** The profiles the caller starts sessions on, and the agents each offers them. */
  profiles?: string[];
  agentsOf?: (profile: string) => string[];
  /** A profile's rules that ask before or deny, as its spec writes them. */
  asksOf?: (profile: string) => Array<{ action: "ask" | "deny"; rule: string }>;
  /** Whether a team lets its members schedule; every team does unless this says not. */
  membersMaySchedule?: (team: string) => boolean;
  /** The servers on the caller's profiles that act as them, and their hosts. */
  connectionsFor?: () => Array<{ server: string; host: string | null }>;
}

const MOST = 5;
const NAME = /^[a-z0-9][a-z0-9-]{0,62}$/;

function invalid(field: string, reason: string, more: Record<string, unknown> = {}): Answer {
  return { error: { code: -32602, message: "invalid_params", data: { field, reason, ...more } } };
}

function ownSubject(team: string, subject: string): string {
  return `svc:${team}/own-${subject.toLowerCase().replace(/[^a-z0-9]+/g, "-")}`;
}

// A rule the profile asks before or denies covers the wanted one where the tool is the same
// and the patterns overlap, as `Troupe.Plane.Proposals` reads it.
function refusedBy(rules: Array<{ action: "ask" | "deny"; rule: string }>, wanted: string): string | null {
  const parse = (text: string): { tool: string; pattern: string | null } => {
    const m = /^([^()]+)(?:\((.*)\))?$/.exec(text.trim());
    return { tool: m?.[1] ?? text, pattern: m?.[2] ?? null };
  };
  const want = parse(wanted);
  for (const r of rules) {
    const theirs = parse(r.rule);
    if (theirs.tool !== want.tool) continue;
    const prefix = theirs.pattern?.replace(/\*+$/, "").trim() ?? null;
    if (prefix === null || want.pattern === null || want.pattern.startsWith(prefix) || prefix.startsWith(want.pattern)) {
      return `${wanted}: the profile ${r.action === "deny" ? "denies" : "asks before"} ${r.rule}, which a run needs and nobody is there to answer; an administrator of the profile can allow it, or a team admin can make the trigger by hand`;
    }
  }
  return null;
}

function put(plane: OwnTriggerPlane, subject: string, params: Record<string, unknown>, now: Date): Answer {
  const team = params["team"];
  if (typeof team !== "string" || !plane.teams.includes(team)) return { error: { code: -32005, message: "not_found", data: { team, reason: `you are in no team called ${String(team)}` } } };
  const name = params["name"];
  if (typeof name !== "string" || !NAME.test(name)) return invalid("name", "a name is lowercase letters, digits and dashes, at most 63");
  const existing = plane.rows.find((r) => r.team === team && r.name === name);
  if (existing && existing.own_by !== subject) return { error: { code: -32006, message: "conflict", data: { field: "name", reason: `${team} has a trigger called ${name} already, and it is not yours; choose another name` } } };
  // The connections alone are a yes, on a rerun a yes made as on one the person put.
  if (existing && Object.keys(params).length === 3 && "connections" in params) {
    const named = (params["connections"] ?? []) as string[];
    existing.connections = [...named].sort();
    existing.approved = [...named];
    plane.record(subject, "trigger.put", `${team}/${name}`, { via: "own", principal: existing.principal });
    return { result: { trigger: json(existing, now), created: false } };
  }
  if (existing?.made) return { error: { code: -32006, message: "conflict", data: { field: "name", reason: `${name} reruns a report a session of yours published, and is switched off or removed, not edited; choose another name for a trigger of your own` } } };
  if (plane.membersMaySchedule && !plane.membersMaySchedule(team)) return { error: { code: -32004, message: "forbidden", data: { reason: `${team} does not let members schedule; a team admin can make a trigger there` } } };
  const held = plane.rows.filter((r) => r.own_by === subject && r.team === team).length;
  if (!existing && held >= MOST) return { error: { code: -32004, message: "forbidden", data: { limit: MOST, held, reason: `you hold ${held} triggers in ${team}, on or off, the most there may be; remove one to make another` } } };
  const pick = <T>(key: string, was: T): unknown => (key in params ? params[key] : was);
  const terms = existing?.terms ?? {};
  const profile = pick("profile", existing?.profile);
  if (typeof profile !== "string" || !(plane.profiles ?? []).includes(profile)) return { error: { code: -32005, message: "not_found", data: { field: "profile", profile, reason: `you start no sessions on ${String(profile)} through ${team}` } } };
  const agent = pick("agent", existing?.agent ?? null);
  const agents = plane.agentsOf?.(profile) ?? [];
  if (agent !== null && agent !== "" && !agents.includes(String(agent))) return invalid("agent", `${profile} offers no agent called ${String(agent)}${agents.length ? `; it offers ${agents.join(", ")}` : ""}`, { agent, agents });
  const cron = pick("cron", existing?.source["cron"]);
  if (typeof cron !== "string" || cron.trim().split(/\s+/).length !== 5) return invalid("cron", "the schedule is not readable: a schedule is five fields");
  const prompt = pick("prompt", existing?.prompt_template);
  if (typeof prompt !== "string" || !prompt.trim() || prompt.length > 65_536) return invalid("prompt", "the prompt is text of 1 to 65536 bytes");
  const budget = pick("budget_micros", terms["budget_micros"] ?? 1_000_000) ?? 1_000_000;
  if (typeof budget !== "number" || !Number.isInteger(budget) || budget < 1 || budget > 50_000_000) return invalid("budget_micros", "a run's budget is 1 to 50000000 micros");
  const allow = pick("allow", terms["allow"] ?? []) ?? [];
  if (!Array.isArray(allow) || allow.length > 16) return invalid("allow", "allow takes at most 16 rules");
  for (const rule of allow as string[]) {
    const refused = refusedBy(plane.asksOf?.(profile) ?? [], rule);
    if (refused) return invalid("allow", refused, { rule });
  }
  // Naming connections is the owner's yes to acting as them: kept on the row, approved from then.
  const named = pick("connections", existing?.connections ?? []) ?? [];
  const offered = plane.connectionsFor?.() ?? [];
  if (!Array.isArray(named) || named.length > 8) return invalid("connections", "connections takes at most 8 servers");
  for (const server of named as string[]) {
    if (!offered.some((o) => o.server === server)) return invalid("connections", `${server} is not a server on ${profile} that acts as you`, { server });
  }
  const full = `${team}/${name}`;
  const held2 = plane.held(subject, "trigger.put", full);
  if (held2) {
    if ("error" in held2) held2.error.data = { ...(held2.error.data as Record<string, unknown>), yaml: `apiVersion: troupe.dev/v1alpha1\nkind: Trigger\nmetadata:\n  name: ${team}.${name}\nspec:\n  profile: ${profile}\n  promptTemplate: ${JSON.stringify(prompt)}\n  review: required\n`, path: `triggers/${team}/${name}.yaml` };
    return held2;
  }
  const at = now.toISOString();
  const row: FakeTrigger = existing ?? {
    id: `trg-own-${team}-${name}`,
    team,
    name,
    principal: ownSubject(team, subject),
    own_by: subject,
    profile,
    agent: null,
    enabled: true,
    source: {},
    prompt_template: "",
    terms: {},
    visibility: "team",
    review: "required",
    notify: [subject],
    notify_url: null,
    concurrency: 1,
    last_fired_at: null,
    created_by: subject,
    updated_at: at,
    revisions: [],
  };
  row.profile = profile;
  row.agent = agent === "" || agent === null ? null : String(agent);
  row.source = { kind: "schedule", cron: cron.trim(), tz: "UTC" };
  row.prompt_template = prompt;
  row.terms = { budget_micros: budget, approvals: "deny", allow: [...new Set(allow as string[])] };
  const lifespan = pick("lifespan", existing?.lifespan ?? "throwaway");
  if (typeof lifespan !== "string" || !["throwaway", "normal", "persistent"].includes(lifespan)) return invalid("lifespan", "a lifespan is throwaway, normal or persistent");
  row.lifespan = lifespan;
  row.connections = [...(named as string[])].sort();
  if ("connections" in params) row.approved = offered.filter((o) => row.connections!.includes(o.server)).map((o) => o.server);
  row.updated_at = at;
  if (!existing) plane.rows.push(row);
  plane.record(subject, "trigger.put", full, { via: "own", principal: row.principal });
  return { result: { trigger: json(row, now), created: !existing } };
}

// The first minute after `now` a five-field cron in UTC matches, within a year: numbers,
// stars, steps, lists and ranges.
export function nextCronRun(cron: string, now: Date): string | null {
  const fields = cron.trim().split(/\s+/);
  if (fields.length !== 5) return null;
  const ranges: Array<[number, number]> = [
    [0, 59],
    [0, 23],
    [1, 31],
    [1, 12],
    [0, 7],
  ];
  const sets = fields.map((f, i) => {
    const [lo, hi] = ranges[i]!;
    const out = new Set<number>();
    for (const part of f.split(",")) {
      const [range, step] = part.split("/");
      const [a, b] = range === "*" ? [lo, hi] : range!.includes("-") ? range!.split("-").map(Number) : [Number(range), step ? hi : Number(range)];
      for (let v = a!; v <= b!; v += Number(step ?? 1)) out.add(i === 4 ? v % 7 : v);
    }
    return out;
  });
  const at = new Date(now.getTime());
  at.setUTCSeconds(0, 0);
  for (let i = 0; i < 366 * 24 * 60; i++) {
    at.setUTCMinutes(at.getUTCMinutes() + 1);
    if (sets[0]!.has(at.getUTCMinutes()) && sets[1]!.has(at.getUTCHours()) && sets[2]!.has(at.getUTCDate()) && sets[3]!.has(at.getUTCMonth() + 1) && sets[4]!.has(at.getUTCDay())) {
      return at.toISOString().replace(".000Z", "Z");
    }
  }
  return null;
}

/** What a yes to a proposal makes: the team's trigger under the person's own principal, theirs. */
export function ownTriggerRow(fields: { team: string; name: string; owner: string; cron: string; profile: string; budget_micros?: number; session_id: string; artifact_id: string | null }): FakeTrigger {
  const at = new Date().toISOString();
  return {
    id: `trg-own-${fields.team}-${fields.name}`,
    team: fields.team,
    name: fields.name,
    principal: `svc:${fields.team}/own-${fields.owner.toLowerCase().replace(/[^a-z0-9]+/g, "-")}`,
    own_by: fields.owner,
    profile: fields.profile,
    agent: null,
    enabled: true,
    source: { kind: "schedule", cron: fields.cron, tz: "UTC" },
    prompt_template: "Rerun the report.",
    terms: { budget_micros: fields.budget_micros ?? 1_000_000, approvals: "deny", allow: ["publish_artifact"] },
    visibility: "private",
    review: "required",
    notify: [fields.owner],
    notify_url: null,
    concurrency: 1,
    last_fired_at: null,
    created_by: fields.owner,
    updated_at: at,
    revisions: [],
    made: { session_id: fields.session_id, artifact_id: fields.artifact_id },
  };
}

function json(row: FakeTrigger, now: Date): Record<string, unknown> {
  const cron = row.source["kind"] === "schedule" && typeof row.source["cron"] === "string" ? (row.source["cron"] as string) : null;
  const own = row.made ? {} : { agent: row.agent, prompt: row.prompt_template ?? "", allow: Array.isArray(row.terms?.["allow"]) ? row.terms["allow"] : [] };
  return {
    kind: row.made ? "rerun" : "own",
    ...own,
    id: row.id,
    team: row.team,
    name: row.name,
    principal: row.principal,
    enabled: row.enabled,
    source: row.source,
    cron,
    next_run_at: row.enabled && cron ? nextCronRun(cron, now) : null,
    last_run: row.last_run ?? null,
    budget_micros: typeof row.terms?.["budget_micros"] === "number" ? row.terms["budget_micros"] : null,
    profile: row.profile,
    lifespan: row.lifespan ?? "throwaway",
    ...(row.connections?.length ? { connections: row.connections.map((server) => ({ server, host: `mcp.${server}.example`, approved: row.approved?.includes(server) ?? false })), private_runs: true } : { private_runs: false }),
    session_id: row.made?.session_id ?? null,
    artifact_id: row.made?.artifact_id ?? null,
    starts_from: row.made ? { session_id: row.made.session_id, seq: 1 } : null,
  };
}

/** The methods, as the plane answers them for `subject`. */
export function ownTriggerRpc(plane: OwnTriggerPlane, subject: string, method: string, params: Record<string, unknown>): Answer {
  const now = plane.now?.() ?? new Date();
  const mine = plane.rows.filter((r) => r.own_by === subject && plane.teams.includes(r.team));
  if (method === "trigger.own.list") {
    return { result: { triggers: [...mine].sort((a, b) => `${a.team}/${a.name}`.localeCompare(`${b.team}/${b.name}`)).map((r) => json(r, now)), most_per_team: MOST } };
  }
  if (method === "trigger.own.put") return put(plane, subject, params, now);
  const ref = params["trigger"];
  if (typeof ref !== "string" || ref === "") return { error: { code: -32602, message: "invalid_params", data: { missing: "trigger" } } };
  const found = plane.rows.filter((r) => plane.teams.includes(r.team) && (r.id === ref || `${r.team}/${r.name}` === ref || r.name === ref));
  const row = found[0];
  if (!row) return { error: { code: -32005, message: "not_found", data: { trigger: ref } } };
  const own = ownSubject(row.team, subject);
  if (row.own_by !== subject) {
    return {
      error: {
        code: -32004,
        message: "forbidden",
        data: { trigger: `${row.team}/${row.name}`, principal: row.principal, reason: `${row.team}/${row.name} runs as ${row.principal}, not as your own principal ${own}; a team admin of ${row.team} switches it off or removes it` },
      },
    };
  }
  const name = `${row.team}/${row.name}`;
  // Its runs from their records (troupe #1536), with the session a yes made it from.
  if (method === "trigger.own.runs") {
    return { result: { runs: (row.runs ?? []).map((r) => ({ trigger: row.name, team: row.team, ...r })), made_from_session: row.made?.session_id ?? null } };
  }
  // Run now (troupe #1490), as `Troupe.Plane.Triggers.Own.run/3` answers: one run, which
  // goes until a test or the fake says it ended; refused while it is off or a run is going.
  if (method === "trigger.own.run") {
    if (!row.enabled) return { error: { code: -32004, message: "forbidden", data: { trigger: name, reason: "it is switched off; switch it on to run it" } } };
    const going = row.last_run;
    if (going && ["created", "running", "waiting"].includes(going.state)) {
      return { error: { code: -32006, message: "conflict", data: { trigger: name, run: going.id ?? null, session_id: going.session_id, reason: "a run of it is still going, and a trigger of yours runs one at a time" } } };
    }
    const at = now.toISOString();
    const id = `run-${row.name}-${Date.parse(at)}`;
    const session = `s-${id}`;
    plane.record(subject, "trigger.own.run", name, { window: `manual:${row.id}:${subject}:`, via: "own", principal: row.principal });
    row.last_run = { id, fired_at: at, state: "running", session_id: session, reason: null };
    row.last_fired_at = at;
    return { result: { run: { id, source: "manual", fired_at: at, state: "created", session_id: session, reason: null }, session_id: session, state: "created", trigger: json(row, now) } };
  }
  if (method === "trigger.own.delete") {
    if (row.gitops?.problem !== "missing") {
      const held = plane.held(subject, "trigger.delete", name);
      if (held) return held;
    }
    plane.record(subject, "trigger.delete", name, { via: "own", principal: row.principal, enabled: row.enabled, source: row.source, profile: row.profile });
    plane.rows.splice(plane.rows.indexOf(row), 1);
    return { result: { team: row.team, name: row.name, deleted: true } };
  }
  const enabled = method === "trigger.own.enable";
  if (!enabled && method !== "trigger.own.disable") return { error: { code: -32601, message: "method_not_found", data: { method } } };
  const held = plane.held(subject, "trigger.put", name);
  if (held) return held;
  plane.record(subject, "trigger.put", name, { via: "own", principal: row.principal, ...(row.enabled !== enabled ? { enabled: { from: row.enabled, to: enabled } } : {}) });
  row.enabled = enabled;
  row.updated_at = now.toISOString();
  return { result: { trigger: json(row, now) } };
}
