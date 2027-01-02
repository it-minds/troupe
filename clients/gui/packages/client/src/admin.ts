// The plane's administrative surface: types, and one call per method.
//
// Every entry here is a rename and nothing more. The plane's own `Admin.API` is a table
// of method names to functions, and the rule that keeps four callers behaving the same
// — the console, `troupe admin`, the MCP tools and this — is that none of them adds
// logic of its own. A screen that needed to compose two calls to mean one thing would
// be a fifth behaviour.
//
// Two things a caller must know, because the shapes do not say them:
//
//   * A list method answers with a bare array, not `{items: [...]}`. `admin.teams.list`
//     is `AdminTeam[]`.
//   * `forbidden` carries `data.required_role`, and `not_found` is what a team admin
//     gets for a team that is not theirs — whether it exists is itself privileged.

import type { AgentCheck } from "./agents.js";
import type { RunAction } from "./ownTriggers.js";
import type { ArtifactComment, ArtifactDetail } from "./artifacts.js";
import type { MemoryEntry } from "./entries.js";
import type { MemoryProposal } from "./instructions.js";
import type { NewsFields, NewsListing, NewsRow } from "./news.js";
import type { FeedbackFilters, FeedbackListing, FeedbackRow } from "./feedback.js";
import type { SessionRepository } from "./plane.js";
import type { UnpricedCalls } from "./profile.js";
import type { ActivationError } from "./wake.js";

/**
 * A session as `admin.sessions.list` describes it: who owns it, where it runs, what state
 * it is in and what it holds, and nothing it said. The plane's answer names no team and
 * no cost; a field it adds later arrives through the index signature.
 */
export interface AdminSessionRow {
  id: string;
  owner: string;
  /** The owner's name, where the plane has one (troupe #931); absent from an older plane. */
  owner_name?: string | null;
  profile: string | null;
  state: string;
  /** The agent it runs as (troupe #1267); absent from an older plane. */
  agent?: string | null;
  /** Why it stopped: `agent_not_here` for one parked because its pod would not run it as its agent. Absent from an older plane. */
  failed_reason?: string | null;
  /** The plane holds the prompt the session waited with, which a move sends (troupe #1295). Absent from an older plane. */
  has_prompt?: boolean;
  /** For a rerun's run, the session and archive it started on a copy of the files of. */
  rerun_of?: { session_id: string; seq: number } | null;
  /** Why its pods could not wake it, while they cannot, and on one parked for it (troupe #1459); null for one that woke. Absent from an older plane. */
  activation_error?: ActivationError | null;
  visibility: string | null;
  epoch?: number | null;
  last_seq?: number | null;
  object_bytes: number | null;
  workspace_bytes: number | null;
  pinned: boolean | null;
  pinned_by: string | null;
  /** How long it lasts (troupe #1209); absent from an older plane, whose every session is normal. */
  lifespan?: string | null;
  /** When a throwaway one is erased if nothing keeps it; null for any other. */
  erases_at?: string | null;
  /** Since when, and by what, it is sensitive (troupe #1239), `{at, by, how}`; null while it is not, absent from an older plane. */
  sensitive?: { at: string; by: string; how: string } | null;
  last_active_at: string | null;
  /** The GitHub repository it was created with, which its pod cloned; null for none. */
  repository?: { owner: string; name: string; ref?: string | null } | null;
  /** What it did there, as its pod reported it; null until it has done something. */
  github?: SessionGitHub | null;
  /**
   * Every repository it holds, the one above first, each with its own record (troupe #1207);
   * absent from an older plane.
   */
  repositories?: SessionRepository[] | null;
  /**
   * For a session running on a pod that has had a turn: whether that turn read the memory in
   * force for it (`current`) or an older version (`behind`). Absent otherwise, and from a
   * plane from before it.
   */
  memory?: "current" | "behind" | null;
  /**
   * For a session that has had a turn on a pod: the configuration bundle (its toolkit) that
   * turn ran with, its version and hash, when the turn began, and whether that is the
   * channel's current bundle at the time of asking (`current`) or an older one (`behind`)
   * (troupe #1562). Null for one with no turn on a pod, absent from an older plane.
   */
  toolkit?: AdminSessionToolkit | null;
  /**
   * Whether the harness offered it a rerun of a report (troupe #1355), oldest first, from the
   * audit trail; empty where it was never asked, absent from an older plane.
   */
  proposals?: AdminSessionProposal[];
  /** The pod an active session is on, by name; null for none (an active row on no pod is one the scaler counts). Absent from an older plane. */
  pod?: string | null;
  [k: string]: unknown;
}

/**
 * The configuration bundle a session's last turn on a pod ran with, as `admin.sessions.list`
 * carries it (troupe #1562): the version and hash the pod named as the turn began, when, and
 * whether the hash is the channel's current bundle's now.
 */
export interface AdminSessionToolkit {
  version: number;
  hash: string;
  at: string;
  standing: "current" | "behind";
}

/**
 * One rerun the harness offered in a session, as `admin.sessions.list` reads it back from the
 * audit trail: when, whether by rule at a publish or because the person asked the agent
 * (`by`), what a yes would have done (`mode`), and the answer, `null` for none yet.
 */
export interface AdminSessionProposal {
  id: string;
  key: string;
  at: string;
  mode: string | null;
  by: "rule" | "request" | null;
  answer: "accepted" | "later" | "never" | null;
  answered_at: string | null;
}

/**
 * A session's fix loop on GitHub, as the plane keeps it: the commit its clone started
 * from, the `troupe/*` branch it pushes and its last commit there, its draft pull request,
 * each CI round on it, and when it stopped after three red ones. Metadata only.
 */
export interface SessionGitHub {
  base?: string | null;
  branch?: string | null;
  commit?: string | null;
  tree?: string | null;
  pushes?: number | null;
  pushed_at?: string | null;
  pull_request?: { number: number; url: string } | null;
  rounds?: { commit: string; state: "red" | "green"; failing: string[]; at: string }[] | null;
  stopped?: { at: string; reason: string } | null;
}

/**
 * What erasing a session would do: what it holds, and the forks that survive it, since a
 * fork has its own key. `confirm` is what the typed confirmation must match.
 */
export interface SessionErasePreview {
  session_id: string;
  owner: string;
  /** The owner's name, from the identity record; absent where it has none, and from a plane before it. */
  owner_name?: string;
  profile: string | null;
  object_bytes: number | null;
  workspace_bytes: number | null;
  survivors: string[];
  survivor_count: number;
  confirm: string;
}

/**
 * What `admin.sessions.agent.move` answers (troupe #1267): how many sessions it moved, how
 * many it left because they run now, and each one whose team may not run `to`, with why.
 */
export interface AgentMoved {
  profile: string;
  from: string;
  to: string;
  moved: number;
  running: number;
  refused: Array<{ session_id: string; reason: string }>;
}

/** What `admin.session.erase` answers: `erasure_pending` where the key was not destroyed, and erasing again retries. */
export interface SessionErased {
  session_id: string;
  head_hash: string | null;
  state: "erased" | "erasure_pending" | string;
}

/**
 * What `admin.audit.verify` answers: how many rows the chain covers, how many were written
 * before it existed, from when, and `"ok"` or the first row that does not verify.
 */
export interface AuditIntegrity {
  checked: number;
  unchained: number;
  from: string | null;
  /** `"ok"`, or what the plane says of the first row that does not verify. */
  result: unknown;
}

/** What `admin.team.link` answers: the team, the group now counted, and how many people it has. */
export interface TeamLinked {
  team: string;
  group: string;
  members: number;
}

/**
 * What unlinking a group would do, and what `admin.team.unlink` did: who is in the group,
 * who keeps the team through another group, who loses it, and how many sessions those
 * people can open now. Sessions do not move; their team is fixed when they start.
 */
export interface TeamUnlinkEffect {
  team: string;
  group: string;
  in_group: number;
  keep_access: number;
  lose_access: number;
  losing: string[];
  sessions_they_can_open: number;
}

/** What naming or removing a team admin answers: the team's administrators as they now are. */
export interface TeamAdmins {
  team: string;
  admins: string[];
}

export interface AdminPod {
  pod: string;
  ordinal: number;
  healthy: boolean;
  draining: boolean;
  last_seen_at: string | null;
  /**
   * Removed: its substrate no longer runs it (a scale-down took it) and it has gone quiet.
   * Kept until the plane's sweep forgets it; not draining, not broken, and nowhere a drained
   * pod's sessions could go. Absent from a plane before troupe #883.
   */
  gone?: boolean;
  capacity: number;
  active_sessions: number;
  disk_fraction: number | null;
  version: string | null;
  bundle_hash: string | null;
  worker_id: string;
}

export interface AdminProfile {
  name: string;
  /**
   * Where the plane read it: `row`, or `resource` for a WorkerProfile applied to the cluster
   * directly that the plane keeps no row for, whose class, count, ceiling, channel and budget
   * are then null. Absent from a plane before it, which listed only rows.
   */
  source?: "row" | "resource" | string;
  /** The one profile this one extends, or null; everything else here is the profile in effect. */
  extends?: string | null;
  size_class?: string | null;
  max_sessions?: number | null;
  /** What the profile's sessions may spend in a calendar month (UTC), in millionths, in effect; null is none. */
  budget_micros?: number | null;
  warm_workers?: number | null;
  /** What makes these workers exist: `kubernetes`, or `ssh` for machines registered to it. */
  provisioner?: string | null;
  /** Each guarantee its substrate does not give for this profile, by name. */
  missing_guarantees?: string[];
  /** What stands in for a missing guarantee, which is weaker and not nothing. */
  guarantees_instead?: Record<string, string>;
  /** Whether a grant to a team needs a platform admin's say-so first. */
  unenforced?: boolean;
  replicas: number | null;
  sessions_per_pod: number | null;
  /** The most its pods could run at once and what bounds it; absent from a plane before it. */
  at_once?: AtOnce;
  /** The channel the profile names, or has from the profile it extends. */
  channel: string | null;
  /** The channel its pods load: the bundle the plane composes for it, where it extends a profile on another channel. */
  bundle_channel?: string | null;
  image: string | null;
  /** `null` where the plane could not ask the cluster, which is not the same as none. */
  conditions: Array<{ type?: string; status?: string; reason?: string; message?: string; [k: string]: unknown }> | null;
  pods: AdminPod[];
  capacity: number;
  active_sessions: number;
  [k: string]: unknown;
}

/**
 * Where a profile or a trigger comes from on a plane in `gitops` mode, and what the last
 * pass made of it: `refused` (with the reasons), `missing` (a row the cluster has no
 * resource for), `plane_only` or `unwritten`. Absent, or null, in `direct` mode.
 */
export interface GitopsState {
  locked: boolean;
  source: string | null;
  /** The Trigger resource's name, for a trigger. */
  resource?: string | null;
  generation: number | null;
  problem: string | null;
  problem_generation?: number | null;
  reasons: string[];
}

/** What the cluster policy makes of a profile: allowed, or the violations admission would refuse. */
export interface PolicyVerdict {
  "allowed?": boolean;
  violations: unknown[];
}

/**
 * One profile in full, as `admin.profile.get` answers: the summary the list gives, the
 * spec as it was asked for (in the resource's own camelCase, every field of it), what the
 * cluster policy makes of it, the channel's bundle and how far its pods have it, and any
 * server the bundle calls as the profile that the profile names no identity for.
 */
export interface ProfileDetail {
  /** `row`, or `resource` for a profile composed from its WorkerProfile, as `profile.get` says; absent from a plane before it. */
  source?: "row" | "resource" | string;
  /** What only a row keeps, which a profile read from its resource has none of (`channel`, `room`, `budget`); empty for a row. */
  not_kept?: string[];
  profile: AdminProfile;
  /** The spec as it was written: for a profile that extends another, only what it sets itself. */
  spec: Record<string, unknown> | null;
  /** The profile as it was written, `extends` included: what an editor loads and sends back. */
  written?: ProfileWritten;
  /** The profiles that extend this one. */
  extended_by?: string[];
  policy: PolicyVerdict | null;
  bundle: { channel: string | null; published: number | null; "adopted?"?: boolean | null; pods?: number; current?: string[]; stale?: unknown[]; [k: string]: unknown } | null;
  identity_problems: string[];
  gitops: GitopsState | null;
  /** The profile's monthly budget in effect, whose it is, and what its sessions spent and hold this month; null for one read from its resource. */
  budget?: ProfileBudget | null;
  /** Asked for with `effective`: the profile in effect, each field with the profile it came from. */
  effective?: EffectiveProfile;
}

/** A profile's own monthly ceiling on what its sessions spend. */
export interface ProfileBudget {
  budget_micros: number | null;
  budget_period: string;
  /** The profile whose budget is in effect: this one, or one it extends. Null for none. */
  set_by: string | null;
  spent_micros: number;
  reserved_micros: number;
  /** The month's calls nobody priced, which `spent_micros` counts as free; null for none, absent from a plane before it. */
  unpriced?: UnpricedCalls | null;
}

/** One agent, skill, MCP server or ACP agent in the bundle a profile's pods load, with the profile whose channel gave it. */
export interface BundleEntry {
  kind: "agents" | "skills" | "mcp_servers" | "acp_agents" | string;
  name: string;
  from: string;
  /** The channel whose bundle gave it; null for a server the profile wrote itself. */
  channel: string | null;
  /** The organisation's channel gave it, which lies under every profile's own. */
  organisation?: boolean;
}

/** The bundle a profile's pods load: one channel's, or the one the plane composes from the channels of its chain. */
export interface EffectiveBundle {
  channel: string;
  hash: string | null;
  composed: boolean;
  /** What it is made from, in order: a channel's bundle, or the MCP servers a profile wrote itself, each under its profile. */
  layers: Array<{ profile: string; channel?: string; servers?: string[]; organisation?: boolean }>;
  entries: BundleEntry[];
  /** A child's entry with a parent's name that does not say override: true, and so is not in effect. */
  problems: string[];
}

/** What a profile's administrator wrote, before anything it extends is laid under it. */
export interface ProfileWritten {
  extends: string | null;
  image?: string | null;
  size_class?: string | null;
  max_sessions?: number | null;
  budget_micros?: number | null;
  warm_workers?: number | null;
  provisioner?: string | null;
  spec?: Record<string, unknown> | null;
  [k: string]: unknown;
}

/** A profile resolved through what it extends: one entry per value, with the profile it came from. */
export interface EffectiveProfile {
  extends: string | null;
  /** From the profile that extends nothing down to this one. */
  chain: string[];
  profile: Record<string, unknown> | null;
  fields: Array<{ path: string; value: unknown; from: string }>;
  /** What the resolution reports: a parent's key or server this one has no credential of its own for, a server name that clashes. */
  problems: string[];
  /** The bundle its pods load, each entry with where it came from; null where the chain does not resolve. */
  bundle?: EffectiveBundle | null;
}

/**
 * A profile as `admin.profile.put` and `admin.profile.preview` take it: an
 * administrator's answers, and the rest of the spec. The whole thing: absent fields are
 * not kept by the plane.
 */
export interface ProfileWrite {
  name: string;
  /** The one profile this one extends; null or absent for none. */
  extends?: string | null;
  image?: string;
  /** Null, for a profile that extends another, is its parent's. */
  size_class?: string | null;
  max_sessions?: number | null;
  /** The monthly budget, in millionths; null or 0 for none. Below a parent's only, for a profile that extends one. */
  budget_micros?: number | null;
  warm_workers?: number;
  provisioner?: string;
  spec?: Record<string, unknown>;
}

/** What a profile that extends the one written becomes with the write: its diff, the policy's verdict, and what would refuse the write. */
export interface ProfileBelow {
  name: string;
  changes: AuditChanges;
  policy: PolicyVerdict | null;
  problem: string | null;
}

/** What a profile would become, unwritten: the policy's verdict and the diff the audit would record. */
export interface ProfilePreview {
  policy: PolicyVerdict;
  changes: AuditChanges;
  mode: string;
  /** Every profile below the one previewed, as the write would leave it. */
  extended_by?: ProfileBelow[];
  /** The ceiling the write leaves against the most its pods could run at once; absent from a plane before it. */
  capacity?: { max_sessions: number | null; at_once: AtOnce; above: boolean };
  /**
   * What resolving the write against the profile it extends has to say, none of it refusing
   * the write: a parent's restriction holding over what it sets, a key not inherited. Absent
   * from a plane before it.
   */
  problems?: string[];
}

/**
 * The most sessions a profile's pods could run at once, and what bounds it: the hosts
 * registered for it, or the cluster policy's replicas; `sessions: null` where nothing
 * does, the plane adding pods up to `max_sessions`.
 */
export interface AtOnce {
  sessions: number | null;
  by: "hosts" | "policy" | null;
}

/** The sentence a ceiling above what the pods could run earns, or null where it is not above or nothing bounds them. */
export function ceilingAboveWords(profile: string, maxSessions: number | null | undefined, atOnce: AtOnce | null | undefined): string | null {
  if (typeof maxSessions !== "number" || !atOnce || atOnce.sessions === null || maxSessions <= atOnce.sessions) return null;
  const why = atOnce.by === "hosts" ? "the hosts registered for it" : "the cluster policy's most replicas";
  return `${profile} allows ${maxSessions} sessions at once, and its pods can run ${atOnce.sessions} at once (${why}): saved as a limit, not a promise, so no more than ${atOnce.sessions} run.`;
}

/** What `admin.profile.put` answers: the profile, what moved, and how it reached the cluster. */
export interface ProfilePut {
  profile: AdminProfile;
  changes: AuditChanges;
  provisioning: unknown;
  identity_problems: string[];
  /** Each profile below this one that was written again, with what changed in it. */
  extended_by?: Record<string, { changes: AuditChanges; provisioning: unknown }>;
}

export interface TeamSpend {
  name: string;
  budget_micros: number | null;
  budget_period: string | null;
  spent_micros: number;
  reserved_micros: number;
  /** Calls of the period nobody priced, which `spent_micros` counts as free; absent from a plane before it. */
  unpriced_calls?: number;
}

export interface FleetOverview {
  profiles: AdminProfile[];
  teams: TeamSpend[];
  sessions: { active: number; dormant: number; read_only: number };
  /** A platform admin's only: what the plane's OpenBao role may do. */
  openbao?: OpenBaoCheck;
  /** A platform admin's only: the plane's own model's calls this calendar month, and what it may be asked now. */
  assistant?: AssistantMonth;
}

/**
 * The plane's own model's calls in the calendar month (UTC), from `admin.overview`: how
 * many, what they cost, how many nobody priced, since when, and `asks`, the purposes that
 * may be asked now (none while the setting `assistant` is off).
 */
export interface AssistantMonth {
  calls: number;
  cost_micros: number;
  unpriced: number;
  since: string;
  asks: string[];
}

/** A reading of a month's spend by the plane's own model (`admin.assistant.usage`). */
export interface AssistantUsage {
  analysis: string;
  model: string;
  cost_micros: number;
  /** False where the gateway said nothing of what the call cost. */
  priced: boolean;
  asked_at: string;
}

/**
 * A step of a profile's record of use (`admin.fleet.history`): the most seen in it of each
 * figure, and the sums of what happened in it. `pods` heartbeating, `wanted` the pods the
 * scaler asked for, `capacity` the places on pods taking sessions, `turns` the sessions
 * with a turn running.
 */
export interface FleetMinute {
  at: string;
  minutes: number;
  pods: number;
  wanted: number | null;
  capacity: number;
  active: number;
  pending: number;
  turns: number;
  ceiling: number | null;
  scale_ups: number;
  scale_downs: number;
  waits: number;
  wait_ms_max: number | null;
  refused: number;
}

/** What a profile's record comes to over the period asked for. */
export interface FleetSummary {
  minutes: number;
  peak_active: number;
  typical_active: number;
  peak_turns: number;
  typical_turns: number;
  peak_pods: number;
  minutes_at_ceiling: number;
  pod_hours: number;
  session_hours: number;
  turn_hours: number;
  /** Session-minutes over place-minutes; null where no pod had a place. */
  fill: number | null;
  scale_ups: number;
  scale_downs: number;
  /** Placed at once: from the create or the wake until the pod had the session. */
  starts: number;
  start_ms_typical: number | null;
  start_ms_max: number;
  /** Had to wait for a place. */
  waits: number;
  wait_ms_typical: number | null;
  wait_ms_max: number;
  refused: number;
}

/** A pod's memory and CPU, as its cgroup said, with this many sessions on it. */
export interface FleetBySessions {
  sessions: number;
  pod_minutes: number;
  memory_bytes_peak: number | null;
  memory_bytes_typical: number | null;
  cpu_millicores_peak: number | null;
  cpu_millicores_typical: number | null;
}

/** How a profile's pods were used over a period, from the plane's record of a row a minute. */
export interface FleetHistory {
  profile: string;
  from: string;
  to: string;
  step_minutes: number;
  kept_days: number;
  minutes: FleetMinute[];
  summary: FleetSummary;
  by_sessions: FleetBySessions[];
}

/**
 * One thing the plane does with its OpenBao credential, checked look-only: whether its
 * role holds it, the sentence that says so, and for one it lacks the paths and the `bao`
 * lines an OpenBao administrator runs to grant it. `required: false` is the GitHub App's.
 */
export interface OpenBaoGrant {
  id: string;
  policy: string;
  required: boolean;
  ok: boolean;
  detail: string;
  missing: Array<{ path: string; capabilities: string[] }>;
  fix: string | null;
}

/** The check as a whole. `error` is a sentence where it could not be made at all, `fix` what to run for it. */
export interface OpenBaoCheck {
  ok: boolean;
  error: string | null;
  fix: string | null;
  grants: OpenBaoGrant[];
}

/** A group a team draws its members from. Membership is the provider's; this is the link. */
export interface AdminTeamGroup {
  external_id: string;
  display_name: string | null;
  issuer?: string | null;
  linked_by?: string | null;
}

/**
 * A group the identity provider has told the plane about. `looks_duplicated` is set when
 * another group has its display name under a different id, which is usually a groups claim
 * naming it by its name while SCIM pushes its id: the other ids, and that mismatch in words.
 */
export interface AdminGroup {
  external_id: string;
  display_name: string | null;
  looks_duplicated?: { others: string[]; likely: string } | null;
  /** Whether a team draws its members from it. */
  linked?: boolean;
  /** When it last arrived in somebody's sign-in; `null` for a group only SCIM pushed. */
  last_seen_at?: string | null;
}

/** A person in a team, with their own spend beside the team's. Read-only, always. */
export interface AdminTeamMember {
  subject: string;
  display_name?: string | null;
  budget_micros?: number | null;
  spent_micros?: number;
  reserved_micros?: number;
  /** The month's calls of theirs nobody priced, which `spent_micros` counts as free. */
  unpriced_calls?: number;
}

/** A team's GitHub policy, as `admin.teams.list` answers it and `admin.team.update` takes it. */
export interface TeamGitHub {
  repositories: string[];
  /** Pushes a run may make; the lower of this and the profile's `github.maxPushes` holds. */
  max_pushes: number | null;
  /** Runs on a repository its triggers may have going at once. */
  max_runs: number | null;
  /** Runs a sweep may start on one issue that end without a fix before it leaves the issue for a person. */
  max_attempts?: number | null;
}

export interface AdminTeam extends TeamSpend {
  members_may_control: boolean | null;
  idle_timeout_seconds: number | null;
  cache_eviction_days: number | null;
  erase_after_days: number | null;
  pins_allowed: boolean | null;
  /** Whether a member may turn on a trigger the harness proposed (troupe #1208); absent from an older plane. */
  members_may_schedule?: boolean | null;
  volume_storage_class: string | null;
  volume_size: string | null;
  /** A platform admin's to set; whether the team may be granted a profile nothing is enforced on. */
  allow_unenforced_workers?: boolean | null;
  /** Whether the team's people may offer a laptop session for steering from another device (#58). Absent from a plane older than the field. */
  remote_offering_allowed?: boolean | null;
  /**
   * What the team's sessions may do on GitHub: the repositories they may name (`owner/name`,
   * or `owner/*`; none listed names none) and the fix loop's caps. Its own administrators'.
   * Absent from a plane older than the field.
   */
  github?: TeamGitHub;
  /** What the team's artifacts hold now, in bytes. Absent from a plane older than artifacts. */
  artifact_bytes?: number;
  /** The most the team's artifacts may hold, in bytes; 0 is no quota. Absent from a plane older than artifacts. */
  artifact_quota_bytes?: number;
  admins: string[];
  grants: Array<{ profile: string; volume_mode: string | null }>;
  groups: AdminTeamGroup[];
  members: AdminTeamMember[];
  spend_by_model: Array<Record<string, unknown>>;
  /** Each laddered setting as it resolves for this team, beside the team's own columns above. */
  effective?: LadderValue[];
}

/**
 * What every admin write answers beside its result: the diff the audit records for it, one
 * dotted path per field that moved (`client_enforced.max_turns`), from and to.
 */
export type AuditChanges = Record<string, { from: unknown; to: unknown }>;

/** What `admin.team.update` answers: the team as it now is, and what moved. */
export interface TeamUpdated {
  team: AdminTeam;
  changes: AuditChanges;
}

/**
 * One setting more than one rung decides, as the ladder resolves it: the value in force,
 * the rung that decided it, what a team may not go past, and every rung that had an
 * opinion. `admin.setting.effective` answers one; a team's `effective` is all of them.
 */
export interface LadderValue extends SettingNaming {
  key: string;
  /** The team's own column the setting lands in. */
  field: string;
  value: unknown;
  decided_by: "deployment" | "platform" | "team" | string;
  ceiling: unknown;
  opinions: Array<{ rung: string; value: unknown }>;
  team?: string | null;
}

/** One component's version policy, and who set it last. */
export interface ClientPolicy {
  component: string;
  recommended: string | null;
  minimum: string | null;
  blocked: string[];
  updated_by: string | null;
  updated_at: string | null;
}

/** How a client last seen stands against its component's policy as it is now. */
export type ClientStanding = "current" | "behind" | "refused";

/** How many of a component's clients last seen are current, behind the recommended version, or refused at their next `initialize`. */
export interface ClientCounts {
  current: number;
  behind: number;
  refused: number;
}

/** One person's client of one kind, as the plane last saw it at `initialize`. */
export interface ClientSeen {
  subject: string;
  display_name: string | null;
  version: string;
  /** What the client said it runs on, where it said. */
  platform: string | null;
  /** When the plane first saw this version from them. */
  since: string;
  seen_at: string;
  standing: ClientStanding;
}

/** A component's clients last seen: the counts, and the people. A team admin's is their teams' people. */
export interface ClientFleet extends ClientCounts {
  people: ClientSeen[];
}

/** What `admin.clients.get` answers: a policy per component (`tui`, `daemon`, `desktop`), and its clients. A plane from before it answers no `fleet`. */
export interface ClientVersions {
  clients: Record<string, ClientPolicy>;
  fleet?: Record<string, ClientFleet>;
}

/** What `admin.clients.put` takes: the keys to change, `null` to clear one, `blocked` whole. */
export interface ClientPolicyChange {
  recommended?: string | null;
  minimum?: string | null;
  blocked?: string[];
}

/** What `admin.clients.put` answers: the policy as it now stands, and what moved. */
export interface ClientPolicyPut extends ClientPolicy {
  changes: AuditChanges;
  /** How the component's clients last seen stand against the policy now, as the audit records it. */
  affected?: ClientCounts;
  /** True where it was a dry run: nothing was written. Absent from a plane before it. */
  dry_run?: boolean;
}

const RELEASE_VERSION = /^v?(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?(?:\+[0-9A-Za-z.-]+)?$/;

/**
 * A version as a policy names it, the way releases are numbered (`0.38.0-beta`, a leading
 * `v` dropped), or `null` for one SemVer cannot read, which the plane refuses in a policy.
 */
export function releaseVersion(version: string): string | null {
  const m = RELEASE_VERSION.exec(version.trim());
  return m ? `${m[1]}.${m[2]}.${m[3]}${m[4] ? `-${m[4]}` : ""}` : null;
}

/**
 * Whether `a` comes before `b` as SemVer orders them, as the plane orders a policy's
 * versions: the numbers, then a pre-release before none (`0.38.0-beta` before `0.38.0`).
 * False where either is not a version SemVer reads.
 */
export function versionOlder(a: string, b: string): boolean {
  const x = RELEASE_VERSION.exec(a.trim());
  const y = RELEASE_VERSION.exec(b.trim());
  if (!x || !y) return false;
  for (let i = 1; i <= 3; i += 1) {
    if (Number(x[i]) !== Number(y[i])) return Number(x[i]) < Number(y[i]);
  }
  const [p, q] = [x[4], y[4]];
  if (p === q) return false;
  if (!p) return false;
  if (!q) return true;
  const ps = p.split(".");
  const qs = q.split(".");
  for (let i = 0; i < Math.min(ps.length, qs.length); i += 1) {
    const [s, t] = [ps[i]!, qs[i]!];
    if (s === t) continue;
    const [sn, tn] = [/^\d+$/.test(s), /^\d+$/.test(t)];
    if (sn && tn) return Number(s) < Number(t);
    if (sn !== tn) return sn;
    return s < t;
  }
  return ps.length < qs.length;
}

/**
 * How a client's version stands against a policy, as the plane judges it at `initialize`:
 * refused on a blocked version or below the minimum, behind below the recommended one,
 * else current. A version SemVer cannot read is judged against `blocked` alone.
 */
export function clientStanding(policy: Pick<ClientPolicy, "recommended" | "minimum" | "blocked">, version: string): ClientStanding {
  if (policy.blocked.includes(version)) return "refused";
  if (policy.minimum && versionOlder(version, policy.minimum)) return "refused";
  if (policy.recommended && versionOlder(version, policy.recommended)) return "behind";
  return "current";
}

/**
 * A key an organisation may enforce on people's own machines, as the plane lists it on
 * the `client_enforced` setting: what enforcing it means (`kind`, and `order` from the
 * loosest end for an order), and the type its value takes.
 */
export interface EnforceableKey {
  key: string;
  kind: "ceiling" | "order" | "fixed" | string;
  /** What the value is to a lower layer, in words: "the most it may be". */
  meaning: string;
  order?: unknown[];
  type: "enum" | "string" | "boolean" | "integer" | string;
  values?: string[];
  min?: number;
}

/** What `admin.setting.put` and `admin.setting.reset` answer. */
export interface SettingChanged {
  key: string;
  value: unknown;
  /** When it takes effect, in a sentence. */
  effect: string;
  changes: AuditChanges;
}

/**
 * What removing a team takes with it, and what it leaves. `admin.team.disable.preview`
 * answers with this and `admin.team.disable` returns the same shape once it is done, so
 * the dialog and the deed are one list. Sessions are the one thing kept: their team is
 * fixed at create and the column is nulled.
 */
export interface TeamDisableEffect {
  team: string;
  groups: string[];
  members: number;
  grants: string[];
  admins: string[];
  principals: string[];
  triggers: string[];
  sessions_kept: number;
  confirm: string;
}

export interface BundleSummary {
  channel: string;
  version: number;
  hash: string;
  summary: { agents?: string[]; skills?: string[]; mcp_servers?: string[]; [k: string]: unknown } | null;
  published_at: string | null;
  published_by: string | null;
  retired_at: string | null;
}

/**
 * A channel a `ConfigBundle` resource names, on a plane in `gitops` mode: `locked` while the
 * resource holds it (a person's publish is refused), the generation and the revision the
 * last pass read it at and the version that made, and any problem the pass reported:
 * `refused` (with the reasons), or `retired` where an administrator retired the version
 * the repository's content is. `configmaps` are the ConfigMaps the skills' files were read
 * from, which an older plane does not send.
 */
export interface ChannelGitops extends GitopsState {
  resource: string;
  version: number | null;
  revision: string | null;
  configmaps?: Array<{ name: string; resource_version: string }>;
}

/** One channel worth listing (`admin.bundle.channels`): its current version, who follows it, and what a repository says of it. */
export interface BundleChannel {
  channel: string;
  current: BundleSummary | null;
  followers: string[];
  /** The channel under every profile's own (`organisation_channel`); its followers are those that name it themselves. */
  organisation?: boolean;
  /** Null where no `ConfigBundle` names the channel, and on a `direct` plane. */
  gitops: ChannelGitops | null;
}

export interface BundleDetail extends BundleSummary {
  content: Record<string, unknown>;
  /** What the version carries, read whole: null for one an older plane published and this one cannot read. */
  detail: {
    schema?: unknown;
    agents?: Array<{ name: string; mode?: string | null; description?: string | null; skills?: string[] | null }>;
    /** `agents`: the agents the skill opens itself to beside those whose own `skills:` opens it; null where it says nothing. */
    skills?: Array<{ name: string; description?: string | null; agents?: string[] | "all" | null; files?: string[]; assets?: Array<{ path: string; bytes: number }> }>;
    mcp_servers?: Array<{ name: string; url: string; credential_ref?: string | null; header?: string | null; permission?: string | null; tools?: string[] | null; secret?: string | null }>;
    [k: string]: unknown;
  } | null;
  /** Per profile on the channel: how many pods it has, which report this version, and which are behind. */
  adoption: Array<{ profile?: string; pods?: number; current?: string[]; ahead?: string[]; stale?: Array<{ pod: string; reported: string | null }>; "adopted?"?: boolean; composed?: boolean; [k: string]: unknown }>;
}

/**
 * What publishing a document would change against the channel's current version (or the
 * one named as `from`), from the same diff the audit is written from, and which teams lose
 * an entry they were allowed because this version no longer has it.
 */
export interface BundlePreview {
  channel: string;
  from: number | null;
  hash: string;
  changes: AuditChanges;
  removed: Array<{ kind: string; name: string }>;
  losers: Array<{ team: string; profile: string; kind: string; name: string }>;
  /**
   * How many sessions on the channel's profiles, erased ones aside, run as an agent this
   * document does not offer there: parked at their next start unless moved first (troupe
   * #1267). Absent from an older plane.
   */
  stranded?: number;
}

export interface AuditRow {
  actor: string;
  /** The actor's name, where the plane has one (troupe #931); absent from an older plane. */
  actor_name?: string | null;
  action: string;
  subject_kind: string | null;
  subject_id: string | null;
  detail: Record<string, unknown> | null;
  occurred_at: string;
}

export interface ServicePrincipal {
  subject: string;
  name: string | null;
  description: string | null;
  profiles: string[];
  /** The person answerable for what it does, a member of its team. */
  sponsor?: string | null;
  /** `active`, `disabled` (somebody did), or `needs_sponsor` (its sponsor left): three states, not two. */
  state?: "active" | "disabled" | "needs_sponsor" | string;
  disabled_reason?: string | null;
  created_by: string | null;
  created_at: string | null;
  disabled_at: string | null;
  last_used_at: string | null;
  enabled: boolean;
  /** Present exactly once, in the answer to `create` and `rotate`. Never stored. */
  secret?: string;
}

export interface Trigger {
  id: string;
  team: string;
  name: string;
  principal: string | null;
  /** The person whose own trigger it is (troupe #1235): it runs as their own principal, and they may switch it off and remove it; null for any other. */
  own_by?: string | null;
  profile: string | null;
  agent: string | null;
  enabled: boolean;
  source: Record<string, unknown> | null;
  prompt_template: string | null;
  terms: Record<string, unknown> | null;
  visibility: string | null;
  /** `required` or `none`: whether a person is expected to look at each run. */
  review: string | boolean | null;
  /** Subjects made collaborators on every run's session. */
  notify: string[] | Record<string, unknown> | null;
  notify_url?: string | null;
  /** Whether the people in `notify` are told on their own clients when a run ends; absent from a plane before it. */
  notify_on_end?: boolean;
  concurrency: number | null;
  /** How long its runs' sessions last (troupe #1536): throwaway for a trigger made since; absent from an older plane, whose runs were normal. */
  lifespan?: string | null;
  last_fired_at: string | null;
  created_by: string | null;
  updated_at: string | null;
  /** Whether it has a webhook key and when that was minted; never the key. */
  has_key?: boolean;
  key_rotated_at?: string | null;
  key_rotated_by?: string | null;
  /** Whether it checks a sender's signature beside its key, and by which scheme and header; never the secret. */
  has_signature?: boolean;
  signature?: TriggerSignature | null;
  /** `rerun` for one a yes to a proposal made, `prompt` otherwise; absent from a plane before it. */
  kind?: "rerun" | "prompt" | (string & {}) | null;
  /** The session and archive a rerun's next run starts on a copy of. */
  starts_from?: { session_id: string; seq: number } | null;
  /** The revision its document now hashes to. */
  revision?: TriggerRevision | null;
  /** On a `gitops` plane: the resource it comes from, and what the last pass made of it. */
  gitops?: GitopsState | null;
  /** On a `direct` plane: the Trigger resource an administrator copied it from, and its generation then; null for a row nobody copied. */
  copied_from?: string | null;
  copied_generation?: number | null;
}

/** The schemes a webhook trigger checks a sender's signature by. */
export type SignatureScheme = "hmac_sha256_hex" | "standard_webhooks" | "slack_v0";

/** A sender's signature a webhook trigger checks, as a listing gives it: never the secret. */
export interface TriggerSignature {
  scheme: SignatureScheme;
  /** The header the signature is read from. */
  header: string;
  rotated_at?: string | null;
  rotated_by?: string | null;
}

/** What `admin.trigger.put`'s `signature` takes: the secret where the sender issues one, left out to have one minted. */
export interface SignatureRequest {
  scheme: SignatureScheme;
  header?: string;
  secret?: string;
}

/** A signature as a put or a rotation answers it: `secret` only where the plane minted it, this once. */
export interface SignatureSet {
  scheme: SignatureScheme;
  header: string;
  secret?: string;
}

/**
 * Where a team's row stands against the Trigger resource of its name, on a `direct` plane:
 * `copied` (it says what the resource says), `changed` (the resource moved past the copied
 * generation), `differs` (edited in the console since), `gone` (the cluster has no such
 * resource; the row goes on running) or `not_copied` (a row nobody copied, which a copy
 * would take over). `diff` is field by field, from the row to the resource: what a copy
 * would change. Null where the resource does not pass, and for `gone`.
 */
export interface TriggerCopyState {
  state: "copied" | "changed" | "differs" | "gone" | "not_copied";
  trigger_id: string;
  copied_generation: number | null;
  diff: AuditChanges | null;
}

/** A Trigger resource in the plane's namespace, as a `direct` plane sees it and never acts on. */
export interface TriggerResource {
  /** Its name, `<team>.<trigger>`. */
  resource: string;
  /** The team it names, or null where this plane has no such team (shown to a platform admin). */
  team: string | null;
  name: string;
  generation: number | null;
  principal: unknown;
  profile: unknown;
  source: Record<string, unknown> | null;
  /** Whether it would pass the plane's checks today, and if not, why. */
  passes: boolean;
  reasons: string[];
  /** Where the team's row of its name stands against it, or null where there is none. */
  copy: TriggerCopyState | null;
}

/** What `admin.triggers.repository` answers: the team's Trigger resources, and its copied rows whose resource has gone. */
export interface TriggerRepository {
  team: string;
  /** Where the resources come from, as the deployment says; display only. */
  source: string | null;
  /** False where the cluster did not list them, with the reason. */
  listed: boolean;
  reason: string | null;
  resources: TriggerResource[];
  gone: Array<TriggerCopyState & { resource: string; team: string; name: string }>;
}

/** What `admin.trigger.copy` answers: the row as it now is, what moved, its revision, and a minted key this once. */
export interface TriggerCopied {
  trigger: Trigger;
  changes: AuditChanges;
  revision: TriggerRevision;
  resource: string;
  generation: number | null;
  /** Whether this copy made the row, rather than changing one in place. */
  made: boolean;
  key?: string;
  url?: string;
}

/** One revision of a trigger's document: what it froze, who made it and when. */
export interface TriggerRevision {
  id?: string;
  revision: number;
  hash: string;
  reconstructed?: boolean;
  created_by: string | null;
  created_at: string | null;
  /** In `admin.trigger.revisions`' answer: the document this revision froze. */
  document?: Record<string, unknown>;
}

/**
 * What `admin.trigger.put` answers: the trigger as it now is, what moved, and its revision.
 * A new webhook trigger is made with its key: `key` and `url` are in this answer once, and
 * in nothing after it.
 */
export interface TriggerPut {
  trigger: Trigger;
  changes: AuditChanges;
  revision: TriggerRevision;
  key?: string;
  url?: string;
  /** The signature this put set; its `secret` only where the plane minted it. */
  signature?: SignatureSet;
  /** Where OpenBao would not take the signature's secret: the trigger is saved, and this says why it checks none. */
  signature_refused?: string;
}

/** What `admin.trigger.key.rotate` with `which: "signature"` answers: where to send, and the signature, its minted secret this once. */
export interface TriggerSignatureRotated {
  team: string;
  name: string;
  which: "signature";
  url: string;
  signature: SignatureSet;
  rotated_at: string;
}

/**
 * What `admin.trigger.run` answers: the run it made (or the one a second click in the same
 * minute already made), the session it started, if any, and how the run stands.
 */
export interface TriggerFired {
  run: TriggerRun;
  session_id: string | null;
  state: TriggerRun["state"];
}

/** What `admin.trigger.key.rotate` answers: where to send, and the key, this once. */
export interface TriggerKey {
  team: string;
  name: string;
  /** The plane's path a sender POSTs to, from its base URL. */
  url: string;
  key: string;
  rotated_at: string;
}

export interface TriggerRun {
  id: string;
  trigger: string;
  /** The team whose trigger it is. */
  team?: string;
  trigger_id: string;
  idempotency_key: string;
  session_id: string | null;
  fired_at: string;
  fired_by: string | null;
  /** How the firing arrived: schedule, webhook, manual and the rest. */
  source?: string | null;
  revision?: number | null;
  revision_hash?: string | null;
  event: Record<string, unknown> | null;
  state: "created" | "running" | "waiting" | "done" | "failed" | "skipped" | string;
  status: string | null;
  done_reason: string | null;
  failed_reason?: string | null;
  pending_approvals: number | null;
  pending_questions?: number | null;
  cost_micros: number | null;
  /** The GitHub repository a run on one worked in, `owner/name`; null for none. */
  repository?: string | null;
  /** The issue that started it, where GitHub did. */
  issue?: { number: number; url: string | null; title: string | null } | null;
  /** What its session did on GitHub: its branch, its draft pull request and the CI rounds on it. */
  github?: SessionGitHub | null;
  /** Why a skipped run started nothing: the cap that said no; for one that ended, why it ended as it did. Absent from a plane older than the field. */
  reason?: string | null;
  /** How it ended, from its record (troupe #1536): `done`, `failed`, `stopped` or `interrupted`; null while it runs, absent from an older plane. */
  outcome?: string | null;
  ended_at?: string | null;
  /** What it did, by server and tool, and how many of those calls failed; absent from an older plane. Never what was sent or answered. */
  actions?: RunAction[];
  problems?: number;
  /** The artifact its session last published, and the version. */
  artifact_id?: string | null;
  artifact_version?: number | null;
  /** Whether its session has been erased: the record stays, and a link to the session opens nothing. */
  session_erased?: boolean;
  /** `rerun` or `prompt`; absent from a plane before it. */
  kind?: "rerun" | "prompt" | (string & {}) | null;
  /** The session and archive it started on a copy of the files of. */
  started_from?: { session_id: string; seq: number } | null;
  reviewed_by: string | null;
  reviewed_at: string | null;
}

/**
 * How a person reads and types a setting's value. Not the value's own unit: a `dollars`
 * value is millionths of a dollar and a `minutes` one seconds, on the wire both ways.
 */
export type SettingUnit = "days" | "days_or_off" | "hours" | "minutes" | "seconds" | "dollars" | "bytes" | "count" | "switch" | "text" | "choice" | "url";

/** A setting's name and unit, as `admin.settings.list` and `admin.setting.effective` carry them; absent from a plane from before them. */
export interface SettingNaming {
  /** The reader's name for it, which heads its row: "Erase a session after". */
  label?: string | null;
  unit?: SettingUnit | string | null;
  /** A `choice`'s values with the words each is picked by, in the order offered. */
  choices?: Array<{ value: string; label: string }> | null;
}

export interface PlatformSetting extends SettingNaming {
  key: string;
  /** Absent for a secret: the plane says `set` and nothing more. */
  value?: unknown;
  source: "stored" | "deployed" | "unset" | string;
  group?: string;
  type?: string;
  /** The choices of an enum setting. */
  values?: string[] | null;
  /** On the enforced set (`type: "enforced"`): the keys it may hold. */
  enforceable?: EnforceableKey[];
  summary?: string;
  consequence?: string;
  /** Older name for `summary`; the plane has never sent it. */
  description?: string;
  effect?: string;
  effect_description?: string;
  editable?: boolean;
  secret?: boolean;
  set?: boolean;
  deployed?: unknown;
  /** The switch this one is listed under: shown only while that setting is on. */
  shown_when?: string;
  [k: string]: unknown;
}

/** What `admin.settings.list` answers with: the settings, their panels, and the ladder. */
export interface SettingsList {
  /** `note`, where a panel has one: what the plane says of it now, such as whether a key is set. */
  groups: Array<{ key: string; title: string; blurb: string; note?: string }>;
  settings: PlatformSetting[];
  ladder: unknown;
  laddered: string[];
}

export interface IdentityCheck {
  name: string;
  ok: boolean;
  detail?: string;
  took_ms?: number;
  [k: string]: unknown;
}

/** What `admin.identity.check` answers with: the checks, and the group they were about. */
export interface IdentityCheckResult {
  checks: IdentityCheck[];
  ok: boolean;
  group: string | null;
  redirect_uri: string | null;
}

/**
 * The identity provider as the plane sees it: every sign-in setting with where its value
 * came from (a secret as `set`, never its value), the URLs the provider's registration
 * has to know about this plane, and how many people have arrived through it.
 */
export interface ProviderState {
  settings: PlatformSetting[];
  urls: {
    redirect: string | null;
    discovery: string | null;
    jwks: string | null;
    resource_metadata: string | null;
  };
  protocol: string;
  known_people: number;
  /** On a put or reset: what changed, a secret as `set`, plus `rotated` naming any secret given. */
  changes?: Record<string, unknown>;
}

export interface ProviderCheck {
  checks: IdentityCheck[];
  ok: boolean;
  candidate: Record<string, string>;
}

/** The SCIM connector as the card shows it. `token` is present once, on a rotate. */
export interface ScimConnector {
  base_url: string | null;
  token_set: boolean;
  deployed_token_set: boolean;
  status: "connected" | "quiet" | "never_pushed" | "no_token" | string;
  rotated_at: string | null;
  rotated_by: string | null;
  last_seen_at: string | null;
  last_seen_op: string | null;
  teams_from_groups: boolean;
  token?: string;
  changes?: Record<string, unknown>;
}

/** One MCP server, and the profiles whose channel's bundle carries it. */
export interface IntegrationServer {
  name: string;
  url: string;
  credential_mode: "person" | "client_credentials" | string | null;
  credential_ref: string | null;
  profiles: string[];
}

/**
 * What `admin.integrations.list` answers: servers more than one profile carries and those
 * one profile does, every host anything dials with whether the cluster's policy allows it
 * and where it was declared, and each trigger's notification target checked again.
 */
export interface Integrations {
  servers: IntegrationServer[];
  profile_servers: IntegrationServer[];
  egress: Array<{ host: string; from: string; allowed: boolean }>;
  notify: Array<{ team: string; trigger: string; url: string; refusal: string | null }>;
}

/**
 * A webhook notification channel (troupe #1346), as `admin.notification.channels.list`
 * answers it: never its URL beyond the host (at Slack, Teams and Rocket.Chat the URL is the
 * credential that posts) and never its key beyond the version.
 */
export interface NotificationChannel {
  name: string;
  scope: "organisation" | "team";
  team: string | null;
  host: string | null;
  /** False on a gitops plane until the URL, which no resource holds, is set here. */
  has_url: boolean;
  /** The preset it posts in, or null for a template of its own. */
  preset: string | null;
  template: string | null;
  /** Whether a person who chose nothing is told on it. */
  default_on: boolean;
  /** Whether agents may post their own text to it (`post_to_channel`), and sensitive sessions too. */
  accepts_content: boolean;
  accepts_sensitive: boolean;
  /** `gone` once its URL answered 404 or 410 to every attempt of a delivery; a new URL clears it. */
  state: "ok" | "gone";
  gone_reason: string | null;
  gone_at: string | null;
  key: { version: number | null; rotated_at: string | null; rotated_by: string | null };
  created_by: string | null;
  updated_at: string;
}

/** What `admin.notification.channels.list` answers. */
export interface NotificationChannels {
  channels: NotificationChannel[];
  presets: string[];
  placeholders: string[];
  /** On a gitops plane `NotificationChannel` resources hold them, but for the URL and the key. */
  managed_by_gitops: boolean;
}

/** What `admin.notification.channel.put` takes: making one needs `name` and `url`; changing one, the fields that move. */
export interface NotificationChannelChange {
  name: string;
  url?: string;
  preset?: string | null;
  template?: string | null;
  team?: string | null;
  default_on?: boolean;
  accepts_content?: boolean;
  accepts_sensitive?: boolean;
  /** Only when making one: a relay's own key, `whsec_` and base64. Left out, one is minted and answered once. */
  secret?: string;
}

/** What a put or a key rotation answers: the channel, and the key the plane minted, this once. */
export interface NotificationChannelPut {
  channel: NotificationChannel;
  created?: boolean;
  changes?: Record<string, { from: unknown; to: unknown }>;
  secret?: string;
}

/** What a test or a preview answers: the body, and whether the channel's URL took it. */
export interface NotificationChannelTest {
  preview: string | null;
  delivered: boolean;
  reason: string | null;
}

/** A preset a channel may name: the vendor format it follows, as of a date, and its template as text. */
export interface NotificationPreset {
  name: string;
  title: string;
  follows: string;
  as_of: string;
  documentation: string;
  template: string;
}

/** The plane's GitHub App as `admin.github.get` answers it: never the key, only whether one is set and which. */
export interface GitHubApp {
  configured: boolean;
  app_id: number | null;
  api_url: string;
  git_url: string | null;
  installations: Array<{ owner: string; installation_id: number }>;
  private_key: { set: boolean; type: string | null; fingerprint: string | null; transit_key: string; version: number | null };
  /** Where GitHub sends the App's events, and whether the secret it signs them with is set: its version, never it. */
  webhook?: { path: string; secret: { set: boolean; transit_key: string; version: number | null } };
  permissions: Record<string, string>;
  /** On a gitops plane, the generation of the `GitHubApp` resource its settings were read at. */
  resource_generation?: number | null;
  /**
   * On a gitops plane: the `GitHubApp` resource its App ID, API URL, installations and the
   * teams' repositories come from, and what the last pass made of it. Its key and webhook
   * secret are never a resource's, and are still set here.
   */
  gitops?: { resource: string; generation: number | null; source: string | null; problem: string | null; reasons: string[] } | null;
  updated_by: string | null;
  updated_at: string | null;
  /** On a put or a delete: the audit's diff, the key as its fingerprint. */
  changes?: AuditChanges;
}

/** What `admin.github.put` takes: only the keys sent change, `installations` whole, `private_key` the PEM. */
export interface GitHubAppChange {
  app_id?: number | null;
  api_url?: string | null;
  installations?: Array<{ owner: string; installation_id: number }>;
  private_key?: string;
  /** As typed into the App's webhook settings at GitHub; imported into OpenBao, never shown back. */
  webhook_secret?: string;
}

/** One version of the plane's signing key: its public half and fingerprint, and when transit made it. */
export interface SigningKeyVersion {
  algorithm: string;
  public_key: string;
  fingerprint: string;
  version: number;
  created_at: string | null;
}

/**
 * The key the plane signs what it tells people's machines with (#657), as `admin.signing.get`
 * answers it: the current version, and every version's, newest first. Never the key itself,
 * which transit holds and nothing exports.
 */
export interface SigningKey extends SigningKeyVersion {
  versions: SigningKeyVersion[];
  /** On a rotation: the audit's diff, fingerprints and versions. */
  changes?: AuditChanges;
}

/** A release kept in the plane's object store (#657): mirrored once its manifest is there, or a copy under way. */
export interface PlaneRelease {
  version: string;
  state: "mirrored" | "mirroring";
  /** How many of its files are in the store. */
  files: number;
}

/** What `admin.releases.list` answers: the releases kept here, where they are mirrored from, and where machines are told to get them. */
export interface PlaneReleases {
  releases: PlaneRelease[];
  /** Where a mirror copies releases from: GitHub's release downloads unless the deployment names another. */
  source: string;
  /** The `client_release_url` setting: where machines get releases; null for GitHub's. */
  release_url: string | null;
}

/** Whose memory document (#55): the organisation's, a team's, or a worker profile's. */
export type MemoryScope = "organisation" | "team" | "profile";

/** One version of a memory document as a listing shows it: its number, who saved it, when, and its size. */
export interface MemoryVersion {
  version: number;
  hash: string;
  bytes: number;
  changed_by: string;
  changed_at: string;
}

/** One document in `admin.memory.list`: whose it is, the version in force, and whether you may change it. */
export interface MemoryRow {
  scope: MemoryScope;
  name: string | null;
  subject: string;
  editable: boolean;
  current: MemoryVersion | null;
}

/** Every memory document an admin may read, and the limit in bytes each is held to. */
export interface MemoryListing {
  limit: number;
  organisation: MemoryRow;
  teams: MemoryRow[];
  profiles: MemoryRow[];
}

/** One line of a memory document's change: as it stays, goes or comes. */
export interface MemoryLine {
  op: "same" | "del" | "add";
  text: string;
}

/** One memory document as `admin.memory.get` answers it: a version's text, its change against the one before, and every version. */
export interface MemoryDocument {
  scope: MemoryScope;
  name: string | null;
  subject: string;
  limit: number;
  editable: boolean;
  /** The version shown; null for a document never saved. */
  version: number | null;
  text: string;
  shown: MemoryVersion | null;
  /** The version `diff` compares the one shown with: the one before it, or the one asked for. */
  against?: number | null;
  /** That version's text, for a side-by-side view. */
  against_text?: string | null;
  diff: MemoryLine[];
  versions: MemoryVersion[];
  /**
   * A profile's: the documents of the profiles it extends, which its sessions read before
   * its own, the one that extends nothing first. Absent from a plane from before them.
   */
  inherited?: MemoryInherited[];
  /** The running sessions it reaches that have had a turn, and which of them are behind. Absent from a plane from before it. */
  readers?: MemoryReaders;
  /** The version shown line by line with who wrote each line (blame, not history). Absent from a plane from before it. */
  lines?: MemoryBlameLine[];
  /** The version shown as its `## Topic` sections, each with who last changed it and how many sessions used it. Absent from a plane from before them. */
  entries?: MemoryEntry[];
}

/** One line of a memory document with who wrote it: the version it came in, who saved that, and an agent's entry's session and agent. */
export interface MemoryBlameLine {
  text: string;
  version: number;
  by?: string | null;
  at?: string | null;
  session?: string;
  agent?: string;
}

/** Which version of one document the running sessions it reaches read at their last turn. */
export interface MemoryReaders {
  /** The version in force. */
  version: number;
  /** How many of `sessions` are behind it. */
  behind: number;
  sessions: MemoryReader[];
}

/** One running session, and the version of the document its last turn ran under. */
export interface MemoryReader {
  session_id: string;
  /** `pod`: told at once by a nudge; `machine`: its daemon asks at its next poll. */
  where: "pod" | "machine";
  owner: string | null;
  /** The owner's name, from the identity record; absent where it has none, and from a plane before it. */
  owner_name?: string;
  profile: string | null;
  team: string | null;
  /** The version its last turn read; 0 for none. */
  version: number;
  turn_at: string | null;
  /** A pod's session activated with the documents in force and no turn yet: `turn_at` is null. */
  activated?: boolean;
  behind: boolean;
}

/** What a nudge did: told a pod's session, or why a machine's session is not told. */
export interface MemoryNudged {
  session_id: string;
  where: "pod" | "machine";
  told: boolean;
  reason?: string;
}

/** A document a profile has from a profile it extends: that profile, and the version in force. */
export interface MemoryInherited extends MemoryVersion {
  profile: string;
  text: string;
}

/** What saving a text would do, written nowhere. */
export interface MemoryPreview {
  subject: string;
  /** The version in force, which the save replaces; null for none. */
  version: number | null;
  bytes: number;
  limit: number;
  unchanged: boolean;
  diff: MemoryLine[];
  effect: string;
  /** The running sessions that read it now, as `admin.memory.get` has them. */
  readers?: MemoryReaders;
}

/** A save: the version now in force, and the audit's diff. */
export interface MemorySaved {
  document: MemoryVersion | null;
  changes: AuditChanges;
}

/** `admin.memory.proposals`: what waits for you to accept or decline, and whether proposals are taken now. */
export interface MemoryProposals {
  enabled: boolean;
  proposals: MemoryProposal[];
}

/** One delivery the App's webhook took: GitHub's id, what it was, and what the plane did with it. Never its body. */
export interface GitHubDelivery {
  id: string;
  event: string;
  action: string | null;
  received_at: string;
  outcome: Record<string, unknown> | null;
}

/**
 * What `admin.github.check` answers: four named checks, and GitHub's name for the App once it
 * answered. Asked about a repository, a fifth (`Repository`), and what an installation token
 * minted there could do: GitHub's own list of its permissions, the token revoked at once and
 * never in the answer. `null` where none was minted.
 */
export interface GitHubCheck {
  ok: boolean;
  checks: IdentityCheck[];
  app: { slug: string | null; name: string | null } | null;
  repository?: GitHubRepositoryTest | null;
}

/** An installation token minted for one repository by `admin.github.check`, and revoked. */
export interface GitHubRepositoryTest {
  /** `owner/name`. */
  name: string;
  installation_id: number;
  /** What the token could do there, as GitHub granted it: `contents: write`, and so on. */
  permissions: Record<string, string>;
  revoked: boolean;
}

/** A person in a set that looks like one held twice, with where the row came from. */
export interface LookalikePerson {
  id?: string;
  subject: string;
  external_id: string | null;
  user_name: string | null;
  email: string | null;
  display_name: string | null;
  origin: "sign-in" | "scim" | string;
  [k: string]: unknown;
}

/**
 * What `admin.identity.duplicates` answers: people and groups that look like one held
 * twice, each set with what they share (`by`) and the mismatch it most likely comes from.
 * Nothing is merged on this; a set may carry more the plane says about it.
 */
export interface IdentityDuplicates {
  /** A set `by: "external_id"` is a refused adoption: `subject` is the value, `row` the id of the row SCIM gave it. */
  people: Array<{ by: string; people: LookalikePerson[]; likely: string; subject?: string; row?: string; [k: string]: unknown }>;
  groups: Array<{ by: string; groups: Array<{ external_id: string; display_name: string | null }>; likely: string; [k: string]: unknown }>;
}

/** What `admin.identity.adopt` answers: the pair settled, and the row folded into SCIM's, if any. */
export interface IdentityAdopted {
  subject: string;
  row: string;
  row_subject: string | null;
  folded: { id: string; subject: string } | null;
  kms_names_left: string[];
  via: string;
}

/** What a substrate gives a profile's workers, and what it does not, by name. */
export interface Provisioner {
  name: string;
  guarantees: string[];
  missing: string[];
  /** A missing guarantee to what stands in for it. */
  instead: Record<string, string>;
}

/** A machine registered to a profile. `secret` and `ca` are in the answer to register and rotate, once. */
export interface Host {
  name: string;
  profile: string;
  address: string | null;
  enabled: boolean;
  registered_at: string | null;
  last_enrolled_at: string | null;
  /** `enrolled`, `never_seen` (nobody has installed it yet) or `disabled`. */
  state: "enrolled" | "never_seen" | "disabled" | string;
  secret?: string;
  /** The PEM of the CA the machine pins for the control port. */
  ca?: string;
}

/** An artifact as `admin.artifacts.list` answers it: who published it where, and its size, never what it holds. */
export interface AdminArtifact {
  id: string;
  title: string;
  kind: "html" | "markdown" | "file";
  /** `organisation` while every signed-in person reads it, else `private`. */
  visibility: string;
  /** The teams that read it, by name. Absent from a plane from before the set. */
  teams?: string[];
  owner: { subject: string; display_name?: string | null } | null;
  /** The team that owns it, every member its owner; null for a person's. */
  owner_team?: string | null;
  team: string | null;
  origin: { session_id?: string | null; profile?: string | null; agent?: string | null; where?: string | null };
  version: number;
  /** The version in force, and every version, which is what counts against its team's quota. */
  bytes: number;
  total_bytes: number;
  created_at: string;
  published_at: string;
  /** When the retention period for artifacts nobody opens removes it; null or absent while none is set. */
  goes_at?: string | null;
  may_take_down: boolean;
}

/**
 * An artifact's page as `admin.artifact.get` answers the administrator who may take it down:
 * what its owner's page has, with its links, who it is shared with and its comments, a
 * person's private one too. Never what a file holds. Each answer is a row in the audit.
 */
export interface AdminArtifactPage extends ArtifactDetail {
  /** Its comments, oldest first. */
  thread: ArtifactComment[];
  /** Whether you may open it on the artifacts host as anybody may: false for another person's private one. */
  may_open: boolean;
}

/** One person who keeps a memory document of their own, as `admin.memory.people` lists them: never its text. */
export interface PersonMemoryRow {
  subject: string;
  name: string | null;
  /** Where the audit says it is: `user/<subject>`. */
  document: string;
  current: MemoryVersion;
}

/** `admin.memory.people`: everybody who keeps memory of their own, and the limit a document is held to. */
export interface MemoryPeople {
  limit: number;
  people: PersonMemoryRow[];
}

/** A person's own memory document as `admin.memory.person` answers a platform admin: read only, and each read audited. */
export interface PersonMemory extends Omit<MemoryDocument, "scope" | "inherited" | "readers"> {
  scope: "person";
  person: { subject: string; name: string | null };
}

/** What draining a pod did: how many sessions it held and moved, and what it cancelled. */
export interface PodDrained {
  pod: string;
  worker_id: string;
  sessions: number;
  drained: number | null;
  cancelled: unknown[];
  took_ms?: number | null;
  unreachable?: boolean;
}

/** One file a repository would hold: its path, its YAML, and anything to decide first. */
export interface Manifest {
  name: string;
  path: string;
  notes: string[];
  yaml: string;
}

/** What `admin.profiles.export` answers: every profile, the cluster policy and every trigger as a repository would hold them. */
export interface ProfilesExport {
  profiles: Manifest[];
  policy: Manifest | null;
  triggers: Manifest[];
  /** The GitHub App and the teams' repositories, as a `GitHubApp`; never its key. Absent from an older plane. */
  github?: Manifest[];
  /** Each webhook notification channel as a `NotificationChannel`; never its URL or key. Absent from an older plane. */
  notification_channels?: Manifest[];
  /** What no profile's manifest holds, because the plane or the cluster writes it. */
  left_out: string[];
}

/**
 * What `admin.connections.list` answers: each person-mode server with who has connected
 * a credential to it (whether, never what), and whose identity each session carries.
 */
export interface Connections {
  servers: Array<{
    name: string;
    slot: string | null;
    profiles: string[];
    /** `value`, and the team triggers that name it; absent from a plane before them. */
    kind?: "value" | (string & {});
    triggers?: { count: number; names: string[] };
    people: Array<{ subject: string; display_name: string | null; connected: boolean; updated_at?: string | null }>;
  }>;
  /** Each with its owner, whose identity its calls go out as, and their name where the identity record has one. */
  sessions: Array<{ id: string; profile: string; team: string; owner: string; owner_name?: string; state: string }>;
  credentials_readable: false;
}

/** One ceiling over a person's spending, as `admin.budget.explain` lists them, narrowest first. */
export interface Ceiling {
  scope: "person" | "profile" | "team" | "platform" | string;
  /** On a profile's: the profile, and the one whose budget is in effect on it (itself or one it extends). */
  profile?: string;
  set_by?: string | null;
  budget_micros: number | null;
  budget_period: string | null;
  spent_micros: number;
  reserved_micros: number;
  remaining_micros: number | "unlimited";
  /** On the platform's: whether the deployment's cap or the platform's bound. */
  bound_by?: string | null;
  [k: string]: unknown;
}

/** A provider type a profile's `llm.provider` may name, as the protocol's one list has it. */
export interface ProviderTypeChoice {
  name: string;
  label: string;
  summary: string;
  url: "own" | "server" | "required" | "none" | string;
  default_url: string | null;
  url_example: string | null;
  key: "required" | "none" | string;
  key_var: string | null;
}

/** What `admin.profile.choices` answers: the provider types and the size classes a profile may be. */
export interface ProfileChoices {
  provider_types: ProviderTypeChoice[];
  size_classes: Array<{ name: string; sessions_per_worker: number; summary: string }>;
  /**
   * The models the plane knows the provider by, each once with the first reason it knows it
   * (the profile's own model, the organisation's for people's machines, one its sessions ran
   * on, one its bundle names), sorted by name. Absent from a plane before it.
   */
  models?: Array<{ name: string; why: string }>;
}

/** One agent of a profile's bundle in effect, as `admin.profile.agents` answers it. */
export interface ProfileAgent {
  name: string;
  /** `function`: one the harness runs for a job of its own, which no session runs as its agent. */
  mode: "primary" | "subagent" | "function";
  description: string | null;
  model: string | null;
  /** The subagents it may delegate to; null where it cannot delegate. */
  delegate: string[] | null;
  max_turns: number | null;
  /** Its own frontmatter's `skills:`. */
  skills: string[] | "all" | null;
  /**
   * The bundle's skills it may load: those its `skills:` opens and those whose `agents` names
   * it or says all, before a team's grant narrows them. Empty: no `skill` tool on the pods.
   * Absent from a plane before it.
   */
  loads?: string[];
  permissions: Record<string, "auto" | "ask" | "deny">;
  /** The profile whose channel gave it; null for a built-in. */
  from: string | null;
  /** The channel it was published on, where the builder changes it; null for a built-in. */
  channel: string | null;
  /** A built-in primary the profile offers because its bundle has none of that name. */
  builtin: boolean;
  /** The Markdown-with-frontmatter text. */
  definition: string;
  /** Every team granted the profile, and whether its grant lets it run this agent. */
  teams: Array<{ team: string; may: boolean }>;
  /** Whether the profile's `spec.agents` rule lets it exist there; one it excludes is in no agent's `delegate`. */
  offered: boolean;
}

/** One step of a test call of a profile's MCP tool, as the pod that made it says it. */
export interface McpCallStep {
  name: "credential" | "connection" | "discovery" | "call";
  started_at: string;
  duration_ms: number;
  outcome: "ok" | "failed" | "skipped";
  /** What the step found: `error` where it failed, `reason` where it was skipped, `requests` (each request's status and headers, the credential's left out) where it reached the server. */
  detail: Record<string, unknown>;
}

/** A tool as discovery lists it. */
export interface McpCallTool {
  name: string;
  title: string | null;
  summary: string | null;
  read_only: boolean;
  /** Whether the bundle's tools list lets a session be offered it. */
  allowed: boolean;
  /** Its arguments, as JSON Schema: what the argument form is built from. */
  input_schema: Record<string, unknown>;
}

/**
 * What `admin.mcp.call` answers: the steps a pod of the profile took, as the profile, and the
 * tool's raw result. `outcome` `confirm` is a tool the server does not mark read-only, called
 * once `confirm` names it; `person` a server called as a person, explained; `no_pod` a profile
 * with no pod up; `not_called` a pod that did not answer, with `reason`. Kept nowhere.
 */
export interface McpCall {
  profile: string;
  server: string;
  tool: string | null;
  mode: "profile" | "client_credentials" | "person";
  url: string;
  outcome: "ok" | "failed" | "confirm" | "person" | "no_pod" | "not_called";
  pod: string | null;
  steps: McpCallStep[];
  stopped_at: string | null;
  result?: unknown;
  confirm?: string | null;
  reason?: string;
}

/** One of the seven layers that decided a tool's verdict. */
export interface AccessLayer {
  /** 1 to 7, in the order the trace shows them. */
  n: number;
  layer: "toolkit_server" | "toolkit_tools" | "reach" | "identity" | "agent" | "rules" | "sensitive";
  mark: "ok" | "ask" | "no" | "na";
  /** What the layer says, in words. */
  value: string;
  /** What it was read from: `toolkit v3`, `profile dev`, `agent build`, `team eng`, `session`, `cluster policy`, `harness`. */
  source: string;
}

/** One tool's row: the verdict, who decided it, and the seven layers. */
export interface AccessTool {
  /** The MCP server's name, or `built_in` for the harness's own tools. */
  server: string;
  tool: string;
  verdict: "allowed" | "ask" | "refused";
  /** The deciding layer in words, e.g. `every layer allows`, `profile rule: ask mcp(tracker.get)`, `the toolkit's tool list leaves it out`; suffixed `; marks the session sensitive` or `; refused once sensitive` where that holds. */
  decided_by: string;
  layers: AccessLayer[];
}

/** A server the toolkit carries, as the session's reading sees it. */
export interface AccessServer {
  server: string;
  host: string | null;
  credential: "profile" | "person" | "client_credentials";
  /** Whether the team's grant leaves it to this session. */
  offered: boolean;
  /** `grant` where not offered, else null. */
  why: string | null;
  /** The toolkit's list, or `all` where it lists none by name. */
  tools: string[] | "all";
  /** False for a server whose tools the plane cannot enumerate (`admin.mcp.call` without a tool lists them). */
  listed: boolean;
}

/** What the answer was composed from. */
export interface AccessRead {
  /** The toolkit read: null where the channel has nothing published. `at` is the turn's time for `last_turn`, null for `now`. */
  toolkit: { channel: string; version: number; hash: string; at: string | null } | null;
  profile: { name: string; generation: number | null; updated_at: string | null };
  /** When the plane read it. */
  at: string;
}

/** What `admin.session.access` answers. */
export interface SessionAccess {
  session_id: string;
  /** The agent the session runs as; the profile's default where the row names none. */
  agent: string | null;
  /** The reading given: `now` also where `last_turn` was asked and the row records no turn (then `reason` says why). */
  as_of: "last_turn" | "now";
  reason: string | null;
  read: AccessRead;
  sensitive: {
    now: boolean;
    since: string | null;
    by: string | null;
    how: string | null;
    /** The tools refused once the session turns sensitive, `server.tool` or a built-in's name. */
    refused_once: string[];
  };
  summary: { servers: number; allowed: number; ask: number; refused: number };
  servers: AccessServer[];
  tools: AccessTool[];
  /** No person's own rules apply on a pod; the layer-6 value says so in words too. */
  own_rules: "none_on_platform";
}

/** One session's row in an access check: the verdicts in the order of the answer's `tools`. */
export interface AccessCheckRow {
  session_id: string;
  title: string | null;
  owner: string;
  /** The owner's name where the plane has one that is not the subject again. */
  owner_name?: string | null;
  profile: string;
  agent: string | null;
  as_of: "last_turn" | "now";
  reason: string | null;
  /** The toolkit the row was judged on, and where it stands against the channel's current; null where nothing is published. */
  toolkit: { version: number; hash: string; standing: "current" | "behind" | "unknown" } | null;
  sensitive: boolean;
  verdicts: Array<"allowed" | "ask" | "refused">;
}

export interface AccessException {
  kind: "behind" | "sensitive" | "differs";
  text: string;
  session_ids: string[];
}

/** What `admin.access.check` answers. */
export interface AccessCheck {
  server: string;
  as_of: "last_turn" | "now";
  /** The columns: the server's tools as the sessions' toolkits list them (or a rule or agent names), the harness's own for `built_in`. */
  tools: string[];
  /** False where some session's toolkit lists the server's tools as `all`. */
  tools_listed: boolean;
  /** One sentence over the matrix. */
  answer: string;
  exceptions: AccessException[];
  sessions: AccessCheckRow[];
  /** Sessions the plane could not compose for (private, or a profile it has no record of), with why. */
  unread: Array<{ session_id: string; reason: string }>;
  read: {
    at: string;
    profiles: Array<{
      name: string;
      generation: number | null;
      updated_at: string | null;
      channel: string | null;
      current_version: number | null;
      current_hash: string | null;
    }>;
  };
}

export interface AccessCheckFilter {
  team?: string;
  profile?: string;
  /** By subject. */
  owner?: string;
  session_ids?: string[];
  /** `active_asleep` (the default: active and dormant) or `all` (every state but erased). */
  state?: "active_asleep" | "all";
  limit?: number;
}


/** What `admin.profile.agents` answers. */
export interface ProfileAgents {
  profile: string;
  /** The channel the profile follows in effect, where its own agents are published; null where it follows none. */
  channel: string | null;
  agents: ProfileAgent[];
  /** Every agent Troupe ships, to copy from. */
  builtins: Array<{ name: string; mode: "primary" | "subagent"; description: string | null; definition: string }>;
  teams: string[];
  /** The profile's `spec.agents` in effect, composed through what it extends; null where it says nothing. */
  rule?: { allow: string[] | null; deny: string[] } | null;
  /** Names the rule speaks of that are no agent the profile has today. */
  unmatched?: string[];
  /** The skills its bundle in effect carries, by name; each agent's `loads` is those it may load. Absent from a plane before it. */
  skills?: string[];
}

export interface AdminFilter {
  limit?: number;
  team?: string;
  profile?: string;
  trigger?: string;
  /** Sessions in one state: `active`, `dormant` or `read_only`. */
  state?: string;
  /** Sessions recorded as running as one agent (troupe #1267). */
  agent?: string;
  /** Sessions an unattended run left for a person to look at. */
  needs_review?: boolean;
  /** Audit rows by one actor, of one kind (`team`, `setting`), or about one thing. */
  actor?: string;
  kind?: string;
  subject_id?: string;
  [k: string]: unknown;
}

type Rpc = <T>(method: string, params?: unknown) => Promise<T>;

/**
 * One method per line, against whatever speaks the plane's `/rpc`.
 *
 * Takes the call function rather than an `AuthSession`, so the same class covers a
 * signed-in app, a test with a stub, and a script holding a service token.
 */
export class AdminApi {
  constructor(private readonly rpc: Rpc) {}

  overview(): Promise<FleetOverview> {
    return this.rpc<FleetOverview>("admin.overview", {});
  }

  /** A reading of a month's spend by the plane's own model: every team's, or one's; this month or the last. */
  assistantUsage(opts: { team?: string; period?: "this_month" | "last_month" } = {}): Promise<AssistantUsage> {
    return this.rpc<AssistantUsage>("admin.assistant.usage", { ...(opts.team ? { team: opts.team } : {}), ...(opts.period ? { period: opts.period } : {}) });
  }

  profiles(): Promise<AdminProfile[]> {
    return this.rpc<AdminProfile[]>("admin.profiles.list", {});
  }

  /**
   * One profile in full: its spec, what policy makes of it, its bundle. A platform admin's.
   * With `effective`, also the profile in effect through what it extends, field by field.
   */
  profile(name: string, options: { effective?: boolean } = {}): Promise<ProfileDetail> {
    return this.rpc<ProfileDetail>("admin.profile.get", options.effective ? { name, effective: true } : { name });
  }

  /** Create or update one. The whole profile: the plane keeps nothing that is not sent. */
  putProfile(profile: ProfileWrite): Promise<ProfilePut> {
    return this.rpc<ProfilePut>("admin.profile.put", { profile });
  }

  /** What policy makes of a profile and what would change, writing nothing. */
  previewProfile(profile: ProfileWrite): Promise<ProfilePreview> {
    return this.rpc<ProfilePreview>("admin.profile.preview", { profile });
  }

  /** Remove one. Its sessions turn read-only and its grants go. Destructive: confirmed by its name. */
  deleteProfile(name: string): Promise<{ profile: string; deleted: boolean; provisioning: unknown }> {
    return this.rpc("admin.profile.delete", { name });
  }

  /** Whether the cluster's egress policy lets a pod reach an MCP server at this URL. */
  mcpCheck(url: string): Promise<{ host: string; allowed: boolean }> {
    return this.rpc("admin.mcp.check", { url });
  }

  /**
   * Call one of a profile's MCP tools as the profile, from a pod of it, and say each step.
   * Without `tool` it stops after discovery, which lists the tools. A platform admin's.
   */
  mcpCall(params: { profile: string; server: string; tool?: string; arguments?: Record<string, unknown>; confirm?: string }): Promise<McpCall> {
    return this.rpc<McpCall>("admin.mcp.call", { ...params });
  }

  /**
   * Which tools one session can reach, each with a verdict and the seven layers that decided
   * it; `as_of` is `last_turn` (the default) or `now`. Both roles; a team admin for their
   * teams' sessions. Nothing of the session's content.
   */
  sessionAccess(params: { session_id: string; as_of?: "last_turn" | "now" }): Promise<SessionAccess> {
    return this.rpc<SessionAccess>("admin.session.access", { ...params });
  }

  /**
   * Many sessions against one server (`built_in` for the harness's own tools): the matrix
   * with the exceptions first. Pod sessions only.
   */
  accessCheck(params: { filter?: AccessCheckFilter; server: string; as_of?: "last_turn" | "now" }): Promise<AccessCheck> {
    return this.rpc<AccessCheck>("admin.access.check", { filter: params.filter ?? {}, server: params.server, as_of: params.as_of });
  }

  /**
   * The provider types and size classes a profile may be: what its editor offers. With a
   * profile, `models` are the ones the plane knows that profile's provider by, for an agent's
   * model to be picked from.
   */
  profileChoices(profile?: string): Promise<ProfileChoices> {
    return this.rpc<ProfileChoices>("admin.profile.choices", profile ? { profile } : {});
  }

  /**
   * A profile's agents, from the bundle it has in effect: each with the channel it was
   * published on, its definition and which of the profile's teams may run it; and the agents
   * Troupe ships, to copy from. A platform admin's.
   */
  profileAgents(name: string): Promise<ProfileAgents> {
    return this.rpc<ProfileAgents>("admin.profile.agents", { name });
  }

  /**
   * How a profile's pods were used from `from` to `to` (ISO 8601), from the plane's record
   * of a row a minute. A team admin reads the profiles their teams are granted.
   */
  fleetHistory(profile: string, from: string, to: string): Promise<FleetHistory> {
    return this.rpc<FleetHistory>("admin.fleet.history", { profile, from, to });
  }

  /** Every profile, the cluster policy and every trigger as a repository would hold them. A platform admin's. */
  exportProfiles(): Promise<ProfilesExport> {
    return this.rpc<ProfilesExport>("admin.profiles.export", {});
  }

  /** Drain a pod: no new sessions, and what it holds moves. Destructive: confirmed by its worker id. */
  drainPod(workerId: string): Promise<PodDrained> {
    return this.rpc<PodDrained>("admin.pod.drain", { worker_id: workerId });
  }

  /** Published artifacts for the administrators' table: every one for a platform admin, a team admin's teams' own. */
  artifacts(): Promise<AdminArtifact[]> {
    return this.rpc<AdminArtifact[]>("admin.artifacts.list", {});
  }

  /** One artifact's page for the administrator who may take it down, a private one too; audited as a read. */
  artifactPage(id: string): Promise<AdminArtifactPage> {
    return this.rpc<AdminArtifactPage>("admin.artifact.get", { id });
  }

  /** Take an artifact down: every version and byte. Destructive: confirmed by its id. */
  takeDownArtifact(id: string): Promise<{ deleted: boolean; id: string }> {
    return this.rpc<{ deleted: boolean; id: string }>("admin.artifact.takedown", { id });
  }

  /** What each substrate guarantees, and what it does not. */
  provisioners(): Promise<Provisioner[]> {
    return this.rpc<Provisioner[]>("admin.provisioners.list", {});
  }

  /** The machines registered to a profile. A platform admin's. */
  hosts(profile: string): Promise<Host[]> {
    return this.rpc<Host[]>("admin.hosts.list", { profile });
  }

  /** Register a machine. The answer carries its secret and the CA, once. */
  registerHost(profile: string, host: { name: string; address?: string }): Promise<Host> {
    return this.rpc<Host>("admin.host.register", { profile, host });
  }

  /** A new secret for a machine, the old one refused at once. The answer carries it and the CA, once. */
  rotateHost(profile: string, name: string): Promise<Host> {
    return this.rpc<Host>("admin.host.rotate", { profile, name });
  }

  /** Stop a machine enrolling, or let it again. */
  setHostEnabled(profile: string, name: string, enabled: boolean): Promise<Host> {
    return this.rpc<Host>("admin.host.enabled", { profile, name, enabled });
  }

  /** Every MCP server, every host anything dials against the policy, and every notification target. */
  integrations(): Promise<Integrations> {
    return this.rpc<Integrations>("admin.integrations.list", {});
  }

  /** The webhook notification channels the caller administers. */
  notificationChannels(): Promise<NotificationChannels> {
    return this.rpc<NotificationChannels>("admin.notification.channels.list", {});
  }

  /** Make a webhook notification channel, its key answered once, or change one. */
  putNotificationChannel(channel: NotificationChannelChange): Promise<NotificationChannelPut> {
    return this.rpc<NotificationChannelPut>("admin.notification.channel.put", { channel });
  }

  /** Remove a webhook notification channel, everybody's choices for it and its key. */
  deleteNotificationChannel(name: string): Promise<{ name: string; deleted: boolean }> {
    return this.rpc<{ name: string; deleted: boolean }>("admin.notification.channel.delete", { name });
  }

  /** Post the sample event to a channel once, now, signed: the body, and whether it was taken. */
  testNotificationChannel(name: string): Promise<NotificationChannelTest> {
    return this.rpc<NotificationChannelTest>("admin.notification.channel.test", { name });
  }

  /** A preset or a template filled with the sample event, sent nowhere: how a template is seen before it is saved. */
  previewNotificationTemplate(shape: { preset: string } | { template: string }): Promise<NotificationChannelTest> {
    return this.rpc<NotificationChannelTest>("admin.notification.channel.test", shape);
  }

  /** A new signing key for a channel: minted and answered once, or the one pasted. */
  rotateNotificationChannelKey(name: string, secret?: string): Promise<NotificationChannelPut> {
    return this.rpc<NotificationChannelPut>("admin.notification.channel.key.rotate", secret ? { name, secret } : { name });
  }

  /** The presets a channel may name, each with its template to copy. */
  notificationPresets(): Promise<{ presets: NotificationPreset[]; placeholders: string[] }> {
    return this.rpc<{ presets: NotificationPreset[]; placeholders: string[] }>("admin.notification.channel.presets", {});
  }

  /** The plane's GitHub App. Never the key. */
  github(): Promise<GitHubApp> {
    return this.rpc<GitHubApp>("admin.github.get", {});
  }

  /** Change the App: only the keys sent. A platform admin's; refused with `data.field` and `data.reason`. */
  putGithub(app: GitHubAppChange): Promise<GitHubApp> {
    return this.rpc<GitHubApp>("admin.github.put", { app });
  }

  /**
   * Ask GitHub whether the App works, writing nothing. With a repository (`owner/name`), also
   * what an installation token there can do: one is minted and revoked, and never answered.
   */
  checkGithub(repository?: string): Promise<GitHubCheck> {
    return this.rpc<GitHubCheck>("admin.github.check", repository ? { repository } : {});
  }

  /** The deliveries the App's webhook took, newest first. A platform admin's. */
  githubDeliveries(limit?: number): Promise<GitHubDelivery[]> {
    return this.rpc<GitHubDelivery[]>("admin.github.deliveries", limit ? { limit } : {});
  }

  /** Forget the App. Destructive: confirmed by its App ID. */
  deleteGithub(appId: number): Promise<GitHubApp> {
    return this.rpc<GitHubApp>("admin.github.delete", { app_id: appId });
  }

  /** The plane's signing key, made on first use. */
  signing(): Promise<SigningKey> {
    return this.rpc<SigningKey>("admin.signing.get", {});
  }

  /** A new version of the signing key. Destructive for every machine that pinned it: confirmed by the current key's fingerprint. */
  rotateSigning(fingerprint: string): Promise<SigningKey> {
    return this.rpc<SigningKey>("admin.signing.rotate", { fingerprint });
  }

  /** The releases kept in the plane's object store, for machines that update from the plane. */
  releases(): Promise<PlaneReleases> {
    return this.rpc<PlaneReleases>("admin.releases.list", {});
  }

  /** Copy a release into the plane's object store, once its manifest checks against the release keys. */
  mirrorRelease(version: string): Promise<{ version: string; state: "mirroring"; files: number }> {
    return this.rpc<{ version: string; state: "mirroring"; files: number }>("admin.releases.mirror", { version });
  }

  /** Platform news: every message written for the organisation, with its state and how many put it away. */
  news(): Promise<NewsListing> {
    return this.rpc<NewsListing>("admin.news.list", {});
  }

  /** Write a message for everybody, or change one: with an `id`, only the fields sent change. */
  putNews(attrs: NewsFields, id?: string): Promise<{ news: NewsRow; created: boolean; changes: Record<string, unknown> }> {
    return this.rpc<{ news: NewsRow; created: boolean; changes: Record<string, unknown> }>("admin.news.put", { ...(id ? { id } : {}), attrs });
  }

  /** Retire a message now: nobody is shown it from here on. */
  retireNews(id: string): Promise<{ news: NewsRow; changes: Record<string, unknown> }> {
    return this.rpc<{ news: NewsRow; changes: Record<string, unknown> }>("admin.news.retire", { id });
  }

  /** The feedback people sent: a team admin their teams', a platform admin every row, new first. */
  feedback(filters: FeedbackFilters = {}): Promise<FeedbackListing> {
    return this.rpc<FeedbackListing>("admin.feedback.list", { ...filters });
  }

  /** One row of feedback. */
  feedbackRow(id: string): Promise<{ feedback: FeedbackRow }> {
    return this.rpc<{ feedback: FeedbackRow }>("admin.feedback.get", { id });
  }

  /** Mark a row read or closed; closing it tells the person who sent it. */
  markFeedback(id: string, state: "read" | "closed"): Promise<{ feedback: FeedbackRow; changes: Record<string, unknown> }> {
    return this.rpc<{ feedback: FeedbackRow; changes: Record<string, unknown> }>("admin.feedback.mark", { id, state });
  }

  /** A row raised: the issue you opened yourself, by its address. The person is told, with it. */
  feedbackRaised(id: string, issueUrl: string): Promise<{ feedback: FeedbackRow; changes: Record<string, unknown> }> {
    return this.rpc<{ feedback: FeedbackRow; changes: Record<string, unknown> }>("admin.feedback.raised", { id, issue_url: issueUrl });
  }

  /** Every memory document you may read: the organisation's, your teams', and for a platform admin each profile's. */
  memoryList(): Promise<MemoryListing> {
    return this.rpc<MemoryListing>("admin.memory.list", {});
  }

  /** Everybody who keeps memory of their own, for a platform admin: who, the version in force and its size, never its text. */
  memoryPeople(): Promise<MemoryPeople> {
    return this.rpc<MemoryPeople>("admin.memory.people", {});
  }

  /** One person's own memory, read only, for a platform admin: every read is a row in the audit. */
  memoryPerson(person: string, version?: number, against?: number): Promise<PersonMemory> {
    return this.rpc<PersonMemory>("admin.memory.person", { person, ...(version ? { version } : {}), ...(against ? { against } : {}) });
  }

  /** One memory document: a version (the one in force where none is named), its change against the one before, and every version. */
  memoryGet(scope: MemoryScope, name: string | null, version?: number, against?: number): Promise<MemoryDocument> {
    return this.rpc<MemoryDocument>("admin.memory.get", { scope, name, ...(version ? { version } : {}), ...(against ? { against } : {}) });
  }

  /** Roll back to version `to`: its text saved as the next version over `version`, the one in force. */
  memoryRollback(scope: MemoryScope, name: string | null, to: number, version: number): Promise<MemorySaved> {
    return this.rpc<MemorySaved>("admin.memory.rollback", { scope, name, to, version });
  }

  /** Tell one running session the document reaches what it reads now, again. */
  memoryNudge(scope: MemoryScope, name: string | null, sessionId: string): Promise<MemoryNudged> {
    return this.rpc<MemoryNudged>("admin.memory.nudge", { scope, name, session_id: sessionId });
  }

  /** What saving a text as the document would do, written nowhere. */
  memoryPreview(scope: MemoryScope, name: string | null, text: string): Promise<MemoryPreview> {
    return this.rpc<MemoryPreview>("admin.memory.preview", { scope, name, text });
  }

  /** Save the next version over `version`, the one edited (0 for none); a save by somebody else since is a conflict. */
  memoryPut(scope: MemoryScope, name: string | null, text: string, version: number): Promise<MemorySaved> {
    return this.rpc<MemorySaved>("admin.memory.put", { scope, name, text, version });
  }

  /** What agents proposed for a team's or the organisation's memory and waits for you, oldest first; and whether the plane takes proposals now. */
  memoryProposals(): Promise<MemoryProposals> {
    return this.rpc<MemoryProposals>("admin.memory.proposals", {});
  }

  /** Accept a proposal: its entry written into its level's memory, with the session and agent it came from as who wrote it. */
  memoryAccept(id: string): Promise<MemoryProposal> {
    return this.rpc<MemoryProposal>("admin.memory.accept", { id });
  }

  /** Decline a proposal with a sentence its session is told; nothing is written. */
  memoryDecline(id: string, reason: string): Promise<MemoryProposal> {
    return this.rpc<MemoryProposal>("admin.memory.decline", { id, reason });
  }

  teams(): Promise<AdminTeam[]> {
    return this.rpc<AdminTeam[]>("admin.teams.list", {});
  }

  updateTeam(name: string, changes: Record<string, unknown>): Promise<TeamUpdated> {
    return this.rpc<TeamUpdated>("admin.team.update", { name, attrs: changes });
  }

  /** Set or clear a person's own monthly ceiling, across every team they are in. `null` or 0 clears it. A platform admin's. */
  personBudget(subject: string, budgetMicros: number | null): Promise<{ subject: string; budget_micros: number | null; changes: AuditChanges }> {
    return this.rpc("admin.person.budget", { subject, budget_micros: budgetMicros });
  }

  /** Every ceiling over a person's spending, narrowest first, and which binds. A platform admin's. */
  budgetExplain(subject: string, team?: string, profile?: string): Promise<Ceiling[]> {
    return this.rpc<Ceiling[]>("admin.budget.explain", { subject, ...(team ? { team } : {}), ...(profile ? { profile } : {}) });
  }

  /** Every group the identity provider has told the plane about: what a team links to. */
  groups(): Promise<AdminGroup[]> {
    return this.rpc("admin.groups.list", {});
  }

  /** People and groups that look like one held twice, and what most likely makes them so. A platform admin's. */
  identityDuplicates(): Promise<IdentityDuplicates> {
    return this.rpc<IdentityDuplicates>("admin.identity.duplicates", {});
  }

  /**
   * Settle a refused adoption: SCIM's `row` is the person under `subject`. A row a sign-in
   * made under the subject is folded into it; with none, the next push or sign-in adopts it.
   * A platform admin's. Destructive: confirmed in the dialog by typing the subject.
   */
  adoptIdentity(row: string, subject: string): Promise<IdentityAdopted> {
    return this.rpc<IdentityAdopted>("admin.identity.adopt", { row, subject });
  }

  /** Make a group a team. A platform admin's; `attrs.name` is the team's name, made from the group's where absent. */
  enableTeam(group: string, attrs: Record<string, unknown> = {}): Promise<AdminTeam> {
    return this.rpc<AdminTeam>("admin.team.enable", { group, attrs });
  }

  /** Draw a team's members from one more group. */
  linkTeam(name: string, group: string): Promise<TeamLinked> {
    return this.rpc<TeamLinked>("admin.team.link", { name, group });
  }

  /** What unlinking a group would do. Read this first; the dialog shows it. */
  unlinkTeamPreview(name: string, group: string): Promise<TeamUnlinkEffect> {
    return this.rpc<TeamUnlinkEffect>("admin.team.unlink.preview", { name, group });
  }

  /** Stop drawing a team's members from a group. Destructive: confirmed by typing the group's id. */
  unlinkTeam(name: string, group: string): Promise<TeamUnlinkEffect> {
    return this.rpc<TeamUnlinkEffect>("admin.team.unlink", { name, group });
  }

  grantTeam(name: string, profile: string, volumeMode?: string): Promise<AdminTeam> {
    return this.rpc<AdminTeam>("admin.team.grant", { name, profile, attrs: volumeMode ? { volume_mode: volumeMode } : {} });
  }

  /** Take a profile away. The team's sessions on it turn read-only. */
  revokeTeam(name: string, profile: string): Promise<AdminTeam> {
    return this.rpc<AdminTeam>("admin.team.revoke", { name, profile });
  }

  addTeamAdmin(name: string, subject: string): Promise<TeamAdmins> {
    return this.rpc<TeamAdmins>("admin.team.admin.add", { name, subject });
  }

  removeTeamAdmin(name: string, subject: string): Promise<TeamAdmins> {
    return this.rpc<TeamAdmins>("admin.team.admin.remove", { name, subject });
  }

  /** What deleting a team would take with it. Read this first; the dialog shows it. */
  disableTeamPreview(name: string): Promise<TeamDisableEffect> {
    return this.rpc<TeamDisableEffect>("admin.team.disable.preview", { name });
  }

  /** Delete a team. Destructive: confirmed in the dialog by typing its name. */
  disableTeam(name: string): Promise<TeamDisableEffect> {
    return this.rpc<TeamDisableEffect>("admin.team.disable", { name });
  }

  sessions(filter: AdminFilter = {}): Promise<AdminSessionRow[]> {
    return this.rpc<AdminSessionRow[]>("admin.sessions.list", { filter });
  }

  /** What erasing a session would destroy, and which forks survive it. Read this first. */
  eraseSessionPreview(sessionId: string): Promise<SessionErasePreview> {
    return this.rpc<SessionErasePreview>("admin.session.erase.preview", { session_id: sessionId });
  }

  /** Erase a session. Irreversible: confirmed by typing its id. */
  eraseSession(sessionId: string): Promise<SessionErased> {
    return this.rpc<SessionErased>("admin.session.erase", { session_id: sessionId });
  }

  /**
   * Move a session parked because its pod would not run it as its agent to one its profile
   * offers now (troupe #1267): asleep again, woken by its next open as that agent. Its row.
   */
  setSessionAgent(sessionId: string, agent: string): Promise<AdminSessionRow> {
    return this.rpc<AdminSessionRow>("admin.sessions.agent.set", { session_id: sessionId, agent });
  }

  /** Move every session on a profile recorded as running as `from` to `to`, for a renamed agent: how many moved, and how many run on as `from`. */
  moveSessionsAgent(profile: string, from: string, to: string): Promise<AgentMoved> {
    return this.rpc<AgentMoved>("admin.sessions.agent.move", { profile, from, to });
  }

  /** Who has connected a personal credential to which server, and whose identity each session carries. Never a credential. */
  connections(team?: string): Promise<Connections> {
    return this.rpc<Connections>("admin.connections.list", team ? { team } : {});
  }

  bundles(channel: string): Promise<BundleSummary[]> {
    return this.rpc<BundleSummary[]>("admin.bundles.list", { channel });
  }

  /** The channels: stable, every one the caller's profiles follow, and on a gitops plane the ones a repository holds or tried to. */
  bundleChannels(): Promise<BundleChannel[]> {
    return this.rpc<BundleChannel[]>("admin.bundle.channels", {});
  }

  bundle(channel: string, version: number): Promise<BundleDetail> {
    return this.rpc<BundleDetail>("admin.bundle.get", { channel, version });
  }

  /**
   * One agent's definition checked as a bundle's agent is, by the rules the daemon's
   * `agents.validate` applies (troupe #594): each finding with its field, `ok` saying
   * whether a bundle carrying it would publish. Writes nothing.
   */
  checkAgent(name: string | null, definition: string): Promise<AgentCheck> {
    return this.rpc<AgentCheck>("admin.agent.check", name ? { name, definition } : { definition });
  }

  /** Answers `{ok: true}`, or refuses with `invalid_params` whose `data.errors` is a sentence each. */
  validateBundle(content: Record<string, unknown>): Promise<{ ok: boolean; summary?: unknown; hash?: string }> {
    return this.rpc("admin.bundle.validate", { content });
  }

  /** What publishing this would change, against the channel's current version or `from`, and who loses an entry. */
  previewBundle(channel: string, content: Record<string, unknown>, from?: number): Promise<BundlePreview> {
    return this.rpc<BundlePreview>("admin.bundle.preview", from === undefined ? { channel, content } : { channel, content, from });
  }

  publishBundle(channel: string, content: Record<string, unknown>): Promise<BundleSummary> {
    return this.rpc<BundleSummary>("admin.bundle.publish", { channel, content });
  }

  retireBundle(channel: string, version: number): Promise<unknown> {
    return this.rpc("admin.bundle.retire", { channel, version });
  }

  audit(filter: AdminFilter = {}): Promise<AuditRow[]> {
    return this.rpc<AuditRow[]>("admin.audit.list", { filter });
  }

  /** Walk the audit's hash chain and name the first row that does not verify. A platform admin's. */
  verifyAudit(): Promise<AuditIntegrity> {
    return this.rpc<AuditIntegrity>("admin.audit.verify", {});
  }

  /** `direct`, where the plane writes profiles and triggers itself, or `gitops`, where a repository holds them and a write is refused. */
  provisioningMode(): Promise<{ mode?: string } | string> {
    return this.rpc("admin.provisioning.mode", {});
  }

  settings(): Promise<SettingsList> {
    return this.rpc<SettingsList>("admin.settings.list", {});
  }

  putSetting(key: string, value: unknown): Promise<SettingChanged> {
    return this.rpc<SettingChanged>("admin.setting.put", { key, value });
  }

  resetSetting(key: string): Promise<SettingChanged> {
    return this.rpc<SettingChanged>("admin.setting.reset", { key });
  }

  /** Who decided a laddered setting, for one team or for the rungs above every team. */
  settingEffective(key: string, team?: string): Promise<LadderValue> {
    return this.rpc<LadderValue>("admin.setting.effective", team ? { key, team } : { key });
  }

  /** Which versions of each kind of client this plane serves. Either admin role reads it. */
  clients(): Promise<ClientVersions> {
    return this.rpc<ClientVersions>("admin.clients.get", {});
  }

  /** Change one component's policy. A platform admin's; refused whole with `data.field` and `data.reason`. */
  putClients(component: string, policy: ClientPolicyChange): Promise<ClientPolicyPut> {
    return this.rpc<ClientPolicyPut>("admin.clients.put", { component, policy });
  }

  /**
   * What `putClients` would do, written and audited nowhere: the plane's own `changes` and
   * `affected`. Ask it only of a plane whose discovery lists `admin.clients.put` under
   * `plane.dry_run`: one from before ignores the flag and makes the write.
   */
  previewClients(component: string, policy: ClientPolicyChange): Promise<ClientPolicyPut> {
    return this.rpc<ClientPolicyPut>("admin.clients.put", { component, policy, dry_run: true });
  }

  identityCheck(group?: string): Promise<IdentityCheckResult> {
    return this.rpc<IdentityCheckResult>("admin.identity.check", group ? { group } : {});
  }

  /** The identity provider: settings with their sources, the URLs to register, how many arrived. */
  provider(): Promise<ProviderState> {
    return this.rpc<ProviderState>("admin.provider.get", {});
  }

  /** Test a candidate laid over today's values. Writes nothing. */
  providerCheck(attrs: Record<string, string>): Promise<ProviderCheck> {
    return this.rpc<ProviderCheck>("admin.provider.check", { attrs });
  }

  /** Save the provider, behind the check; `force` saves although it failed. */
  providerPut(attrs: Record<string, string>, force = false): Promise<ProviderState> {
    return this.rpc<ProviderState>("admin.provider.put", force ? { attrs, force: true } : { attrs });
  }

  providerReset(): Promise<ProviderState> {
    return this.rpc<ProviderState>("admin.provider.reset", {});
  }

  scim(): Promise<ScimConnector> {
    return this.rpc<ScimConnector>("admin.scim.get", {});
  }

  /** Mint the connector's token. The answer carries it, once. */
  scimRotate(): Promise<ScimConnector> {
    return this.rpc<ScimConnector>("admin.scim.rotate", {});
  }

  /** Forget the token. Confirmed by the base URL, which is the plane's own rule. */
  scimDelete(baseUrl: string): Promise<ScimConnector> {
    return this.rpc<ScimConnector>("admin.scim.delete", { base_url: baseUrl });
  }

  scimUpdate(attrs: { teams_from_groups: boolean }): Promise<ScimConnector> {
    return this.rpc<ScimConnector>("admin.scim.update", { attrs });
  }

  principals(team: string): Promise<ServicePrincipal[]> {
    return this.rpc<ServicePrincipal[]>("admin.principals.list", { team });
  }

  /** The only answer that ever carries `secret`. Show it once and store it nowhere. */
  createPrincipal(team: string, principal: { name: string; description?: string; profiles: string[]; sponsor?: string }): Promise<ServicePrincipal> {
    return this.rpc<ServicePrincipal>("admin.principal.create", { team, principal });
  }

  rotatePrincipal(subject: string): Promise<ServicePrincipal> {
    return this.rpc<ServicePrincipal>("admin.principal.rotate", { subject });
  }

  disablePrincipal(subject: string): Promise<ServicePrincipal> {
    return this.rpc<ServicePrincipal>("admin.principal.disable", { subject });
  }

  triggers(team: string): Promise<Trigger[]> {
    return this.rpc<Trigger[]>("admin.triggers.list", { team });
  }

  /** Upsert by team and name; partial on update, so `{enabled: false}` is a switch-off. */
  putTrigger(trigger: Partial<Omit<Trigger, "signature">> & { team: string; name: string; signature?: SignatureRequest | null }): Promise<TriggerPut> {
    return this.rpc<TriggerPut>("admin.trigger.put", { trigger });
  }

  /** On a `direct` plane, the team's Trigger resources in the cluster, with whether each passes and where its row stands. */
  triggerRepository(team: string): Promise<TriggerRepository> {
    return this.rpc<TriggerRepository>("admin.triggers.repository", { team });
  }

  /** Make a trigger from a Trigger resource, or copy it again onto the row made from it. */
  copyTrigger(resource: string): Promise<TriggerCopied> {
    return this.rpc<TriggerCopied>("admin.trigger.copy", { resource });
  }

  deleteTrigger(team: string, name: string): Promise<unknown> {
    return this.rpc("admin.trigger.delete", { team, name });
  }

  /** Every revision of a trigger, newest first, each with the document it froze. */
  triggerRevisions(team: string, name: string): Promise<TriggerRevision[]> {
    return this.rpc<TriggerRevision[]>("admin.trigger.revisions", { team, name });
  }

  /** Fire a trigger now, by hand: a run whose source is `manual`, named after the caller and the minute. */
  /**
   * The console's "fix this": one run of a trigger on a GitHub repository on one of its
   * issues, by its number or its link, read from GitHub and held to the trigger's policy.
   */
  fixIssue(team: string, name: string, issue: string): Promise<TriggerFired> {
    return this.rpc<TriggerFired>("admin.trigger.fix", { team, name, issue });
  }

  runTrigger(team: string, name: string): Promise<TriggerFired> {
    return this.rpc<TriggerFired>("admin.trigger.run", { team, name });
  }

  /** Mint a trigger's webhook key, answered this once; the one it had stops working at once. */
  rotateTriggerKey(team: string, name: string): Promise<TriggerKey> {
    return this.rpc<TriggerKey>("admin.trigger.key.rotate", { team, name });
  }

  /** Set a trigger's sender's signature anew, its scheme and header kept where left out; a minted secret is answered this once and the old one stops working at once. */
  rotateTriggerSignature(team: string, name: string, signature?: Partial<SignatureRequest>): Promise<TriggerSignatureRotated> {
    return this.rpc<TriggerSignatureRotated>("admin.trigger.key.rotate", { team, name, which: "signature", signature: signature ?? null });
  }

  /** One team's runs where `team` is named, every team the caller administers where it is not. */
  runs(filter: AdminFilter & { team?: string } = {}): Promise<TriggerRun[]> {
    return this.rpc<TriggerRun[]>("admin.runs.list", { filter });
  }

  /** Mark the run behind a session as read, by whoever is asking. */
  reviewRun(sessionId: string): Promise<{ session_id: string; reviewed_by: string }> {
    return this.rpc("admin.run.review", { session_id: sessionId });
  }
}

/**
 * What a refused `admin.bundle.*` says, as a list of sentences.
 *
 * The plane refuses a bad document with `invalid_params` and puts one sentence per
 * problem in `data.errors`. Anything else is an error about the call rather than about
 * the document, and belongs wherever every other error message goes.
 */
export function bundleErrors(e: unknown): string[] | null {
  const data = (e as { data?: unknown })?.data;
  const errors = (data as { errors?: unknown })?.errors;
  if (Array.isArray(errors)) return errors.map((x) => String(x));
  return null;
}

/** Whether a refusal was about the caller's role, and which role it wanted. */
export function requiredRole(e: unknown): string | null {
  const data = (e as { data?: unknown })?.data;
  const role = (data as { required_role?: unknown })?.required_role;
  return typeof role === "string" ? role : null;
}
