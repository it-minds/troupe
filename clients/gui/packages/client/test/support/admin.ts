// The fake plane's administrative half: the `admin.*` methods the console calls, with the
// plane's two roles, its refusals and its audit, and nothing a screen needs that the plane
// does not do.
//
// It follows `Troupe.Plane.Admin` rather than a screen: a team admin asking for a team
// that is not theirs is told it is not found, a platform admin's write by anybody else is
// `forbidden` with the role it wanted, a team's laddered value wider than the rungs above
// it is refused with the ceiling quoted, and every write answers the audit's own diff and
// records it. A console that is right against this is right against the plane's rules,
// which `apps/troupe_plane/test` holds the plane to.

import type { AdminSessionProposal, OpenBaoCheck } from "../../src/admin.js";
import { parseAgent } from "../../src/agents.js";
import { checkRuleSet } from "../../src/rules.js";
import { BUILTIN_AGENTS, checkAgent } from "./agents.js";
import { parse as parseEntries } from "./entries.js";
import { older } from "./plane.js";
import { FakeChannels, PLACEHOLDERS, PRESETS, preset, render, sample, templateProblem } from "./channels.js";
import { FakeNews, newsAudited } from "./news.js";
import { FakeFeedback } from "./feedback.js";
import { HARNESS_TOOLS, monthStart } from "./profiles.js";
import { EFFORTS } from "./effort.js";
import { PROVIDER_TYPES } from "./provider-types.js";
import { MAX_DEPTH, WRITTEN_KEYS, composeBundle, empty as emptyResolved, fieldsOf, merge as mergeExtends, rowOf } from "./extends.js";
import type { Resolved } from "./extends.js";

type Refusal = { error: { code: number; message: string; data?: unknown } };
type IdentityCheckRow = { name: string; ok: boolean; detail: string; took_ms: number };
type Answer = { result: unknown } | Refusal;
type Role = "platform_admin" | "team_admin" | "none";
type Changes = Record<string, { from: unknown; to: unknown }>;
/** A group the identity provider has told the plane about, and when it last arrived in a sign-in (`null`: only SCIM pushed it). */
type FakeGroup = { external_id: string; display_name: string | null; looks_duplicated?: { others: string[]; likely: string } | null; last_seen_at?: string | null };

const FORBIDDEN = -32004;
const NOT_FOUND = -32005;
const INVALID_PARAMS = -32602;
const METHOD_NOT_FOUND = -32601;
const MANAGED_BY_GITOPS = -32015;
const INVALID_REQUEST = -32600;
const UNAVAILABLE = -32010;
// Where the plane mirrors releases from, unless the deployment names another source.
const RELEASE_SOURCE = "https://github.com/it-minds/troupe/releases/download";
const CONFLICT = -32006;

/** The size classes, with what each is for, as `Fleet.SizeClass` says. */
const SIZE_CLASSES: Record<string, string> = {
  standard: "Several sessions share a worker. Right for most work.",
  heavy: "Fewer sessions to a worker, each with more CPU, memory and disk: large repositories, builds and long runs.",
};

/** A trigger's fields `admin.trigger.put` writes, and what an absent one is on a new trigger. */
const TRIGGER_KEYS = ["principal", "profile", "agent", "enabled", "source", "prompt_template", "terms", "visibility", "review", "notify", "notify_url", "concurrency", "lifespan"] as const;
const TRIGGER_DEFAULTS: Record<string, unknown> = { enabled: true, visibility: "team", review: "required", notify: [], concurrency: 1, lifespan: "throwaway" };

/** The `llm` fields a profile may set only beside `llm.endpoint`. */
const LLM_FIELDS = ["provider", "model", "smallModel", "secretRef", "prices", "maxTokens", "maxEffort"];

/** The plane's sentence for `llm` settings without an endpoint, or null where they have one or set nothing. */
export function llmProblem(llm: Record<string, unknown>): string | null {
  const empty = (v: unknown) => v === undefined || v === null || v === "" || (Array.isArray(v) && v.length === 0) || (typeof v === "object" && v !== null && Object.keys(v).length === 0);
  const set = LLM_FIELDS.filter((f) => !empty(llm[f])).map((f) => `llm.${f}`);
  if (set.length === 0 || !empty(llm["endpoint"])) return null;
  const listed = set.length === 1 ? set[0] : `${set.slice(0, -1).join(", ")} and ${set.at(-1)}`;
  const [verb, pronoun] = set.length === 1 ? ["is", "it"] : ["are", "them"];
  return `${listed} ${verb} set without llm.endpoint, and the pods are given the llm settings only with an endpoint: without one they would run on Troupe's built-in model settings instead. Set llm.endpoint, or take ${pronoun} out`;
}

function hostOf(url: unknown): string | null {
  if (typeof url !== "string") return null;
  try {
    const host = new URL(url).hostname;
    return host === "" ? null : host;
  } catch {
    return null;
  }
}

/** A stable content hash, shaped as the plane's: the same document, the same hash. */
function hashOf(value: unknown): string {
  const text = canonical(value);
  let a = 0x811c9dc5;
  let b = 0x01000193;
  for (let i = 0; i < text.length; i++) {
    a = Math.imul(a ^ text.charCodeAt(i), 0x01000193) >>> 0;
    b = Math.imul(b ^ text.charCodeAt(text.length - 1 - i), 0x811c9dc5) >>> 0;
  }
  return `sha256:${a.toString(16).padStart(8, "0")}${b.toString(16).padStart(8, "0")}`;
}

function canonical(value: unknown): string {
  if (Array.isArray(value)) return `[${value.map(canonical).join(",")}]`;
  if (typeof value === "object" && value !== null) {
    return `{${Object.keys(value)
      .sort()
      .map((k) => `${JSON.stringify(k)}:${canonical((value as Record<string, unknown>)[k])}`)
      .join(",")}}`;
  }
  return JSON.stringify(value ?? null);
}

/** A secret the plane mints and shows once: a prefix and random letters. */
let minted = 0;
function secretOf(prefix: string): string {
  minted += 1;
  return `${prefix}_${minted.toString(36)}${randomLetters(24)}`;
}

/** `length` random lower-case letters and digits, drawn from the platform's secure source. */
function randomLetters(length: number): string {
  return Array.from(crypto.getRandomValues(new Uint8Array(length)), (b) => (b % 36).toString(36)).join("");
}

/** Whether a notification target still passes the rule it was accepted under, in `Notify.validate/1`'s words. */
function notifyRefusal(url: string): string | null {
  const host = hostOf(url);
  if (!host || !/^https?:\/\//.test(url)) return "a target is an absolute http or https URL that names a host";
  if (["localhost", "127.0.0.1", "::1", "[::1]"].includes(host)) return "a target may not be this machine";
  return null;
}

/** A machine as `host_summary/1` answers: never the hash, and three states. */
function hostJson(h: FakeHost): Record<string, unknown> {
  return { ...h, state: !h.enabled ? "disabled" : h.last_enrolled_at === null ? "never_seen" : "enrolled" };
}

/** Where clones come from, for an API URL, as `GitHub.git_url/1` reads it; null for a URL that is no GitHub's. */
function gitUrlOf(api: string): string | null {
  try {
    const u = new URL(api);
    const path = u.pathname.replace(/\/+$/, "");
    if (u.protocol !== "https:") return null;
    if (u.hostname.startsWith("api.") && path === "") return `https://${u.hostname.slice(4)}`;
    if (path === "/api/v3") return `https://${u.host}`;
    return null;
  } catch {
    return null;
  }
}

/** A manifest as YAML, with any notes as comments above it: enough of YAML for the console to show one. */
function yamlOf(value: unknown, notes: string[]): string {
  const scalar = (v: unknown) => (typeof v === "string" ? (/^[\w./:@-]+$/.test(v) ? v : JSON.stringify(v)) : JSON.stringify(v ?? null));
  const lines = (v: unknown, indent: string): string[] => {
    if (Array.isArray(v)) return v.length === 0 ? [`${indent}[]`] : v.flatMap((x) => (typeof x === "object" && x !== null ? [`${indent}-`, ...lines(x, `${indent}  `)] : [`${indent}- ${scalar(x)}`]));
    if (typeof v === "object" && v !== null) {
      return Object.entries(v).flatMap(([k, x]) =>
        typeof x === "object" && x !== null && (Array.isArray(x) ? x.length > 0 : Object.keys(x).length > 0) ? [`${indent}${k}:`, ...lines(x, `${indent}  `)] : [`${indent}${k}: ${Array.isArray(x) ? "[]" : typeof x === "object" && x !== null ? "{}" : scalar(x)}`],
      );
    }
    return [`${indent}${scalar(v)}`];
  };
  return [...notes.map((n) => `# ${n}`), ...lines(value, "")].join("\n") + "\n";
}

function revisionJson(r: { revision: number; hash: string; created_by: string; created_at: string }): Record<string, unknown> {
  return { id: `rev-${r.revision}-${r.hash.slice(7, 15)}`, revision: r.revision, hash: r.hash, reconstructed: false, created_by: r.created_by, created_at: r.created_at };
}

/** A trigger's webhook key, as `Triggers.rotate_key/2` mints one: answered once. */
function mintKey(): string {
  return `twk_fake${randomLetters(12)}`;
}

const SIGNATURE_SCHEMES = ["hmac_sha256_hex", "standard_webhooks", "slack_v0"];
const FIXED_HEADERS: Record<string, string> = { standard_webhooks: "webhook-signature", slack_v0: "X-Slack-Signature" };

/** A secret as `Triggers.Signature.mint/1` makes one: 64 hex digits, or `whsec_` and base64. */
function mintSignatureSecret(scheme: string): string {
  const bytes = Array.from(crypto.getRandomValues(new Uint8Array(32)));
  if (scheme === "standard_webhooks") return `whsec_${btoa(String.fromCharCode(...bytes))}`;
  return bytes.map((b) => b.toString(16).padStart(2, "0")).join("");
}

/** What `Triggers.Signature.read/2` makes of a `signature` argument: the scheme, the header, a pasted secret or null; or why not. */
function readSignature(spec: unknown, current: { scheme: string; header: string } | undefined): { scheme: string; header: string; secret: string | null } | { reason: string } {
  if (typeof spec !== "object" || spec === null) return { reason: "signature is {scheme, header, secret}, the secret left out to have one minted" };
  const s = spec as Record<string, unknown>;
  const scheme = (s["scheme"] as string | undefined) ?? current?.scheme;
  if (typeof scheme !== "string" || !SIGNATURE_SCHEMES.includes(scheme)) return { reason: `signature.scheme is one of ${SIGNATURE_SCHEMES.join(", ")}` };
  let header = (s["header"] as string | undefined) ?? (current?.scheme === scheme ? current.header : undefined);
  if (scheme === "hmac_sha256_hex") {
    if (typeof header !== "string" || header === "") return { reason: "signature.header names the header the sender signs in, such as Linear-Signature" };
    if (!/^[A-Za-z0-9-]{1,64}$/.test(header)) return { reason: "signature.header is a header's name, such as Linear-Signature" };
    if (["authorization", "content-type", "content-length", "host", "idempotency-key"].includes(header.toLowerCase())) return { reason: `signature.header ${header} is not one a sender signs in` };
  } else {
    const fixed = FIXED_HEADERS[scheme]!;
    if (header && header.toLowerCase() !== fixed.toLowerCase()) return { reason: `${scheme} signs in ${fixed}, not ${header}` };
    header = fixed;
  }
  const secret = typeof s["secret"] === "string" && s["secret"] !== "" ? (s["secret"] as string) : null;
  if (scheme === "slack_v0" && secret === null) return { reason: "Slack issues the signing secret: paste it, from the app's Basic Information page, as signature.secret" };
  if (secret !== null && secret.replace(/^whsec_/, "").length < 16) return { reason: "signature.secret is at least 16 bytes; leave it out to have one minted" };
  return { scheme, header, secret };
}

const SECTIONS = { agents: "agent", skills: "skill", mcp_servers: "mcp_server", acp_agents: "acp_agent" } as const;
type Section = keyof typeof SECTIONS;

function entries(content: unknown, section: Section): Array<Record<string, unknown>> {
  const list = (content as Record<string, unknown> | null)?.[section];
  return Array.isArray(list) ? (list as Array<Record<string, unknown>>) : [];
}

/** What a bundle carries, by name, as `Troupe.Protocol.Bundle.summary/1` says. */
function bundleSummaryOf(content: Record<string, unknown>): Record<string, unknown> {
  return {
    schema: content["schema"] ?? 0,
    agents: entries(content, "agents").map((e) => e["name"]),
    skills: entries(content, "skills").map((e) => e["name"]),
    mcp_servers: entries(content, "mcp_servers").map((e) => e["name"]),
    acp_agents: entries(content, "acp_agents").map((e) => e["name"]),
  };
}

/**
 * Each entry's definition by name, field by field, as `Troupe.Protocol.Bundle.definitions/1`
 * says: an agent's frontmatter fields that are set and its `prompt`, a skill's description
 * and files, a server's and an ACP agent's settings.
 */
function definitionsOf(content: Record<string, unknown>): Record<Section, Record<string, Record<string, unknown>>> {
  const by = (section: Section, f: (e: Record<string, unknown>) => Record<string, unknown>): Record<string, Record<string, unknown>> =>
    Object.fromEntries(entries(content, section).map((e) => [String(e["name"]), f(e)]));
  const unset = (key: string, v: unknown): boolean =>
    v === "" || (key === "tools" && v === "all") || (Array.isArray(v) && v.length === 0) || (typeof v === "object" && v !== null && !Array.isArray(v) && Object.keys(v).length === 0);
  const rest = ({ name: _name, ...others }: Record<string, unknown>): Record<string, unknown> => others;
  return {
    agents: by("agents", (a) => {
      const read = parseAgent(typeof a["definition"] === "string" ? a["definition"] : "");
      return { ...Object.fromEntries(Object.entries(read.fields ?? {}).filter(([k, v]) => !unset(k, v))), prompt: read.body };
    }),
    skills: by("skills", (s) => ({ description: s["description"] ?? "", files: s["files"] ?? {} })),
    mcp_servers: by("mcp_servers", rest),
    acp_agents: by("acp_agents", rest),
  };
}

/** What changed inside the entries both documents carry, one line per field, as the plane's preview says it. */
function fieldsChanged(before: Record<string, unknown>, after: Record<string, unknown>): Changes {
  const was = definitionsOf(before);
  const now = definitionsOf(after);
  const both = (a: Record<string, Record<string, unknown>>, b: Record<string, Record<string, unknown>>): Record<string, Record<string, unknown>> =>
    Object.fromEntries(Object.entries(a).filter(([name]) => name in b));
  const sections = Object.keys(SECTIONS) as Section[];
  return {
    ...diff(
      Object.fromEntries(sections.map((s) => [s, both(was[s], now[s])])),
      Object.fromEntries(sections.map((s) => [s, both(now[s], was[s])])),
    ),
    // The profile's sentence is the document's own, compared whole.
    ...diff({ about: before["about"] ?? null }, { about: after["about"] ?? null }),
  };
}

/** Everything a version carries but its files' text, as `Bundles.describe/1` reads it. */
function describeBundle(content: Record<string, unknown>): Record<string, unknown> {
  const front = (definition: unknown, key: string): string | null => {
    const m = typeof definition === "string" ? new RegExp(`^${key}:\\s*(.+)$`, "m").exec(definition) : null;
    return m ? m[1]!.trim() : null;
  };
  return {
    schema: content["schema"] ?? 0,
    agents: entries(content, "agents").map((a) => ({ name: a["name"], mode: front(a["definition"], "mode"), description: front(a["definition"], "description"), skills: a["skills"] ?? [] })),
    skills: entries(content, "skills").map((s) => ({
      name: s["name"],
      description: s["description"] ?? null,
      agents: s["agents"] ?? null,
      files: Object.keys((s["files"] ?? {}) as Record<string, unknown>).sort(),
      assets: Object.entries((s["assets"] ?? {}) as Record<string, string>)
        .map(([path, encoded]) => ({ path, bytes: atob(encoded).length }))
        .sort((a, b) => a.path.localeCompare(b.path)),
    })),
    mcp_servers: entries(content, "mcp_servers").map((m) => ({
      name: m["name"],
      url: m["url"],
      credential_ref: m["credential_ref"] ?? null,
      header: m["header"] ?? "authorization",
      permission: m["permission"] ?? "ask",
      tools: m["tools"] ?? null,
      secret: m["credential_ref"] ? `troupe-mcp-${String(m["name"])}` : null,
    })),
  };
}

/** What publishing would refuse, a sentence each, as the plane's `data.errors`. */
/**
 * One agent's definition as the plane checks a bundle's (troupe #594): the daemon's
 * `agents.validate` rules, with nothing to check a model against, which a warning says.
 */
function agentCheck(name: unknown, definition: string): ReturnType<typeof checkAgent> {
  const checked = checkAgent(definition, { ...(typeof name === "string" ? { name } : {}), served: null, roles: [] });
  const warnings = checked.warnings.map((w) => (w.field === "model" ? { field: "model", message: "not checked: there is no configuration here to check it against" } : w));
  return { ...checked, warnings };
}

function bundleProblems(content: unknown, egress: string[]): string[] {
  if (typeof content !== "object" || content === null || Array.isArray(content)) return ["a bundle is a JSON object"];
  const doc = content as Record<string, unknown>;
  const out: string[] = [];
  if (doc["schema"] !== undefined && doc["schema"] !== 1) out.push(`schema ${JSON.stringify(doc["schema"])} is not one this plane reads; it reads 1`);
  for (const section of Object.keys(SECTIONS) as Section[]) {
    if (doc[section] !== undefined && !Array.isArray(doc[section])) {
      out.push(`${section} is a list`);
      continue;
    }
    const seen = new Set<string>();
    for (const e of entries(doc, section)) {
      const name = e["name"];
      if (typeof name !== "string" || !/^[a-z0-9-]+$/.test(name)) out.push(`${section}: ${JSON.stringify(name)} is not a name: lowercase letters, digits and dashes`);
      else if (seen.has(name)) out.push(`${section}: ${name} is named twice`);
      else seen.add(name);
    }
  }
  const skills = new Set(entries(doc, "skills").map((s) => s["name"]));
  for (const a of entries(doc, "agents")) {
    if (typeof a["definition"] !== "string" || a["definition"].trim() === "") out.push(`agent ${String(a["name"])} has no definition`);
    // A draft's agent is held to the daemon's rules, in its words (troupe #594).
    else for (const e of agentCheck(a["name"], a["definition"]).errors) out.push(`agent ${String(a["name"])}: ${e.message}`);
    for (const s of (a["skills"] ?? []) as unknown[]) if (!skills.has(s)) out.push(`agent ${String(a["name"])} lists the skill ${String(s)}, which this bundle does not have`);
  }
  for (const s of entries(doc, "skills")) {
    if (typeof (s["files"] as Record<string, unknown> | undefined)?.["SKILL.md"] !== "string") out.push(`skill ${String(s["name"])} has no SKILL.md`);
  }
  for (const m of entries(doc, "mcp_servers")) {
    const url = typeof m["url"] === "string" ? m["url"] : "";
    const host = hostOf(url);
    if (!host || !(url.startsWith("https://") || (url.startsWith("http://") && /\.svc(\.cluster\.local)?$/.test(host)))) {
      out.push(`mcp server ${String(m["name"])}: its url is https://, or http:// to a cluster-internal .svc host`);
    } else if (!(egress.includes(host) || /\.svc(\.cluster\.local)?$/.test(host))) {
      out.push(`mcp server ${String(m["name"])}: the cluster policy does not let a pod reach ${host}`);
    }
    // A line for a tool the allowlist leaves out describes something a session never has.
    const lines = (m["about"] as { tools?: Record<string, string> } | undefined)?.tools ?? {};
    const allowed = Array.isArray(m["tools"]) ? (m["tools"] as string[]) : null;
    const unknown = allowed ? Object.keys(lines).filter((t) => !allowed.includes(t)).sort() : [];
    if (unknown.length) out.push(`mcp server ${String(m["name"])}: about.tools names ${unknown.join(", ")}, which its tools do not carry`);
  }
  return out;
}

/** Every entry the earlier summary had that the later one does not, by the kind a grant names. */
function removedEntries(before: Record<string, unknown>, after: Record<string, unknown>): Array<{ kind: string; name: string }> {
  return (Object.keys(SECTIONS) as Section[]).flatMap((section) =>
    ((before[section] ?? []) as string[]).filter((n) => !((after[section] ?? []) as string[]).includes(n)).map((name) => ({ kind: SECTIONS[section], name })),
  );
}

export interface FakeTeam {
  name: string;
  budget_micros: number | null;
  budget_period: string | null;
  spent_micros: number;
  reserved_micros: number;
  /** Calls of the period nobody priced; absent is none. */
  unpriced_calls?: number;
  members_may_control: boolean | null;
  idle_timeout_seconds: number | null;
  cache_eviction_days: number | null;
  erase_after_days: number | null;
  pins_allowed: boolean | null;
  members_may_schedule?: boolean | null;
  volume_storage_class: string | null;
  volume_size: string | null;
  allow_unenforced_workers: boolean;
  /** Whether its people may offer a laptop session for steering from another device (#58). */
  remote_offering_allowed: boolean;
  /** The repositories its sessions may name and the fix loop's caps, as the plane answers them. */
  github: { repositories: string[]; max_pushes: number | null; max_runs: number | null; max_attempts?: number | null };
  /** What the team's artifacts hold now, in bytes. */
  artifact_bytes: number;
  /** The most they may hold, in bytes; 0 is no quota. */
  artifact_quota_bytes: number;
  admins: string[];
  grants: Array<{ profile: string; volume_mode: string | null }>;
  groups: Array<{ external_id: string; display_name: string | null; issuer: string | null; linked_by: string | null }>;
  members: Array<{ subject: string; display_name: string | null; budget_micros: number | null; spent_micros: number; reserved_micros: number }>;
  spend_by_model: Array<Record<string, unknown>>;
  principals: string[];
  triggers: string[];
}

/** A pod behind a profile, as the plane's summary of a profile lists it. */
export interface FakePod {
  pod: string;
  ordinal: number;
  healthy: boolean;
  draining: boolean;
  last_seen_at: string | null;
  /** Removed by a scale-down and quiet since, as the plane says it (troupe #883). */
  gone?: boolean;
  capacity: number;
  active_sessions: number;
  disk_fraction: number | null;
  version: string | null;
  bundle_hash: string | null;
  worker_id: string;
}

/** A worker profile, with what `admin.profiles.list` and `admin.overview` say of it. */
export interface FakeProfile {
  name: string;
  size_class: string;
  replicas: number;
  sessions_per_pod: number;
  channel: string | null;
  image: string | null;
  provisioner: string;
  /** The guarantees its substrate does not give; a grant to a team needs a platform admin's say-so when it gives none. */
  missing_guarantees: string[];
  unenforced: boolean;
  pods: FakePod[];
  max_sessions?: number | null;
  /** What its sessions may spend in a calendar month, in effect; null is none. */
  budget_micros?: number | null;
  /** The month's calls nobody priced, for the fake's budget answers; absent is none. */
  unpriced?: { calls: number; tokens: number };
  /** What its sessions spent this month, for the fake's budget answers. */
  spent_micros?: number;
  warm_workers?: number;
  /** The rest of the WorkerProfile spec, in the resource's camelCase, as `admin.profile.put` was sent it. */
  spec?: Record<string, unknown>;
  /** The one profile this one extends; with one, the fields above are the profile in effect and `own` what it wrote. */
  extends?: string | null;
  own?: Record<string, unknown> | null;
  /** On a gitops plane: the resource generation it was read at, and what the last pass said of it. */
  gitops?: { generation: number | null; problem: string | null; reasons: string[] };
  /** The WorkerProfile's status conditions, as the operator wrote them. */
  conditions?: Array<{ type: string; status: string; reason?: string; message?: string }>;
  /** A WorkerProfile applied to the cluster directly, which the plane keeps no row for: read from it, with what only a row keeps as null. */
  resource?: boolean;
}

/** One published version of a configuration channel. */
export interface FakeBundle {
  channel: string;
  version: number;
  hash: string;
  content: Record<string, unknown>;
  published_at: string;
  published_by: string;
  retired_at: string | null;
}

/** A `ConfigBundle` resource on a gitops plane, and what the last pass made of it. */
export interface FakeBundleResource {
  /** Whether it holds its channel: false for one refused before it ever published. */
  held: boolean;
  generation: number | null;
  version: number | null;
  revision?: string | null;
  /** The ConfigMaps a held channel's version was read from. */
  configmaps?: Array<{ name: string; resource_version: string }>;
  problem?: "refused" | "retired" | null;
  problem_generation?: number | null;
  reasons?: string[];
}

/** A team's trigger, as the plane keeps one, with its revisions. */
export interface FakeTrigger {
  id: string;
  team: string;
  name: string;
  principal: string;
  profile: string;
  agent: string | null;
  enabled: boolean;
  source: Record<string, unknown>;
  prompt_template: string | null;
  terms: Record<string, unknown> | null;
  visibility: string;
  review: string;
  notify: string[];
  notify_url: string | null;
  concurrency: number;
  last_fired_at: string | null;
  created_by: string;
  updated_at: string;
  revisions: Array<{ revision: number; hash: string; created_by: string; created_at: string; document: Record<string, unknown> }>;
  gitops?: { generation: number | null; problem: string | null; reasons: string[] };
  /** Whether it has a webhook key; where absent, a webhook that names no repository has one. */
  has_key?: boolean;
  /** The key a sender presents now, and when it was minted: the plane keeps a hash; the fake keeps it to say an old one is dead. */
  key?: string;
  key_rotated_at?: string;
  key_rotated_by?: string;
  /** The sender's signature it checks beside its key, and the secret, which the plane keeps in transit and the fake keeps to say an old one is dead. */
  signature?: { scheme: string; header: string; rotated_at: string; rotated_by: string };
  signature_secret?: string;
  /** On a direct plane, the Trigger resource it was copied from and that resource's generation then. */
  copied_from?: string;
  copied_generation?: number;
  /** The person whose own trigger it is (troupe #1235), made by their yes under their own principal. */
  own_by?: string;
  /** The session and artifact a yes made it from. */
  made?: { session_id: string; artifact_id: string | null };
  /** Its last run, as the person's own list says it. */
  last_run?: { id?: string; fired_at: string; state: string; session_id: string | null; reason?: string | null; outcome?: string | null; session_erased?: boolean };
  /** How long its runs' sessions last (troupe #1536); throwaway where a test says nothing. */
  lifespan?: string;
  /** Its runs' records, newest first, as `trigger.own.runs` answers them. */
  runs?: Array<Record<string, unknown>>;
  /** The servers acting as the owner that its runs may use, and those the yes covers. */
  connections?: string[];
  approved?: string[];
}

/**
 * A Trigger resource an applier put in the plane's namespace, as a direct plane lists it:
 * its spec in the row's words (`prompt_template`, not `promptTemplate`), its generation,
 * and why the plane's checks refuse it, where they do. The fake does not run the checks;
 * a test says what they answer.
 */
export interface FakeTriggerResource {
  name: string;
  generation: number;
  spec: Record<string, unknown>;
  reasons: string[];
}

/** A trigger's run, as `admin.runs.list` answers it, with the team whose trigger it is. */
export interface FakeRun {
  id: string;
  team: string;
  trigger: string;
  trigger_id: string;
  idempotency_key: string;
  session_id: string | null;
  fired_at: string;
  fired_by: string | null;
  source: string;
  revision: number | null;
  revision_hash: string | null;
  event: Record<string, unknown> | null;
  state: string;
  status: string | null;
  done_reason: string | null;
  failed_reason: string | null;
  pending_approvals: number | null;
  pending_questions: number | null;
  cost_micros: number | null;
  repository: string | null;
  issue: { number: number; url: string | null; title: string | null } | null;
  github: Record<string, unknown> | null;
  /** Why a skipped run started nothing: the cap that said no; for one that ended, why. */
  reason?: string | null;
  /** From its record (troupe #1536): how it ended, what it published, and whether its session was erased. */
  outcome?: string | null;
  ended_at?: string | null;
  artifact_id?: string | null;
  artifact_version?: number | null;
  session_erased?: boolean;
  /** What it did, by server and tool, and how many of those calls failed. */
  actions?: Array<{ server: string | null; tool: string; ok: number; failed: number; refused: number; stopped: number }>;
  problems?: number;
  reviewed_by: string | null;
  reviewed_at: string | null;
}

/** An entitlement row: what a team may use of a bundle on a profile, which a publish can take away. */
export interface FakeEntitlement {
  team: string;
  profile: string;
  kind: "agent" | "skill" | "mcp_server" | "acp_agent";
  name: string;
  mode: "allow" | "deny";
}

/**
 * A session as the plane keeps one. Its team, where it came from and whether a person has
 * read it are the plane's to know; what an admin method answers is `sessionJson`, which,
 * as the plane's own summary, names no team and no cost.
 */
export interface FakeSession {
  id: string;
  owner: string;
  team: string | null;
  profile: string;
  state: "active" | "dormant" | "read_only" | "erased" | "erasure_pending";
  visibility: "private" | "team";
  /** The agent it runs as (troupe #1267); build where a test says nothing. */
  agent?: string | null;
  /** Why it stopped: agent_not_here for one parked because its pod would not run it as its agent. */
  failed_reason?: string | null;
  last_seq: number;
  object_bytes: number;
  workspace_bytes: number;
  pinned: boolean;
  pinned_by: string | null;
  /** How long it lasts (troupe #1209); normal where a test says nothing. */
  lifespan?: "throwaway" | "normal" | "persistent";
  erases_at?: string | null;
  /** Since when, and by what, it is sensitive (troupe #1239); not sensitive where a test says nothing. */
  sensitive?: { at: string; by: string; how: "call" | "person" } | null;
  /** Whether the harness offered it a rerun (troupe #1355); none where a test says nothing. */
  proposals?: AdminSessionProposal[];
  last_active_at: string;
  parent: string | null;
  origin: "user" | "trigger";
  reviewed: boolean;
  repository?: { owner: string; name: string; ref?: string | null } | null;
  github?: Record<string, unknown> | null;
  /** Every repository it holds, the one above first (troupe #1207); absent, the plane's answer has none. */
  repositories?: Array<{ owner: string; name: string; ref: string | null; path: string; github: Record<string, unknown> | null }>;
  /** Its title, as an access check names it (troupe #1567); none where a test says nothing. */
  title?: string | null;
  /** The toolkit its last turn on a pod ran with (troupe #1562); null, or absent, for one with no turn on a pod. */
  toolkit?: { version: number; hash: string; at: string; standing: "current" | "behind" } | null;
  /** The pod an active session is on, by name; none where a test says nothing. */
  pod?: string | null;
}

/** One session as an access check reads it: the toolkit it is judged on and why, before any tool is judged. */
interface AccessReading {
  session: FakeSession;
  profile: FakeProfile;
  channel: string;
  current: FakeBundle | null;
  bundle: FakeBundle | null;
  as_of: "last_turn" | "now";
  reason: string | null;
  agent: string;
  sensitive: boolean;
}

interface Setting {
  key: string;
  group: string;
  type: "string" | "enum" | "integer" | "boolean" | "enforced" | "list";
  values?: string[];
  summary: string;
  consequence: string;
  fallback?: unknown;
  /** Never shown: the plane says whether one is set. */
  secret?: boolean;
  /** `false` for what belongs to the deployment and is listed here to be read. */
  editable?: boolean;
  /** The switch it is listed under, shown only while that one is on. */
  shown_when?: string;
}

/** A setting more than one rung decides: the team's column, and which way narrower runs. */
interface Laddered {
  field: string;
  narrower: "lower" | "off";
  deployed: number | boolean;
}

/** The keys an enforced set may hold, as `Troupe.Protocol.Organisation` lists them. */
export const ENFORCEABLE = [
  { key: "approvals", kind: "order", order: ["wait", "deny"], meaning: "the loosest it may be", type: "enum", values: ["wait", "deny"] },
  { key: "provider", kind: "fixed", meaning: "what it is", type: "enum", values: ["anthropic", "openai", "fake"] },
  { key: "base_url", kind: "fixed", meaning: "what it is", type: "string" },
  { key: "managed_mcp_servers_only", kind: "order", order: [false, true], meaning: "the loosest it may be", type: "boolean" },
  { key: "managed_permission_rules_only", kind: "order", order: [false, true], meaning: "the loosest it may be", type: "boolean" },
  { key: "permissions", kind: "rules", meaning: "added to its own rules, the strictest holding", type: "rules" },
  { key: "max_tokens", kind: "ceiling", meaning: "the most it may be", type: "integer", min: 1 },
  { key: "max_effort", kind: "order", order: [...EFFORTS].reverse(), meaning: "the loosest it may be", type: "enum", values: EFFORTS },
  { key: "max_turns", kind: "ceiling", meaning: "the most it may be", type: "integer", min: 1 },
  { key: "wall_clock_ms", kind: "ceiling", meaning: "the most it may be", type: "integer", min: 1 },
  { key: "max_depth", kind: "ceiling", meaning: "the most it may be", type: "integer", min: 0 },
] as const;

// The plane's settings, in its panels' order. The organisation's document and the client
// defaults are the console's Organisation screen; sign-in is its Sign-in screen; the rest
// are Policy and settings.
const SETTINGS: Setting[] = [
  {
    key: "platform_admin_group",
    group: "administration",
    type: "string",
    summary: "The identity-provider group whose members administer this whole platform.",
    consequence: "Members of this group can do everything here. Setting it to a group you are not in removes your own access at your next request; a break-glass session can put it back.",
  },
  {
    key: "groups_claim",
    group: "administration",
    type: "string",
    fallback: "groups",
    summary: "The claim in an identity token that carries a person's groups.",
    consequence: "Wrong, and every login arrives with no groups: nobody is a platform admin and nobody is in a team.",
  },
  { key: "platform_budget_micros", group: "administration", type: "integer", summary: "What the whole platform may spend in a month; 0 is no ceiling.", consequence: "Above every team's. It only ever narrows." },
  {
    key: "provisioning_mode",
    group: "provisioning",
    type: "enum",
    values: ["direct", "gitops"],
    fallback: "direct",
    editable: false,
    summary: "Whether this plane writes profiles to the cluster, or reads them from resources a repository puts there.",
    consequence: "Deployment only.",
  },
  { key: "organisation_channel", group: "provisioning", type: "string", summary: "The toolkit channel whose agents, skills and MCP servers every profile has, under those of its own channel. Empty for none.", consequence: "Every profile's toolkit is composed again at once, and again at each publish to this channel." },
  { key: "default_budget_micros", group: "team_defaults", type: "integer", summary: "What a new team may spend; 0 is no ceiling.", consequence: "Existing teams keep theirs." },
  { key: "default_budget_period", group: "team_defaults", type: "enum", values: ["monthly", "never"], fallback: "monthly", summary: "Whether a new team's ceiling turns over each month or is a total.", consequence: "Existing teams keep theirs." },
  { key: "default_idle_timeout_seconds", group: "team_defaults", type: "integer", fallback: 1800, summary: "How long a session sits idle before it is put to sleep.", consequence: "No team may set a longer one." },
  { key: "default_cache_eviction_days", group: "team_defaults", type: "integer", fallback: 7, summary: "How long a sleeping session's workspace is kept on a pod's disk.", consequence: "No team may set a longer one." },
  { key: "default_erase_after_days", group: "team_defaults", type: "integer", fallback: 365, summary: "How long a session is kept before it is erased.", consequence: "No team may keep sessions longer." },
  { key: "pins_allowed", group: "team_defaults", type: "boolean", fallback: true, summary: "Whether a session may be pinned against eviction.", consequence: "Off here and no team may turn it on, whatever their own setting says." },
  { key: "members_may_control", group: "team_defaults", type: "boolean", fallback: true, summary: "Whether a team's members may drive each other's sessions.", consequence: "Off here and no team may turn it on." },
  { key: "members_may_schedule", group: "team_defaults", type: "boolean", fallback: true, summary: "Whether teams may let a member turn on a trigger the harness proposed in their session.", consequence: "Off here and no team may turn it on, and no session proposes one." },
  {
    key: "client_release_url",
    group: "releases",
    type: "string",
    summary: "Where people's machines download releases from, each at <url>/v<version>/ as GitHub lays them out: this plane's own /downloads, a mirror, or empty for GitHub's.",
    consequence: "troupe update and the desktop app install from here, and only what the release key signed. Empty means GitHub, which a closed network cannot reach.",
  },
  {
    key: "client_provider",
    group: "client_defaults",
    type: "enum",
    values: ["anthropic", "openai"],
    summary: "The provider people's own machines use: Anthropic's API, or anything that speaks OpenAI's Chat Completions.",
    consequence: "Unset means the clients offer no organisation defaults at all.",
  },
  { key: "client_base_url", group: "client_defaults", type: "string", summary: "Where that provider is: a gateway's URL, or empty for the provider's own API.", consequence: "An OpenAI-compatible provider needs one." },
  {
    key: "client_auth",
    group: "client_defaults",
    type: "enum",
    values: ["api_key", "bearer"],
    fallback: "api_key",
    summary: "How the key is presented: the provider's own header, or Authorization: Bearer for a gateway.",
    consequence: "Wrong, and every request from a machine using the defaults is refused as unauthenticated.",
  },
  { key: "client_model_default", group: "client_defaults", type: "string", summary: "The model that does the editing, as the provider names it.", consequence: "Pre-filled as the default model." },
  { key: "client_model_cheap", group: "client_defaults", type: "string", summary: "The cheaper model for exploring, summarising and quick questions.", consequence: "Pre-filled as the cheap model." },
  { key: "client_model_expensive", group: "client_defaults", type: "string", summary: "The premium model an orchestrating agent may ask for, if there is one.", consequence: "Pre-filled as the expensive model." },
  { key: "client_key_help", group: "client_defaults", type: "string", summary: "How a person gets a key, in your words.", consequence: "Shown beside the key field wherever a key is asked for." },
  { key: "client_key", group: "client_defaults", type: "string", secret: true, summary: "A key handed to everybody who signs in.", consequence: "Whoever can sign in to this plane can read it." },
  {
    key: "client_enforced",
    group: "client_defaults",
    type: "enforced",
    summary: "What people's own machines may not go past, as a JSON object.",
    consequence: "A number is a ceiling a machine may lower and not raise. Any other key is refused.",
  },
  { key: "managed_mcp_servers_only", group: "sessions", type: "boolean", fallback: false, summary: "Whether a session may use only the MCP servers its bundle names.", consequence: "On, a person's own servers are not offered to sessions here." },
  { key: "default_bundle_channel", group: "sessions", type: "string", fallback: "stable", summary: "The channel a profile follows when it names none.", consequence: "Profiles that name one keep theirs." },
  {
    key: "throwaway_erase_after_hours",
    group: "sessions",
    type: "integer",
    fallback: 24,
    summary: "How many hours after it last worked a throwaway session is erased, from 1 to 168.",
    consequence: "Checked every ten minutes. Erasure is irreversible; each one is in the audit trail as system:lifespan.",
  },
  { key: "artifacts_enabled", group: "artifacts", type: "boolean", fallback: true, summary: "Whether people and their agents may publish artifacts, and open them.", consequence: "Off, nothing is published and no artifact opens; none is deleted." },
  {
    key: "artifacts_publish_organisation",
    group: "artifacts",
    type: "enum",
    values: ["everyone", "platform_admins"],
    fallback: "everyone",
    summary: "Who may publish an artifact the whole organisation sees.",
    consequence: "Those published already stay where they are.",
  },
  {
    key: "artifacts_public_links",
    group: "artifacts",
    type: "boolean",
    fallback: false,
    summary: "Whether an artifact's owner may make a public link, which opens it for anybody who has it, signed in or not.",
    consequence: "Off, none is made and every one made already stops opening; links that honour sign-in work either way.",
  },
  {
    key: "artifacts_keep_versions_days",
    group: "artifacts",
    type: "integer",
    fallback: 0,
    summary: "How many days a version older than the newest is kept before it is removed, its files with it. 0 is off: every version is kept.",
    consequence: "Checked every hour. The newest version and the one an owner pinned are never removed. Each removal is in the audit trail.",
  },
  {
    key: "artifacts_keep_unopened_days",
    group: "artifacts",
    type: "integer",
    fallback: 0,
    summary: "How many days an artifact is kept after it was last opened, published or changed, before it is removed whole. 0 is off: it is kept.",
    consequence: "Checked every hour; opening it starts the count again. It goes as a delete would, in the audit trail.",
  },
  {
    key: "fleet_history_days",
    group: "fleet",
    type: "integer",
    fallback: 30,
    summary: "How many days the plane keeps its record of each profile's pods and sessions, a row a minute, which each profile's page draws for sizing it.",
    consequence: "Checked every hour: a minute older than this is deleted and cannot be had back. From 1 to 366 days.",
  },
  {
    key: "feedback_keep_days",
    group: "feedback",
    type: "integer",
    fallback: 0,
    summary: "How many days feedback is kept after it was sent, whatever became of it, before it is removed. 0 is off: it is kept.",
    consequence: "Checked every hour. A removed row cannot be had back, and an issue raised from it stays where it was opened. The whole organisation's: a team cannot change it.",
  },
  {
    key: "chat_channels",
    group: "notifications",
    type: "boolean",
    fallback: false,
    summary: "Webhook channels (Teams, Slack, Rocket.Chat, a relay) may reach people.",
    consequence:
      "Off: nothing is posted to any webhook channel, the apps show no chat section, and the person-facing part is being redesigned (#1456). On: as before, with the choices people made kept.",
  },
  { key: "assistant", group: "assistant", type: "boolean", fallback: false, summary: "Whether the plane may ask a model of its own, for the purposes below that are on.", consequence: "Every call spends on the deployment's key and is kept; no budget counts it." },
  { key: "assistant_provider", group: "assistant", type: "enum", values: ["openai", "ollama", "openrouter", "azure_openai", "gemini"], fallback: "openai", summary: "The type of API the plane asks, one that speaks OpenAI's Chat Completions.", consequence: "The type picks the default address and the key's header." },
  { key: "assistant_base_url", group: "assistant", type: "string", summary: "Where the provider is; empty for the provider's own API.", consequence: "Held to what a trigger's notify_url is, at save and at every call." },
  { key: "assistant_auth", group: "assistant", type: "enum", values: ["api_key", "bearer"], fallback: "api_key", summary: "How the deployment's key is presented.", consequence: "Wrong, and every ask is refused by the provider." },
  { key: "assistant_model", group: "assistant", type: "string", summary: "The model the plane asks, as the provider names it.", consequence: "Empty, and every ask answers not configured." },
  {
    key: "assistant_usage_analysis",
    group: "assistant",
    type: "boolean",
    fallback: false,
    shown_when: "assistant",
    summary: "Whether a platform admin may ask the plane's model for a written reading of a month's spend.",
    consequence: "The model is handed the ledger's figures and the ceilings: never a person, a session or anything a session said.",
  },
  { key: "issuer", group: "sign_in", type: "string", summary: "The identity provider's issuer URL.", consequence: "Wrong, and nobody signs in. Saved behind a check; reset puts the deployment's back." },
  { key: "client_id", group: "sign_in", type: "string", summary: "This plane's client id at the provider.", consequence: "The provider refuses a sign-in for a client it does not know." },
  { key: "client_secret", group: "sign_in", type: "string", secret: true, summary: "The client's secret, for the console's code exchange.", consequence: "Never shown. A blank field keeps it." },
  { key: "authorization_endpoint", group: "sign_in", type: "string", summary: "Where a browser is sent to sign in; blank means the one discovery names.", consequence: "Must agree with what the provider publishes." },
  { key: "device_authorization_endpoint", group: "sign_in", type: "string", summary: "Where the CLI asks for a device code; blank means discovery's.", consequence: "Must agree with what the provider publishes." },
  { key: "token_endpoint", group: "sign_in", type: "string", summary: "Where codes are exchanged for tokens; blank means discovery's.", consequence: "Must agree with what the provider publishes." },
  { key: "scopes", group: "sign_in", type: "list", fallback: "openid profile email", summary: "The scopes a sign-in asks for.", consequence: "Without openid there is no identity to verify." },
  { key: "subject_claim", group: "sign_in", type: "string", fallback: "sub", editable: false, summary: "Which claim is the person.", consequence: "Deployment only." },
  { key: "audience", group: "deployment", type: "string", editable: false, summary: "The audience a plane token carries.", consequence: "Deployment only. Workers and the plane must agree." },
  { key: "base_url", group: "deployment", type: "string", editable: false, summary: "Where this plane is.", consequence: "Deployment only. The OIDC redirect must match it exactly." },
  { key: "scim_token", group: "deployment", type: "string", secret: true, editable: false, summary: "The deployment's own SCIM token.", consequence: "Deployment only, and never shown." },
  { key: "breakglass_token", group: "deployment", type: "string", secret: true, editable: false, summary: "The break-glass door's token.", consequence: "Deployment only, and never shown." },
];

/**
 * Each setting's label and unit, as the plane's table writes them once: how a row is
 * headed and what a person types the value in. A `choice` lists its values with words.
 */
const NAMING: Record<string, { label: string; unit: string; choices?: Array<{ value: string; label: string }> }> = {
  platform_admin_group: { label: "Group that administers the platform", unit: "text" },
  groups_claim: { label: "Claim that carries a person's groups", unit: "text" },
  platform_budget_micros: { label: "Budget for the platform", unit: "dollars" },
  provisioning_mode: {
    label: "How a profile reaches the cluster",
    unit: "choice",
    choices: [
      { value: "direct", label: "Direct: this plane applies it" },
      { value: "gitops", label: "Gitops: a repository holds it" },
    ],
  },
  default_budget_micros: { label: "Budget a new team starts with", unit: "dollars" },
  default_budget_period: {
    label: "A new team's budget counted over",
    unit: "choice",
    choices: [
      { value: "monthly", label: "monthly, from the 1st (UTC)" },
      { value: "never", label: "never turns over" },
    ],
  },
  default_idle_timeout_seconds: { label: "Idle before a session goes to sleep", unit: "minutes" },
  default_cache_eviction_days: { label: "A sleeping session's cache kept", unit: "days" },
  default_erase_after_days: { label: "Erase a session after", unit: "days" },
  pins_allowed: { label: "Members may pin a session", unit: "switch" },
  members_may_control: { label: "Members may steer a team session", unit: "switch" },
  members_may_schedule: { label: "Members may schedule a report", unit: "switch" },
  client_release_url: { label: "Where machines get releases", unit: "url" },
  client_provider: {
    label: "Provider for people's machines",
    unit: "choice",
    choices: [
      { value: "anthropic", label: "Anthropic" },
      { value: "openai", label: "OpenAI" },
    ],
  },
  client_base_url: { label: "Provider's address", unit: "url" },
  client_auth: {
    label: "How the key is presented",
    unit: "choice",
    choices: [
      { value: "api_key", label: "The provider's own header" },
      { value: "bearer", label: "Authorization: Bearer" },
    ],
  },
  client_model_default: { label: "Default model for clients", unit: "text" },
  client_model_cheap: { label: "Cheap model for clients", unit: "text" },
  client_model_expensive: { label: "Expensive model for clients", unit: "text" },
  client_key_help: { label: "Where a person gets a key", unit: "text" },
  client_key: { label: "Key for everybody", unit: "text" },
  client_enforced: { label: "What machines may not go past", unit: "text" },
  managed_mcp_servers_only: { label: "Only the profile's MCP servers", unit: "switch" },
  organisation_channel: { label: "Channel under every profile's own", unit: "text" },
  default_bundle_channel: { label: "Channel a new profile follows", unit: "text" },
  throwaway_erase_after_hours: { label: "Erase a throwaway session after", unit: "hours" },
  artifacts_enabled: { label: "Artifacts may be published", unit: "switch" },
  artifacts_publish_organisation: {
    label: "Who may publish to the whole organisation",
    unit: "choice",
    choices: [
      { value: "everyone", label: "Everyone" },
      { value: "platform_admins", label: "Platform admins only" },
    ],
  },
  artifacts_public_links: { label: "Public links to artifacts", unit: "switch" },
  artifacts_keep_versions_days: { label: "Old versions of an artifact kept", unit: "days_or_off" },
  artifacts_keep_unopened_days: { label: "An artifact nobody opens kept", unit: "days_or_off" },
  fleet_history_days: { label: "How long the record of the pods' use is kept", unit: "days" },
  feedback_keep_days: { label: "Feedback kept", unit: "days_or_off" },
  chat_channels: { label: "Chat channels", unit: "switch" },
  assistant: { label: "The plane may ask a model", unit: "switch" },
  assistant_provider: {
    label: "Provider of the plane's model",
    unit: "choice",
    choices: [
      { value: "openai", label: "OpenAI" },
      { value: "ollama", label: "Ollama" },
      { value: "openrouter", label: "OpenRouter" },
      { value: "azure_openai", label: "Azure OpenAI" },
      { value: "gemini", label: "Gemini" },
    ],
  },
  assistant_base_url: { label: "Address of the plane's model", unit: "url" },
  assistant_auth: {
    label: "How the plane presents its key",
    unit: "choice",
    choices: [
      { value: "api_key", label: "The provider's own header" },
      { value: "bearer", label: "Authorization: Bearer" },
    ],
  },
  assistant_model: { label: "The plane's model", unit: "text" },
  assistant_usage_analysis: { label: "The plane may read the month's spend", unit: "switch" },
  issuer: { label: "Identity provider's issuer", unit: "url" },
  client_id: { label: "Client ID", unit: "text" },
  client_secret: { label: "Client secret", unit: "text" },
  authorization_endpoint: { label: "Authorization endpoint", unit: "url" },
  device_authorization_endpoint: { label: "Device authorization endpoint", unit: "url" },
  token_endpoint: { label: "Token endpoint", unit: "url" },
  scopes: { label: "Scopes a client asks for", unit: "text" },
  subject_claim: { label: "Claim that is the person", unit: "text" },
  audience: { label: "Audience of this plane's tokens", unit: "text" },
  base_url: { label: "Address of this plane", unit: "url" },
  scim_token: { label: "SCIM token", unit: "text" },
  breakglass_token: { label: "Break-glass token", unit: "text" },
};

/** A setting's naming as the plane answers it, or nothing for a plane from before it named them. */
function naming(key: string, named: boolean): Record<string, unknown> {
  const n = NAMING[key];
  return named && n ? { label: n.label, unit: n.unit, choices: n.choices ?? null } : {};
}

/** The keys of the identity provider's settings, as `admin.provider.*` take them. */
const SIGN_IN_KEYS = ["issuer", "client_id", "client_secret", "authorization_endpoint", "device_authorization_endpoint", "token_endpoint", "scopes"];

const GROUPS = [
  { key: "administration", title: "Who administers this platform", blurb: "Both of these decide whether anybody can use this console at all." },
  { key: "provisioning", title: "How a change reaches the cluster", blurb: "Both are the deployment's to decide." },
  { key: "team_defaults", title: "What a new team starts with", blurb: "Applied when a group is enabled as a team." },
  { key: "releases", title: "Where people's machines get releases", blurb: "The plane names it in the version policy it signs. Every release is still checked against the release key." },
  {
    key: "client_defaults",
    title: "What people's own machines talk to",
    blurb:
      "The organisation's defaults for a person's local sessions, below their own settings: provider, URL and models. Never a key; each person pastes their own. And what those sessions may not go past, above everything a person sets.",
  },
  { key: "sessions", title: "What a new session runs with", blurb: "Defaults for work started after the change." },
  { key: "artifacts", title: "What people may publish", blurb: "Pages and files people and their agents publish, for the organisation or a profile's people to open." },
  { key: "fleet", title: "What the plane remembers of its pods", blurb: "A record of each profile's pods and sessions, a row a minute, that its page draws. No person, session or team is in it." },
  { key: "feedback", title: "What people tell you", blurb: "Feedback a person sends from the app, which the console's Feedback page lists for their team's administrators and the platform's." },
  { key: "notifications", title: "What people are told away from the app", blurb: "Whether the plane posts people's notifications to chat channels." },
  {
    key: "assistant",
    title: "What the plane may ask a model",
    blurb: "A model of the plane's own, off by default, handed only what the plane already holds. The spend is on the deployment's key. The first purpose reads a month's spend for Overview's Ask the plane.",
  },
  { key: "sign_in", title: "Where people sign in", blurb: "The identity provider, on its own screen." },
  { key: "deployment", title: "What this plane was deployed with", blurb: "Read-only here on purpose. Change them in the deployment and roll it." },
];

/** What each substrate gives a profile's workers, as `Provisioner.account/1` names them. */
const PROVISIONERS = [
  {
    name: "kubernetes",
    guarantees: ["admission_policy", "network_policy", "egress_checked_at_admission", "disruption_budget"],
    missing: ["fqdn_egress"],
    instead: { fqdn_egress: "egress_checked_at_admission" },
  },
  { name: "ssh", guarantees: [], missing: ["admission_policy", "network_policy", "fqdn_egress", "disruption_budget"], instead: {} },
];

/** The size classes a profile may be, as `admin.profile.choices` lists them. */
const SIZE_CLASS_CHOICES = [
  { name: "standard", sessions_per_worker: 4, summary: "Several sessions share a worker. Right for most work." },
  { name: "heavy", sessions_per_worker: 2, summary: "Fewer sessions per worker, with more CPU, memory and disk each." },
];

/** A tool the fake's MCP servers offer to `admin.mcp.call`, by server; `*` for any other. */
interface FakeMcpTool {
  name: string;
  title: string | null;
  summary: string | null;
  read_only: boolean;
  input_schema: { type: "object"; properties: Record<string, Record<string, unknown>>; required?: string[] };
  answer: (args: Record<string, unknown>) => unknown;
}

const text = (t: string) => ({ content: [{ type: "text", text: t }] });

/** The harness's own tools an agent asks about before calling, as the fake judges a built-in's default permission. */
const ASKED_BUILT_INS = new Set(["shell", "write_file", "edit_file", "patch", "publish", "import", "web_fetch"]);

export const FAKE_MCP_TOOLS: Record<string, FakeMcpTool[]> = {
  jira: [
    {
      name: "search_issues",
      title: "Search issues",
      summary: "Finds issues by a JQL query.",
      read_only: true,
      input_schema: { type: "object", properties: { query: { type: "string", description: "A JQL query" }, limit: { type: "integer", description: "At most this many" } }, required: ["query"] },
      answer: (args) => text(`3 issues match ${String(args["query"])}: OPS-12, OPS-14, OPS-19`),
    },
    {
      name: "get_issue",
      title: "Get an issue",
      summary: "Reads one issue by its key.",
      read_only: true,
      input_schema: { type: "object", properties: { key: { type: "string" } }, required: ["key"] },
      answer: (args) => text(`${String(args["key"])}: The nightly build is red`),
    },
    {
      name: "create_issue",
      title: "Create an issue",
      summary: "Opens a new issue.",
      read_only: false,
      input_schema: { type: "object", properties: { project: { type: "string" }, summary: { type: "string" } }, required: ["project", "summary"] },
      answer: () => text("created OPS-20"),
    },
  ],
  "*": [
    {
      name: "whoami",
      title: "Who am I",
      summary: "Says who the call went out as.",
      read_only: true,
      input_schema: { type: "object", properties: {} },
      answer: () => text("svc-troupe"),
    },
    {
      name: "create_ticket",
      title: "Create a ticket",
      summary: "Opens a ticket.",
      read_only: false,
      input_schema: { type: "object", properties: { title: { type: "string" }, urgent: { type: "boolean" } }, required: ["title"] },
      answer: (args) => text(`opened ticket T-301: ${String(args["title"])}`),
    },
  ],
};

/**
 * The permission rules a profile's chain hands a pod, as `admin.session.access` reads them
 * (troupe #1563), by profile: `deny` refuses a tool, `ask` asks before it. A rule names a
 * built-in by its name, or an MCP tool as `mcp(server.tool)`.
 */
export const FAKE_RULES: Record<string, Array<{ action: "allow" | "ask" | "deny"; text: string }>> = {
  dev: [
    { action: "ask", text: "mcp(jira.create_issue)" },
    { action: "deny", text: "shell" },
  ],
};

/** Each built-in's default permission, as the protocol carries it: what the agent does with no rule. */
export const BUILT_IN_DEFAULTS: Record<string, "auto" | "ask"> = { read_file: "auto", grep: "auto", write_file: "ask", edit_file: "ask", shell: "ask", web_fetch: "ask" };

/** A machine registered to a profile, as the fake keeps one. */
export interface FakeHost {
  name: string;
  profile: string;
  address: string | null;
  enabled: boolean;
  registered_at: string;
  last_enrolled_at: string | null;
}

/** A team's service principal beyond its subject: what a principal row says. */
export interface FakePrincipal {
  subject: string;
  team: string;
  name: string;
  description: string | null;
  profiles: string[];
  sponsor: string | null;
  created_by: string;
  created_at: string;
  disabled_at: string | null;
  disabled_reason: string | null;
  last_used_at: string | null;
}

/** The control port's CA, as a registered machine is given it. */
const CONTROL_CA = "-----BEGIN CERTIFICATE-----\nMIIBfakeControlPortCAforTheConsoleTests0000000000000000000000000000\n-----END CERTIFICATE-----\n";

const GITHUB_OWNER = /^[A-Za-z0-9](?:[A-Za-z0-9]|-(?=[A-Za-z0-9])){0,38}$/;

const LADDERED: Record<string, Laddered> = {
  default_idle_timeout_seconds: { field: "idle_timeout_seconds", narrower: "lower", deployed: 1800 },
  default_cache_eviction_days: { field: "cache_eviction_days", narrower: "lower", deployed: 7 },
  default_erase_after_days: { field: "erase_after_days", narrower: "lower", deployed: 365 },
  pins_allowed: { field: "pins_allowed", narrower: "off", deployed: true },
  members_may_control: { field: "members_may_control", narrower: "off", deployed: true },
  members_may_schedule: { field: "members_may_schedule", narrower: "off", deployed: true },
};

const TEAM_KEYS = [
  "budget_micros",
  "budget_period",
  "idle_timeout_seconds",
  "cache_eviction_days",
  "erase_after_days",
  "members_may_control",
  "pins_allowed",
  "members_may_schedule",
  "volume_size",
  "volume_storage_class",
  "allow_unenforced_workers",
  "github",
  "remote_offering_allowed",
  "artifact_quota_bytes",
];
const INTEGER_KEYS = ["budget_micros", "idle_timeout_seconds", "cache_eviction_days", "erase_after_days", "artifact_quota_bytes"];

type TeamGitHubFake = FakeTeam["github"];

/** A repository a team may list: `owner/name`, or `owner/*` for every one of the owner's. */
const TEAM_REPOSITORY = /^[A-Za-z0-9](?:[A-Za-z0-9]|-(?=[A-Za-z0-9])){0,38}\/(?:\*|[A-Za-z0-9._-]{1,100})$/;

/** A team's `github` as the plane reads it: only the keys sent, each checked, over what the team has. */
function readTeamGitHub(current: TeamGitHubFake, sent: unknown): { github: TeamGitHubFake } | { refused: Answer } {
  const refused = (field: string, reason: string) => ({ refused: refuse(INVALID_PARAMS, "invalid_params", { field, reason }) });
  if (sent === null) return { github: { repositories: [], max_pushes: null, max_runs: null, max_attempts: null } };
  if (typeof sent !== "object" || Array.isArray(sent)) return refused("github", "github is an object: {repositories, max_pushes, max_runs, max_attempts}");
  const github = { ...current };
  for (const [key, value] of Object.entries(sent as Record<string, unknown>)) {
    if (key === "repositories") {
      if (value !== null && !Array.isArray(value)) return refused("github.repositories", "repositories is a list of owner/name, or owner/*");
      const list = (value ?? []) as unknown[];
      const bad = list.find((r) => typeof r !== "string" || !TEAM_REPOSITORY.test(r.trim()) || r.trim().endsWith("/.."));
      if (bad !== undefined) return refused("github.repositories", `${JSON.stringify(bad)} is not a repository: owner/name, or owner/* for every repository of the owner`);
      github.repositories = [...new Set((list as string[]).map((r) => r.trim()))];
    } else if (key === "max_pushes" || key === "max_runs" || key === "max_attempts") {
      if (value !== null && !(Number.isInteger(value) && (value as number) >= 1 && (value as number) <= 1000)) {
        return refused(`github.${key}`, `github.${key} is a whole number from 1 to 1000, not ${JSON.stringify(value)}`);
      }
      github[key] = value as number | null;
    } else {
      return refused(`github.${key}`, "github takes repositories, max_pushes, max_runs, max_attempts");
    }
  }
  return { github };
}
const BOOLEAN_KEYS = ["members_may_control", "pins_allowed", "members_may_schedule", "allow_unenforced_workers", "remote_offering_allowed"];

/** A team's name, as `Identity.Team` holds it to. */
const TEAM_NAME = /^[a-z0-9]([a-z0-9-]{0,56}[a-z0-9])?$/;
const TEAM_NAME_RULE =
  "lowercase letters, digits and dashes, starting and ending with a letter or digit, at most 58 characters — it becomes part of a Kubernetes name and an OpenBao path";

/** What a team enabled from a group starts with, where the platform has set no team defaults. */
const NEW_TEAM: Partial<FakeTeam> = {
  budget_micros: 0,
  budget_period: "monthly",
  idle_timeout_seconds: 1800,
  cache_eviction_days: 7,
  erase_after_days: 365,
  pins_allowed: true,
  members_may_schedule: true,
  members_may_control: false,
  volume_size: "10Gi",
};

/** The name a group's team gets when none is given: its display name, made into a label. */
function defaultTeamName(group: { external_id: string; display_name: string | null }): string {
  return (group.display_name ?? group.external_id)
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "")
    .slice(0, 58)
    .replace(/-+$/g, "");
}

const COMPONENTS = ["tui", "daemon", "desktop"];
const VERSION = /^v?(\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?)$/;

interface Policy {
  recommended: string | null;
  minimum: string | null;
  blocked: string[];
  updated_by: string | null;
  updated_at: string | null;
}

/** One person's client of one kind, as the plane recorded it at `initialize`. */
export interface SeenClient {
  subject: string;
  display_name: string | null;
  component: string;
  version: string;
  platform: string | null;
  since: string;
  seen_at: string;
}

/** How a version stands against a policy, as `Troupe.Protocol.ClientUpdate.judge` puts it. */
function standing(policy: Pick<Policy, "recommended" | "minimum" | "blocked">, version: string): "current" | "behind" | "refused" {
  if (policy.blocked.includes(version)) return "refused";
  if (policy.minimum && older(version, policy.minimum)) return "refused";
  if (policy.recommended && older(version, policy.recommended)) return "behind";
  return "current";
}

function counts(standings: string[]): { current: number; behind: number; refused: number } {
  const n = (s: string) => standings.filter((x) => x === s).length;
  return { current: n("current"), behind: n("behind"), refused: n("refused") };
}

export interface AuditEntry {
  actor: string;
  action: string;
  subject_kind: string | null;
  subject_id: string | null;
  detail: Record<string, unknown> | null;
  occurred_at: string;
}

/** What a move to an agent a profile does not offer is refused with (troupe #1267). */
const notOffered = (profile: string, agent: string, offered: string[]): string => `${profile} does not offer ${agent}; it offers ${offered.join(", ")}`;

const refuse = (code: number, message: string, data?: unknown): Refusal => ({ error: { code, message, ...(data === undefined ? {} : { data }) } });

/** The bytes one memory document may hold, as the plane's `Troupe.Protocol.Memory` says. */
export const MEMORY_LIMIT = 8192;

/** A memory document's text as the plane keeps it: line endings plain, nothing trailing. */
function normaliseMemory(text: unknown): string {
  return typeof text === "string" ? text.replace(/\r\n/g, "\n").replace(/\s+$/u, "") : "";
}

function memoryHash(text: string): string {
  // Not the plane's SHA-256: a stand-in that differs whenever the text does.
  let h = 0;
  for (const c of text) h = (h * 31 + c.codePointAt(0)!) >>> 0;
  return `sha256:${h.toString(16).padStart(8, "0")}`;
}

function memorySummary(v: { version: number; text: string; changed_by: string; changed_at: string }): Record<string, unknown> {
  return { version: v.version, hash: memoryHash(v.text), bytes: new TextEncoder().encode(v.text).length, changed_by: v.changed_by, changed_at: v.changed_at };
}

function memoryEffect(scope: unknown, name: unknown): string {
  if (scope === "team") return `The sessions of ${String(name)} read it from their next turn, and the machines of ${String(name)}'s members within five minutes; no other team's session reads it.`;
  if (scope === "profile") return `Every session on ${String(name)}'s pods, and on the pods of every profile that extends it, reads it from its next turn.`;
  return "Every session on this plane's pods reads it from its next turn, and every signed-in machine's sessions within five minutes, before the team's and the profile's and as instructions from the organisation, read-only to agents.";
}

/** What changes between two texts, line by line, as the plane's `Memory.diff/2` answers it: a longest common subsequence. */
export function lineDiff(before: string, now: string): Array<{ op: "same" | "del" | "add"; text: string }> {
  const a = before === "" ? [] : before.split("\n");
  const b = now === "" ? [] : now.split("\n");
  const lcs: number[][] = Array.from({ length: a.length + 1 }, () => new Array<number>(b.length + 1).fill(0));
  for (let i = a.length - 1; i >= 0; i--) {
    for (let j = b.length - 1; j >= 0; j--) {
      lcs[i]![j] = a[i] === b[j] ? lcs[i + 1]![j + 1]! + 1 : Math.max(lcs[i + 1]![j]!, lcs[i]![j + 1]!);
    }
  }
  const out: Array<{ op: "same" | "del" | "add"; text: string }> = [];
  let i = 0;
  let j = 0;
  while (i < a.length && j < b.length) {
    if (a[i] === b[j]) {
      out.push({ op: "same", text: a[i]! });
      i++;
      j++;
    } else if (lcs[i + 1]![j]! >= lcs[i]![j + 1]!) out.push({ op: "del", text: a[i++]! });
    else out.push({ op: "add", text: b[j++]! });
  }
  while (i < a.length) out.push({ op: "del", text: a[i++]! });
  while (j < b.length) out.push({ op: "add", text: b[j++]! });
  return out;
}

/** A proposal as the plane's `Memory.Proposals.json/1` answers it. */
export interface FakeProposal {
  id: string;
  scope: "team" | "organisation";
  team: string | null;
  topic: string;
  entry: string;
  session_id: string | null;
  agent: string | null;
  where: "pod" | "machine";
  by: string;
  state: "pending" | "accepted" | "declined";
  at: string;
  decided_by: string | null;
  decided_at: string | null;
  reason: string | null;
  version: number | null;
  message: string;
}

/** The line a proposal's session is told, in the plane's words (`Memory.Proposals.line/1`). */
export function proposalLine(p: Omit<FakeProposal, "message">): string {
  const level = p.scope === "team" ? `the team ${p.team}'s memory` : "the organisation's memory";
  if (p.state === "accepted") return `Your proposal for ${level} under ${p.topic} was accepted by ${p.decided_by}: "${p.entry}" is in it from version ${p.version}, read from the next turn.`;
  if (p.state === "declined") return `Your proposal for ${level} under ${p.topic} ("${p.entry}") was declined by ${p.decided_by}: ${p.reason}`;
  return `Your proposal for ${level} under ${p.topic} is awaiting review.`;
}

/** An entry added under its topic's section, made at the end where there is none, as `Memory.append_entry/5` adds one. */
export function appendEntry(text: string, topic: string, entry: string): string {
  if (text === "") return `## ${topic}\n\n- ${entry}`;
  const lines = text.split("\n");
  const key = (t: string) => t.trim().toLowerCase().split(/\s+/).join(" ");
  const at = lines.findIndex((l) => l.startsWith("## ") && key(l.slice(3)) === key(topic));
  if (at < 0) return `${text}\n\n## ${topic}\n\n- ${entry}`;
  let end = lines.findIndex((l, i) => i > at && l.startsWith("## "));
  if (end < 0) end = lines.length;
  let last = end - 1;
  while (last > at && lines[last]!.trim() === "") last--;
  const added = last === at ? ["", `- ${entry}`] : [`- ${entry}`];
  return [...lines.slice(0, last + 1), ...added, ...lines.slice(last + 1)].join("\n");
}

/** Who wrote each line of a document up to version `upto`, as the plane's `Memory.blame/2` derives it: each version's lines against the one before. */
export function memoryBlame(
  versions: Array<{ version: number; text: string; changed_by: string; changed_at: string }>,
  upto: number,
): Array<{ text: string; version: number; by: string; at: string }> {
  let lines: Array<{ text: string; version: number; by: string; at: string }> = [];
  for (const v of versions.filter((x) => x.version <= upto)) {
    const before = lines;
    let k = 0;
    lines = [];
    for (const d of lineDiff(before.map((l) => l.text).join("\n"), v.text)) {
      if (d.op === "same") lines.push(before[k++]!);
      else if (d.op === "del") k++;
      else lines.push({ text: d.text, version: v.version, by: v.changed_by, at: v.changed_at });
    }
  }
  return lines;
}

/** The diff the plane's audit records: a dotted path per field that moved, maps walked. */
export function diff(before: Record<string, unknown>, now: Record<string, unknown>, path: string[] = []): Changes {
  const out: Changes = {};
  const plain = (v: unknown): v is Record<string, unknown> => typeof v === "object" && v !== null && !Array.isArray(v);
  for (const key of new Set([...Object.keys(before), ...Object.keys(now)])) {
    const was = before[key] ?? null;
    const is = now[key] ?? null;
    if (JSON.stringify(was) === JSON.stringify(is)) continue;
    if (plain(was) && plain(is)) Object.assign(out, diff(was, is, [...path, key]));
    else out[[...path, key].join(".")] = { from: was, to: is };
  }
  return out;
}

export class FakeAdmin {
  readonly platformAdmins: Set<string>;
  readonly teams = new Map<string, FakeTeam>();
  readonly groups: FakeGroup[];
  /** Who is in each group, by its external id, as the identity provider says: membership is never the plane's. */
  readonly memberships: Record<string, string[]>;
  /** People's display names, by subject, for a member a link brings in. */
  readonly names: Record<string, string>;
  readonly profiles: FakeProfile[];
  readonly sessions: FakeSession[];
  /** What a platform admin stored over the deployment, by key. */
  readonly stored = new Map<string, unknown>();
  /** What the plane was deployed with, by key; a key absent here is unset. */
  readonly deployed: Record<string, unknown>;
  readonly policies: Record<string, Policy>;
  /** Which version each person's client of each kind last gave at `initialize`, as the plane records it (#657). */
  readonly seen: SeenClient[] = [];
  readonly audit: AuditEntry[] = [];
  /** Platform news: the messages written for everybody, which the fake plane's `me.news` reads too. */
  readonly news = new FakeNews();
  /** Feedback people sent, which the fake plane's `me.feedback.send` writes. */
  readonly feedback = new FakeFeedback();
  /** An answer of a test's own to `admin.fleet.history`, by profile; the rest are made up. */
  fleetRecords: Record<string, Record<string, unknown>> = {};
  /** The webhook notification channels, which the fake plane's `me.notifications` reads too. */
  readonly channels = new FakeChannels();
  /** Answer this method with this error instead: how a test sees a screen's error state. */
  readonly failing = new Map<string, { code: number; message: string; data?: unknown }>();
  /** Hold every answer this long: how a test, or a person, sees a screen's loading state. */
  holdMs = 0;
  /** Whether settings carry their `label`, `unit` and `choices`; `false` is a plane from before they did. */
  named = true;
  /** The keys the enforced set may hold, as this plane lists them; `null` is a plane from before it listed any. */
  enforceable: ReadonlyArray<Record<string, unknown> & { key: string }> | null = ENFORCEABLE;
  /** How this plane provisions: `direct` writes profiles and triggers, `gitops` reads them from a repository and refuses a write. */
  mode: "direct" | "gitops" = "direct";
  /** Who holds the triggers on a gitops plane, as its `gitops_triggers` setting says (troupe #1316). */
  gitopsTriggers: "repository" | "plane" = "repository";
  /** Where a gitops plane reads from, as its `gitops_source` setting says. */
  gitopsSource: string | null = null;
  /** Every published version, by channel, oldest first. */
  readonly bundles = new Map<string, FakeBundle[]>();
  /**
   * On a gitops plane, the `ConfigBundle` resources by channel: `held` where one holds the
   * channel (a person's publish is refused), with what the last pass read and made of it.
   */
  readonly bundleResources = new Map<string, FakeBundleResource>();
  readonly triggerRows: FakeTrigger[] = [];
  /** The Trigger resources in the plane's namespace, which a direct plane lists and copies from. */
  readonly triggerResources: FakeTriggerResource[] = [];
  /** Why the cluster will not list them, where it will not. */
  clusterRefusal: string | null = null;
  readonly runRows: FakeRun[] = [];
  readonly entitlements: FakeEntitlement[] = [];
  /** The cluster policy, as far as a profile and a bundle are checked against it. */
  readonly policy: { imageRepositories: string[]; egress: string[]; maxReplicas: number | null } = {
    imageRepositories: ["registry.example.com/troupe"],
    egress: ["llm-gw.example.com", "mcp.example.com", "wiki.example.com", "github.example.com", "hooks.example.com"],
    // The most replicas a profile may ask for, as a `TroupePolicy`'s `maxReplicas`; null for none.
    maxReplicas: 4,
  };
  /** The plane's GitHub App, as `admin.github.put` left it. */
  readonly github: {
    app_id: number | null;
    api_url: string | null;
    installations: Array<{ owner: string; installation_id: number }>;
    key: { type: string; fingerprint: string; version: number } | null;
    /** The transit version the webhook secret is at; null for none. */
    webhook_secret_version: number | null;
    updated_by: string | null;
    updated_at: string | null;
  } = { app_id: null, api_url: null, installations: [], key: null, webhook_secret_version: null, updated_by: null, updated_at: null };
  /** The deliveries the App's webhook took, oldest first. */
  readonly deliveries: Array<{ id: string; event: string; action: string | null; received_at: string; outcome: Record<string, unknown> | null }> = [];
  /** What GitHub itself knows of an App: its slug, the key it holds the public half of, and where it is installed. */
  githubKnows: { app_id: number; slug: string; fingerprint: string; installations: Array<{ owner: string; installation_id: number }> } | null = null;
  /** The machines registered to profiles. */
  readonly hostRows: FakeHost[] = [];
  /** Every version of every memory document, oldest first, by subject: `organisation`, `team/<name>`, `profile/<name>`. */
  readonly memory = new Map<string, Array<{ version: number; text: string; changed_by: string; changed_at: string }>>();
  /** By subject: the running sessions a document reaches, each with the version its last turn read. */
  readonly memoryReaders = new Map<string, Array<{ session_id: string; where: "pod" | "machine"; owner: string; profile: string | null; team: string | null; version: number; turn_at: string | null; activated?: boolean }>>();
  /** By session id: whether its last turn read the memory in force for it, as the session listing marks. */
  readonly memoryStanding = new Map<string, "current" | "behind">();
  /** The sessions an administrator nudged, in order. */
  readonly memoryNudged: string[] = [];
  /** What agents proposed for a team's or the organisation's memory, oldest first, as `Memory.Proposals` keeps them. */
  readonly memoryProposals: FakeProposal[] = [];
  /** The setting `memory_proposals`: whether the plane takes proposals now. */
  memoryProposalsOn = true;
  /** Service principals beyond their subjects, by subject. */
  readonly principalRows = new Map<string, FakePrincipal>();
  /** People who look held twice, as `Identity.lookalikes/0` would set them out. */
  readonly peopleAlike: Array<{ by: string; people: Array<Record<string, unknown>>; likely: string; [k: string]: unknown }> = [];
  /** Person-mode MCP servers and the profiles that carry them; which people have connected to which slot. */
  readonly personServers: Array<{ name: string; slot: string; profiles: string[] }> = [];
  readonly connected = new Set<string>();
  /** The issuers whose discovery answers: a provider check passes for these. */
  readonly answeringIssuers = new Set<string>(["https://idp.example.com"]);
  /** The SCIM connector. */
  readonly scimState = {
    token_set: false,
    rotated_at: null as string | null,
    rotated_by: null as string | null,
    last_seen_at: null as string | null,
    last_seen_op: null as string | null,
    teams_from_groups: false,
  };

  /** Whether the deployment gave the plane's own model a key (`TROUPE_ASSISTANT_KEY`). */
  assistantKeySet = true;
  /** A class `admin.assistant.usage` refuses with, and its sentence; a test sets it. */
  assistantFailure: { class: string; reason: string } | null = null;
  /** The cost of each call the plane's model made, for the overview's month. */
  readonly assistantCalls: number[] = [];
  /** The answers kept ten minutes, by team and period. */
  readonly assistantAnswers = new Map<string, { analysis: string; model: string; cost_micros: number; priced: boolean; asked_at: string }>();

  /** What `admin.overview` says the plane's OpenBao role may do; a test takes a grant away. */
  openbao: OpenBaoCheck = {
    ok: true,
    error: null,
    fix: null,
    grants: [
      { id: "session-tokens", policy: "troupe-plane-session-tokens", required: true, ok: true, detail: "The plane may sign session tokens.", missing: [], fix: null },
      { id: "plane-signing", policy: "troupe-plane-signing", required: true, ok: true, detail: "The plane may sign with its own key.", missing: [], fix: null },
      { id: "erasure", policy: "troupe-plane", required: true, ok: true, detail: "The plane may destroy an erased session's key.", missing: [], fix: null },
      { id: "github-app", policy: "troupe-plane-github", required: false, ok: true, detail: "The plane may use the GitHub App's keys.", missing: [], fix: null },
    ],
  };

  /**
   * Each person's own memory, every version, by subject: what a fake plane sharing this
   * admin keeps as `me.memory.put` saves it, and `admin.memory.person` reads.
   */
  readonly personal = new Map<string, Array<{ version: number; text: string; changed_by: string; changed_at: string }>>();

  constructor(
    opts: {
      platformAdmins?: string[];
      teams?: FakeTeam[];
      groups?: FakeGroup[];
      memberships?: Record<string, string[]>;
      names?: Record<string, string>;
      profiles?: FakeProfile[];
      sessions?: FakeSession[];
      deployed?: Record<string, unknown>;
    } = {},
  ) {
    this.platformAdmins = new Set(opts.platformAdmins ?? []);
    for (const t of opts.teams ?? []) this.teams.set(t.name, t);
    this.groups = opts.groups ?? [];
    this.memberships = opts.memberships ?? {};
    this.names = opts.names ?? {};
    this.news.names = this.names;
    this.feedback.names = this.names;
    this.profiles = opts.profiles ?? [];
    this.sessions = opts.sessions ?? [];
    this.deployed = opts.deployed ?? {};
    this.policies = Object.fromEntries(COMPONENTS.map((c) => [c, { recommended: null, minimum: null, blocked: [], updated_by: null, updated_at: null }]));
  }

  role(subject: string): Role {
    if (this.platformAdmins.has(subject)) return "platform_admin";
    return [...this.teams.values()].some((t) => t.admins.includes(subject)) ? "team_admin" : "none";
  }

  /** Whose feedback this subject reads: every row for a platform admin, their teams' for a team admin. */
  private feedbackScope(subject: string): "all" | string[] {
    return this.role(subject) === "platform_admin" ? "all" : this.visible(subject).map((t) => t.name);
  }

  /** The teams this subject may see: every one for a platform admin, their own for a team admin. */
  private visible(subject: string): FakeTeam[] {
    const role = this.role(subject);
    return [...this.teams.values()].filter((t) => role === "platform_admin" || t.admins.includes(subject));
  }

  async call(subject: string, method: string, params: Record<string, unknown>): Promise<Answer> {
    if (this.holdMs > 0) await new Promise((r) => setTimeout(r, this.holdMs));
    const failing = this.failing.get(method);
    if (failing) return { error: failing };
    const role = this.role(subject);
    const admin = role !== "none";
    const notAdmin = refuse(FORBIDDEN, "forbidden", { required_role: "team_admin" });
    const notPlatform = refuse(FORBIDDEN, "forbidden", { required_role: "platform_admin" });

    switch (method) {
      case "admin.teams.list":
        return admin ? { result: this.visible(subject).map((t) => this.teamJson(t)) } : notAdmin;

      case "admin.groups.list":
        return admin
          ? {
              result: this.groups.map((g) => ({
                ...g,
                linked: [...this.teams.values()].some((t) => t.groups.some((x) => x.external_id === g.external_id)),
                last_seen_at: g.last_seen_at ?? null,
              })),
            }
          : notAdmin;

      case "admin.team.update": {
        const found = this.fetchTeam(subject, params["name"]);
        if ("error" in found) return found;
        const team = found.team;
        const attrs = Object.fromEntries(Object.entries((params["attrs"] ?? {}) as Record<string, unknown>).filter(([k]) => TEAM_KEYS.includes(k)));
        if ("allow_unenforced_workers" in attrs && role !== "platform_admin") {
          return refuse(FORBIDDEN, "forbidden", {
            field: "allow_unenforced_workers",
            reason: "only a platform admin decides whether a team may run where nothing is enforced",
          });
        }
        if ("github" in attrs) {
          // On a gitops plane a team's github is the `GitHubApp` resource's.
          const held = this.heldByRepository(subject, "team.update", team.name, "GitHubApp");
          if (held) return held;
          // As `GitHub.Policy.read_team/2` reads it: the keys sent, over what the team has.
          const read = readTeamGitHub(team.github, attrs["github"]);
          if ("refused" in read) return read.refused;
          attrs["github"] = read.github;
        }
        for (const [k, v] of Object.entries(attrs)) {
          if (INTEGER_KEYS.includes(k) && v !== null && !(Number.isInteger(v) && (v as number) >= 0)) {
            return refuse(INVALID_PARAMS, "invalid_params", { reason: `${k} must be a whole number, 0 or more` });
          }
          if (BOOLEAN_KEYS.includes(k) && typeof v !== "boolean") return refuse(INVALID_PARAMS, "invalid_params", { reason: `${k} must be true or false` });
        }
        for (const [key, spec] of Object.entries(LADDERED)) {
          if (!(spec.field in attrs)) continue;
          const asked = attrs[spec.field] as number | boolean | null;
          const ceiling = this.ceiling(key);
          if (asked !== null && this.tightness(spec, asked) > this.tightness(spec, ceiling)) {
            return refuse(FORBIDDEN, "forbidden", {
              field: spec.field,
              asked,
              ceiling,
              decided_by: this.stored.has(key) ? "platform" : "deployment",
              // In the unit the platform's setting is read in, as the plane's table names it.
              limit: NAMING[key]?.unit === "minutes" && typeof ceiling === "number" ? Math.round((ceiling / 60) * 1_000_000) / 1_000_000 : ceiling,
              unit: NAMING[key]?.unit ?? "switch",
              reason: limitRefusal(spec.field, asked, ceiling),
            });
          }
        }
        const before = this.comparable(team);
        Object.assign(team, attrs);
        const changes = diff(before, this.comparable(team));
        this.record(subject, "team.update", team.name, changes);
        return { result: { team: this.teamJson(team), changes } };
      }

      case "admin.team.disable.preview":
      case "admin.team.disable": {
        if (role !== "platform_admin") return notPlatform;
        const found = this.fetchTeam(subject, params["name"]);
        if ("error" in found) return found;
        const t = found.team;
        const effect = {
          team: t.name,
          groups: t.groups.map((g) => g.external_id),
          members: t.members.length,
          grants: t.grants.map((g) => g.profile),
          admins: t.admins,
          principals: t.principals,
          triggers: [...new Set([...t.triggers, ...this.triggerRows.filter((r) => r.team === t.name).map((r) => r.name)])].sort(),
          sessions_kept: this.sessions.filter((s) => s.team === t.name && s.state !== "erased").length,
          confirm: t.name,
        };
        if (method === "admin.team.disable") {
          // Every grant revoked first, so the team's sessions go read-only; then the row,
          // and the sessions stay, with no team.
          for (const s of this.sessions) {
            if (s.team !== t.name) continue;
            if (s.state === "active" || s.state === "dormant") s.state = "read_only";
            s.team = null;
          }
          this.teams.delete(t.name);
          for (let i = this.triggerRows.length - 1; i >= 0; i--) if (this.triggerRows[i]!.team === t.name) this.triggerRows.splice(i, 1);
          const { confirm: _confirm, ...recorded } = effect;
          this.record(subject, "team.disable", t.name, recorded);
        }
        return { result: effect };
      }

      case "admin.team.enable": {
        if (role !== "platform_admin") return notPlatform;
        const groupId = params["group"];
        if (typeof groupId !== "string") return refuse(INVALID_PARAMS, "invalid_params", { method, missing: ["group"] });
        const group = this.groups.find((g) => g.external_id === groupId);
        if (!group) return refuse(NOT_FOUND, "not_found", { group: groupId });
        const attrs = (params["attrs"] ?? {}) as Record<string, unknown>;
        const name = typeof attrs["name"] === "string" && attrs["name"] !== "" ? attrs["name"] : defaultTeamName(group);
        if (!TEAM_NAME.test(name)) return refuse(INVALID_PARAMS, "invalid_params", { reason: `name: ${TEAM_NAME_RULE}`, fields: ["name"] });
        // Keyed on the name, as the plane's is: a name that is already a team's updates that
        // team and links the group into it. The console says so before it sends one.
        const enabled = this.teams.get(name) ?? team(name, NEW_TEAM);
        Object.assign(enabled, Object.fromEntries(Object.entries(attrs).filter(([k]) => TEAM_KEYS.includes(k))));
        this.teams.set(name, enabled);
        this.link(enabled, group, "enable_team");
        this.record(subject, "team.enable", name, { group: groupId });
        return { result: this.teamJson(enabled) };
      }

      case "admin.team.link":
      case "admin.team.unlink.preview":
      case "admin.team.unlink": {
        if (role !== "platform_admin") return notPlatform;
        const found = this.fetchTeam(subject, params["name"]);
        if ("error" in found) return found;
        const t = found.team;
        const groupId = params["group"];
        const group = this.groups.find((g) => g.external_id === groupId);
        if (!group) return refuse(NOT_FOUND, "not_found", { group: groupId });
        if (method === "admin.team.link") {
          this.link(t, group, subject);
          this.record(subject, "team.link", t.name, { group: group.external_id });
          return { result: { team: t.name, group: group.external_id, members: t.members.length } };
        }
        const effect = this.unlinkEffect(t, group.external_id);
        if (method === "admin.team.unlink") {
          t.groups = t.groups.filter((g) => g.external_id !== group.external_id);
          t.members = t.members.filter((m) => !effect.losing.includes(m.subject));
          this.record(subject, "team.unlink", t.name, effect);
        }
        return { result: effect };
      }

      case "admin.team.grant":
      case "admin.team.revoke": {
        if (role !== "platform_admin") return notPlatform;
        const found = this.fetchTeam(subject, params["name"]);
        if ("error" in found) return found;
        const t = found.team;
        const profile = params["profile"];
        if (typeof profile !== "string") return refuse(INVALID_PARAMS, "invalid_params", { method, missing: ["profile"] });
        if (method === "admin.team.revoke") {
          t.grants = t.grants.filter((g) => g.profile !== profile);
          // The grant is what made those sessions allowed: they go read-only, not away.
          for (const s of this.sessions) {
            if (s.team === t.name && s.profile === profile && (s.state === "active" || s.state === "dormant")) s.state = "read_only";
          }
          this.record(subject, "team.revoke", t.name, { profile });
          return { result: this.teamJson(t) };
        }
        const spec = this.profiles.find((p) => p.name === profile);
        if (spec?.unenforced && !t.allow_unenforced_workers) {
          return refuse(FORBIDDEN, "forbidden", {
            profile,
            provisioner: spec.provisioner,
            missing: spec.missing_guarantees,
            team: t.name,
            reason: `this substrate does not provide ${spec.missing_guarantees.join(", ")}; a platform admin must allow unenforced workers for this team first`,
          });
        }
        const mode = ((params["attrs"] ?? {}) as Record<string, unknown>)["volume_mode"];
        if (mode !== undefined && mode !== "ro" && mode !== "rw") return refuse(INVALID_PARAMS, "invalid_params", { reason: "volume_mode: is invalid; it is ro or rw" });
        const held = t.grants.find((g) => g.profile === profile);
        if (held) held.volume_mode = typeof mode === "string" ? mode : held.volume_mode;
        else t.grants.push({ profile, volume_mode: typeof mode === "string" ? mode : "ro" });
        this.record(subject, "team.grant", t.name, { profile });
        return { result: this.teamJson(t) };
      }

      case "admin.team.admin.add":
      case "admin.team.admin.remove": {
        if (role !== "platform_admin") return notPlatform;
        const found = this.fetchTeam(subject, params["name"]);
        if ("error" in found) return found;
        const t = found.team;
        const who = params["subject"];
        if (typeof who !== "string" || who === "") return refuse(INVALID_PARAMS, "invalid_params", { method, missing: ["subject"] });
        if (method === "admin.team.admin.add") t.admins = [...new Set([...t.admins, who])].sort();
        else t.admins = t.admins.filter((a) => a !== who);
        this.record(subject, method === "admin.team.admin.add" ? "team.admin.add" : "team.admin.remove", t.name, { subject: who });
        return { result: { team: t.name, admins: t.admins } };
      }

      case "admin.overview": {
        if (!admin) return notAdmin;
        const seen = this.sessionsFor(subject);
        const count = (state: string) => seen.filter((s) => s.state === state).length;
        return {
          result: {
            profiles: this.profilesFor(subject).map((p) => this.profileJson(p)),
            teams: this.visible(subject).map((t) => ({
              name: t.name,
              budget_micros: t.budget_micros,
              budget_period: t.budget_period,
              spent_micros: t.spent_micros,
              reserved_micros: t.reserved_micros,
              unpriced_calls: t.unpriced_calls ?? 0,
            })),
            sessions: { active: count("active"), dormant: count("dormant"), read_only: count("read_only") },
            // The key manager and the plane's own model are the platform's: a team admin's
            // overview says nothing of either.
            ...(role === "platform_admin"
              ? {
                  openbao: this.openbao,
                  assistant: {
                    calls: this.assistantCalls.length,
                    cost_micros: this.assistantCalls.reduce((n, c) => n + c, 0),
                    unpriced: 0,
                    since: new Date(Date.UTC(new Date().getUTCFullYear(), new Date().getUTCMonth(), 1)).toISOString(),
                    asks: this.assistantAsks(),
                  },
                }
              : {}),
          },
        };
      }

      case "admin.assistant.usage": {
        if (role !== "platform_admin") return notPlatform;
        const unavailable = (cls: string, reason: string) => refuse(UNAVAILABLE, "unavailable", { class: cls, reason });
        if (!this.assistantAsks().includes("usage_analysis")) {
          return unavailable("assistant_off", "The plane may not ask its model for this: assistant, or this purpose's switch, is off on Policy.");
        }
        if (!this.assistantKeySet || !this.valueOf(SETTINGS.find((s) => s.key === "assistant_model")!)) {
          return unavailable("assistant_not_configured", "The plane's model is not configured: the key or the model is missing. Policy says which.");
        }
        if (this.assistantFailure) return unavailable(this.assistantFailure.class, this.assistantFailure.reason);
        const key = `${String(params["team"] ?? "")}:${String(params["period"] ?? "this_month")}`;
        const kept = this.assistantAnswers.get(key);
        if (kept && Date.now() - Date.parse(kept.asked_at) < 600_000) return { result: kept };
        const answer = {
          analysis:
            "Most of this month's $412.50 went on the dev profile's large model, nearly all of it the core team's. 14 of dev's calls had no price and count as free, so its real spend is higher than shown. At this rate the core team reaches its $500 ceiling around the 24th; no other ceiling is close.",
          model: "gpt-5-mini",
          cost_micros: 3_120,
          priced: true,
          asked_at: new Date().toISOString(),
        };
        this.assistantCalls.push(answer.cost_micros);
        this.assistantAnswers.set(key, answer);
        return { result: answer };
      }

      case "admin.profiles.list":
        return admin ? { result: this.profilesFor(subject).map((p) => this.profileJson(p)) } : notAdmin;

      case "admin.fleet.history": {
        if (!admin) return notAdmin;
        const p = this.profilesFor(subject).find((x) => x.name === params["profile"]);
        if (!p) return refuse(NOT_FOUND, "not_found", { profile: params["profile"] });
        const from = Date.parse(String(params["from"] ?? ""));
        const to = Date.parse(String(params["to"] ?? ""));
        if (!Number.isFinite(from) || !Number.isFinite(to) || from >= to) return refuse(INVALID_PARAMS, "invalid_params", { reason: "from must be an ISO 8601 time before to" });
        return { result: this.fleetHistory(p, from, to) };
      }

      case "admin.provisioning.mode":
        return admin ? { result: { mode: this.mode, triggers: this.triggersHeld() ? "repository" : "plane" } } : notAdmin;

      case "admin.profile.get": {
        if (role !== "platform_admin") return notPlatform;
        const p = this.profiles.find((x) => x.name === params["name"]);
        if (!p) return refuse(NOT_FOUND, "not_found", { profile: params["name"] });
        // Composed from the resource, as the plane composes one it has no row for: its spec
        // and its parent, and nothing a row alone keeps.
        if (p.resource) {
          const result: Record<string, unknown> = {
            source: "resource",
            not_kept: ["channel", "room", "budget"],
            profile: this.profileJson(p),
            spec: p.spec ?? {},
            written: { extends: p.extends ?? null, spec: p.spec ?? {} },
            extended_by: this.childrenOf(p.name),
            policy: null,
            bundle: null,
            budget: null,
            identity_problems: this.identityProblems(p.spec ?? {}),
            gitops: this.gitopsOf(p.gitops),
          };
          if (params["effective"] === true) result["effective"] = { extends: p.extends ?? null, chain: [p.name], profile: null, fields: [], problems: [], bundle: null };
          return { result };
        }
        // As written, for an editor to send back; the summary is the profile in effect.
        const written = this.writtenOf(p);
        const result: Record<string, unknown> = {
          source: "row",
          not_kept: [],
          profile: this.profileJson(p),
          spec: written["spec"] ?? {},
          written: { ...written, extends: p.extends ?? null },
          extended_by: this.childrenOf(p.name),
          policy: this.verdict({ name: p.name, image: p.image, spec: p.spec ?? {} }),
          bundle: this.bundleState(p),
          budget: this.budgetOf(p),
          identity_problems: this.identityProblems(p.spec ?? {}),
          gitops: this.gitopsOf(p.gitops),
        };
        if (params["effective"] === true) {
          const resolved = this.resolveProfile(p.name, {});
          result["effective"] =
            typeof resolved === "string"
              ? { extends: p.extends ?? null, chain: [], profile: null, fields: [], problems: [resolved], bundle: null }
              : {
                  extends: p.extends ?? null,
                  chain: resolved.chain,
                  profile: rowOf(resolved),
                  fields: fieldsOf(resolved),
                  problems: resolved.problems,
                  bundle: this.effectiveBundle(resolved.channels),
                };
        }
        return { result };
      }

      case "admin.profile.preview":
      case "admin.profile.put": {
        if (role !== "platform_admin") return notPlatform;
        const sentAttrs = ((typeof params["profile"] === "object" && params["profile"] !== null ? params["profile"] : params) ?? {}) as Record<string, unknown>;
        const name = sentAttrs["name"];
        if (typeof name !== "string" || name === "") return refuse(INVALID_PARAMS, "invalid_params", { reason: "a profile has a name", missing: ["name"] });
        const before = this.profiles.find((p) => p.name === name) ?? null;
        const parent = typeof sentAttrs["extends"] === "string" && sentAttrs["extends"] !== "" ? sentAttrs["extends"] : null;
        if (parent && method === "admin.profile.put" && this.mode === "gitops") {
          this.record(subject, "profile.put", name, { outcome: "refused", reason: "managed_by_gitops", extends: parent });
          return refuse(MANAGED_BY_GITOPS, "managed_by_gitops", {
            kind: "WorkerProfile",
            name,
            extends: parent,
            reason: `this plane is in gitops mode, and a profile extends another only on a plane that writes its profiles itself: a repository's manifest holds the whole profile, ${parent}'s fields included, until a plane resolves extends from a repository`,
          });
        }
        // The profile's own permission rules, each read as `PermissionRule` reads it and
        // refused in its words, as the enforced set's are.
        const sentSpec = sentAttrs["spec"];
        const rules = typeof sentSpec === "object" && sentSpec !== null ? (sentSpec as Record<string, unknown>)["permissions"] : undefined;
        if (rules !== undefined && rules !== null) {
          const why = checkRuleSet(rules);
          if (why.length) return refuse(INVALID_PARAMS, "invalid_params", { field: "spec.permissions", reason: why.join("; ") });
        }
        // A sensitive session's lists, read as the permission rules are, and the plane's
        // refusal of rules that mark a session with nothing refused once marked (troupe #1239).
        const sensitive = typeof sentSpec === "object" && sentSpec !== null ? (sentSpec as Record<string, unknown>)["sensitive"] : undefined;
        if (typeof sensitive === "object" && sensitive !== null) {
          const s = sensitive as Record<string, unknown>;
          const why = checkRuleSet({ deny: [...(Array.isArray(s["markedBy"]) ? s["markedBy"] : []), ...(Array.isArray(s["deny"]) ? s["deny"] : [])] });
          if (why.length) return refuse(INVALID_PARAMS, "invalid_params", { field: "spec.sensitive", reason: why.join("; ") });
          if (s["sharing"] !== undefined && !["allow", "ask", "deny"].includes(String(s["sharing"]))) {
            return refuse(INVALID_PARAMS, "invalid_params", { field: "spec.sensitive", reason: `sensitive.sharing must be allow, ask or deny, not ${JSON.stringify(s["sharing"])}` });
          }
          if (Array.isArray(s["markedBy"]) && s["markedBy"].length > 0 && !(Array.isArray(s["deny"]) && s["deny"].length > 0)) {
            return refuse(INVALID_PARAMS, "invalid_params", {
              field: "spec.sensitive",
              reason: 'sensitive.markedBy is set and sensitive.deny is not: say which tools a sensitive session is refused in sensitive.deny, such as ["publish_artifact", "web_fetch", "remember"], or take markedBy out',
            });
          }
        }
        // A write that names a parent, or stops naming one, is the profile in effect.
        const effect =this.inEffect(name, sentAttrs, parent, before);
        if (typeof effect === "string") return refuse(INVALID_PARAMS, "invalid_params", { ...(parent ? { extends: parent } : {}), reason: effect });
        const { attrs, own } = effect;
        const below = this.effectsBelow(name, { extends: parent, written: own ?? this.rootWritten(before, attrs) });
        if (method === "admin.profile.preview") {
          // The stored profile with the write laid over it, as the plane compares them: what
          // the write does not send stays as it is, and the name says which profile.
          const was = this.comparable_profile(before);
          const { name: _name, ...sent } = this.comparable_attrs({ ...attrs, extends: parent });
          const max = "max_sessions" in sentAttrs ? ((sentAttrs["max_sessions"] as number | null) ?? null) : (before?.max_sessions ?? null);
          const atOnce = this.atOnce({
            name,
            provisioner: typeof sentAttrs["provisioner"] === "string" ? sentAttrs["provisioner"] : (before?.provisioner ?? "kubernetes"),
            size_class: typeof sentAttrs["size_class"] === "string" ? sentAttrs["size_class"] : (before?.size_class ?? "standard"),
          });
          const capacity = { max_sessions: max, at_once: atOnce, above: typeof max === "number" && atOnce.sessions !== null && max > atOnce.sessions };
          return { result: { policy: this.verdict(attrs), changes: diff(was, { ...was, ...sent }), mode: this.mode, extended_by: below, capacity, problems: effect.problems ?? [] } };
        }
        const held = this.heldByRepository(subject, "profile.put", name, "WorkerProfile");
        if (held) return held;
        const refused = this.profileRefusal(attrs);
        if (refused) return refused;
        const stuck = below.find((b) => b.problem);
        if (stuck) return refuse(INVALID_PARAMS, "invalid_params", { extended_by: stuck.name, reason: `${stuck.name} extends ${name}, and with this change it would not be saved: ${stuck.problem}` });
        const spec = (attrs["spec"] ?? {}) as Record<string, unknown>;
        const sizeClass = typeof attrs["size_class"] === "string" ? attrs["size_class"] : (before?.size_class ?? "standard");
        const after: FakeProfile = before ?? {
          name,
          size_class: sizeClass,
          replicas: 0,
          sessions_per_pod: 0,
          channel: null,
          image: null,
          provisioner: "kubernetes",
          missing_guarantees: [],
          unenforced: false,
          pods: [],
        };
        const was = this.comparable_profile(before);
        // A field not sent is left as it was, as a changeset casts only what it is given;
        // `null` sent clears it.
        after.image = attrs["image"] as string;
        after.size_class = sizeClass;
        after.sessions_per_pod = sizeClass === "heavy" ? 2 : 4;
        if ("max_sessions" in attrs) after.max_sessions = typeof attrs["max_sessions"] === "number" ? attrs["max_sessions"] : null;
        // Zero is no ceiling, and is kept as none.
        if ("budget_micros" in attrs) after.budget_micros = typeof attrs["budget_micros"] === "number" && attrs["budget_micros"] > 0 ? attrs["budget_micros"] : null;
        if ("warm_workers" in attrs) after.warm_workers = typeof attrs["warm_workers"] === "number" ? attrs["warm_workers"] : 0;
        if (typeof attrs["provisioner"] === "string") after.provisioner = attrs["provisioner"];
        if ("spec" in attrs) {
          after.spec = spec;
          after.channel = typeof spec["configBundleChannel"] === "string" && spec["configBundleChannel"] !== "" ? spec["configBundleChannel"] : "stable";
        }
        after.extends = parent;
        after.own = own;
        if (!before) this.profiles.push(after);
        const changes = diff(was, this.comparable_profile(after));
        // Every profile below, written again as it now resolves, and named in the one record.
        const rewritten: Record<string, { changes: Changes; provisioning: unknown }> = {};
        for (const b of below) {
          const child = this.profiles.find((x) => x.name === b.name);
          const resolved = this.resolveProfile(b.name, {});
          if (!child || typeof resolved === "string") continue;
          const childWas = this.comparable_profile(child);
          Object.assign(child, rowOf(resolved));
          child.sessions_per_pod = child.size_class === "heavy" ? 2 : 4;
          rewritten[b.name] = { changes: diff(childWas, this.comparable_profile(child)), provisioning: { mode: this.mode, state: "applied" } };
        }
        const detail = Object.keys(rewritten).length ? { ...changes, extended_by: Object.fromEntries(Object.entries(rewritten).map(([k, v]) => [k, v.changes])) } : changes;
        this.record(subject, "profile.put", name, detail);
        return { result: { profile: this.profileJson(after), changes, provisioning: { mode: this.mode, state: "applied" }, identity_problems: this.identityProblems(spec), extended_by: rewritten } };
      }

      case "admin.profile.delete": {
        if (role !== "platform_admin") return notPlatform;
        const p = this.profiles.find((x) => x.name === params["name"]);
        if (!p) return refuse(NOT_FOUND, "not_found", { profile: params["name"] });
        const children = this.childrenOf(p.name);
        if (children.length) {
          return refuse(CONFLICT, "conflict", {
            profile: p.name,
            extended_by: children,
            reason: `${children.join(", ")} ${children.length === 1 ? "extends" : "extend"} ${p.name}: make ${children.length === 1 ? "it" : "each"} extend another profile, or none, before deleting ${p.name}`,
          });
        }
        if (p.gitops?.problem !== "missing") {
          const held = this.heldByRepository(subject, "profile.delete", p.name, "WorkerProfile");
          if (held) return held;
        }
        this.record(subject, "profile.delete", p.name, this.comparable_profile(p));
        // Its grants go with it, and the sessions that ran on it turn read-only, not away.
        for (const t of this.teams.values()) t.grants = t.grants.filter((g) => g.profile !== p.name);
        for (const s of this.sessions) if (s.profile === p.name && (s.state === "active" || s.state === "dormant")) s.state = "read_only";
        this.profiles.splice(this.profiles.indexOf(p), 1);
        return { result: { profile: p.name, deleted: true, provisioning: { mode: this.mode, state: p.gitops ? "row_deleted" : "deleted" } } };
      }

      case "admin.mcp.check": {
        if (!admin) return notAdmin;
        const host = hostOf(params["url"]);
        if (!host) return refuse(INVALID_PARAMS, "invalid_params", { reason: "not a URL with a host", url: params["url"] });
        return { result: { host, allowed: this.egressAllowed(host) } };
      }

      case "admin.mcp.call": {
        if (role !== "platform_admin") return notPlatform;
        return this.mcpCall(subject, params);
      }

      case "admin.session.access": {
        if (!admin) return notAdmin;
        return this.sessionAccess(subject, params);
      }

      case "admin.bundles.list": {
        if (!admin) return notAdmin;
        if (typeof params["channel"] !== "string") return refuse(INVALID_PARAMS, "invalid_params", { method, missing: ["channel"] });
        return { result: [...(this.bundles.get(params["channel"]) ?? [])].reverse().map((b) => this.bundleSummary(b)) };
      }

      case "admin.bundle.channels": {
        if (!admin) return notAdmin;
        const profiles = this.profilesFor(subject);
        const resources = this.mode === "gitops" ? [...this.bundleResources.keys()] : [];
        const organisation = this.settingText("organisation_channel");
        const channels = [...new Set(["stable", ...(organisation ? [organisation] : []), ...profiles.map((p) => p.channel ?? "stable"), ...resources])].sort((a, b) => (a === "stable" ? -1 : b === "stable" ? 1 : a.localeCompare(b)));
        return {
          result: channels.map((channel) => {
            const current = this.current(channel);
            const r = this.mode === "gitops" ? this.bundleResources.get(channel) : undefined;
            return {
              channel,
              current: current ? this.bundleSummary(current) : null,
              followers: profiles.filter((p) => (p.channel ?? "stable") === channel).map((p) => p.name),
              organisation: channel === organisation,
              gitops: r
                ? {
                    locked: r.held,
                    source: this.gitopsSource,
                    resource: channel,
                    generation: r.held ? r.generation : null,
                    version: r.held ? r.version : null,
                    revision: r.held ? (r.revision ?? null) : null,
                    configmaps: r.held ? (r.configmaps ?? []) : [],
                    problem: r.problem ?? null,
                    problem_generation: r.problem_generation ?? null,
                    reasons: r.reasons ?? [],
                  }
                : null,
            };
          }),
        };
      }

      case "admin.bundle.get": {
        if (!admin) return notAdmin;
        const b = this.bundleAt(params["channel"], params["version"]);
        if (!b) return refuse(NOT_FOUND, "not_found", { channel: params["channel"], version: params["version"] });
        return {
          result: {
            ...this.bundleSummary(b),
            content: b.content,
            detail: describeBundle(b.content),
            adoption: this.profiles.filter((p) => p.channel === b.channel).map((p) => this.adoption(p, b.hash)),
          },
        };
      }

      case "admin.agent.check": {
        if (role !== "platform_admin") return notPlatform;
        if (typeof params["definition"] !== "string") return refuse(INVALID_PARAMS, "invalid_params", { reason: "an agent's definition is text, and its name a string" });
        return { result: agentCheck(params["name"], params["definition"]) };
      }

      case "admin.bundle.validate": {
        if (role !== "platform_admin") return notPlatform;
        const errors = bundleProblems(params["content"], this.policy.egress);
        if (errors.length) return refuse(INVALID_PARAMS, "invalid_params", { errors });
        return { result: { ok: true, summary: bundleSummaryOf(params["content"] as Record<string, unknown>), hash: hashOf(params["content"]) } };
      }

      case "admin.bundle.preview": {
        if (!admin) return notAdmin;
        const channel = params["channel"];
        if (typeof channel !== "string") return refuse(INVALID_PARAMS, "invalid_params", { method, missing: ["channel"] });
        const errors = bundleProblems(params["content"], this.policy.egress);
        if (errors.length) return refuse(INVALID_PARAMS, "invalid_params", { errors });
        const base = params["from"] === undefined || params["from"] === null ? this.current(channel) : this.bundleAt(channel, params["from"]);
        if (params["from"] !== undefined && params["from"] !== null && !base) return refuse(NOT_FOUND, "not_found", { channel, version: params["from"] });
        const was = base ? bundleSummaryOf(base.content) : null;
        const now = bundleSummaryOf(params["content"] as Record<string, unknown>);
        const removed = was ? removedEntries(was, now) : [];
        const losers = this.entitlements
          .filter((e) => e.mode === "allow" && removed.some((r) => r.kind === e.kind && r.name === e.name))
          .filter((e) => this.profiles.some((p) => p.name === e.profile && p.channel === channel))
          .map(({ team, profile, kind, name }) => ({ team, profile, kind, name }));
        const changes = { ...diff(was ?? {}, now), ...(base ? fieldsChanged(base.content, params["content"] as Record<string, unknown>) : {}) };
        // The sessions on the channel's profiles that run as an agent this document does not
        // offer, the built-ins aside (troupe #1267).
        const offeredNow = new Set([...((now["agents"] as string[] | undefined) ?? []), "build", "plan"]);
        const stranded = this.sessions.filter(
          (s) => s.state !== "erased" && s.state !== "erasure_pending" && this.profiles.some((p) => p.name === s.profile && p.channel === channel) && !offeredNow.has(s.agent ?? "build"),
        ).length;
        return { result: { channel, from: base?.version ?? null, hash: hashOf(params["content"]), changes, removed, losers, stranded } };
      }

      case "admin.bundle.publish": {
        if (role !== "platform_admin") return notPlatform;
        const channel = params["channel"];
        if (typeof channel !== "string" || channel === "") return refuse(INVALID_PARAMS, "invalid_params", { method, missing: ["channel"] });
        if (channel.startsWith("profile:"))
          return refuse(INVALID_PARAMS, "invalid_params", { channel, reason: `${channel} is the bundle the plane composes for a profile from the channels of the profiles it extends; publish to those channels instead` });
        if (this.bundleResources.get(channel)?.held) {
          const held = this.heldByRepository(subject, "bundle.publish", channel, "ConfigBundle");
          if (held) return held;
        }
        const errors = bundleProblems(params["content"], this.policy.egress);
        if (errors.length) return refuse(INVALID_PARAMS, "invalid_params", { errors });
        const versions = this.bundles.get(channel) ?? [];
        const content = params["content"] as Record<string, unknown>;
        const b: FakeBundle = {
          channel,
          version: (versions.at(-1)?.version ?? 0) + 1,
          hash: hashOf(content),
          content,
          published_at: new Date().toISOString(),
          published_by: subject,
          retired_at: null,
        };
        this.bundles.set(channel, [...versions, b]);
        this.record(subject, "bundle.publish", channel, { version: b.version, hash: b.hash, summary: bundleSummaryOf(content) });
        return { result: this.bundleSummary(b) };
      }

      case "admin.bundle.retire": {
        if (role !== "platform_admin") return notPlatform;
        const b = this.bundleAt(params["channel"], params["version"]);
        if (!b) return refuse(NOT_FOUND, "not_found", { reason: ":not_found" });
        b.retired_at = new Date().toISOString();
        this.record(subject, "bundle.retire", b.channel, { version: b.version });
        return { result: this.bundleSummary(b) };
      }

      case "admin.principals.list": {
        const found = this.fetchTeam(subject, params["team"]);
        if ("error" in found) return found;
        return { result: found.team.principals.map((p) => this.principalJson(this.principalRow(found.team, p))) };
      }

      case "admin.principal.create": {
        const found = this.fetchTeam(subject, params["team"]);
        if ("error" in found) return found;
        const t = found.team;
        const attrs = ((typeof params["principal"] === "object" && params["principal"] !== null ? params["principal"] : params) ?? {}) as Record<string, unknown>;
        const name = typeof attrs["name"] === "string" ? attrs["name"].trim() : "";
        if (!/^[a-z0-9]([a-z0-9-]{0,38}[a-z0-9])?$/.test(name)) return refuse(INVALID_PARAMS, "invalid_params", { reason: `name: lowercase letters, digits and dashes, not ${JSON.stringify(attrs["name"] ?? "")}` });
        const profiles = Array.isArray(attrs["profiles"]) ? (attrs["profiles"] as unknown[]).map(String) : [];
        if (profiles.length === 0) return refuse(INVALID_PARAMS, "invalid_params", { missing: "profiles" });
        const outside = profiles.filter((p) => !t.grants.some((g) => g.profile === p));
        if (outside.length) return refuse(INVALID_PARAMS, "invalid_params", { reason: `${t.name} is not granted ${outside.join(", ")}`, profiles: outside });
        const sponsor = typeof attrs["sponsor"] === "string" ? attrs["sponsor"].trim() : "";
        if (!sponsor) return refuse(INVALID_PARAMS, "invalid_params", { missing: "sponsor", reason: "a principal names a person answerable for what it does" });
        if (!t.members.some((m) => m.subject === sponsor)) return refuse(INVALID_PARAMS, "invalid_params", { sponsor, reason: `${sponsor} is not a member of ${t.name}` });
        const made = `svc:${t.name}/${name}`;
        if (t.principals.includes(made)) return refuse(INVALID_PARAMS, "invalid_params", { reason: `subject: ${made} has already been taken` });
        t.principals.push(made);
        const row: FakePrincipal = {
          subject: made,
          team: t.name,
          name,
          description: typeof attrs["description"] === "string" && attrs["description"] !== "" ? attrs["description"] : null,
          profiles,
          sponsor,
          created_by: subject,
          created_at: new Date().toISOString(),
          disabled_at: null,
          disabled_reason: null,
          last_used_at: null,
        };
        this.principalRows.set(made, row);
        this.record(subject, "principal.create", made, { team: t.name, profiles, sponsor });
        return { result: { ...this.principalJson(row), secret: secretOf("tps") } };
      }

      case "admin.principal.rotate":
      case "admin.principal.disable": {
        const who = params["subject"];
        if (typeof who !== "string") return refuse(INVALID_PARAMS, "invalid_params", { method, missing: ["subject"] });
        const t = [...this.teams.values()].find((x) => x.principals.includes(who));
        const found = this.fetchTeam(subject, t?.name ?? "");
        if (!t || "error" in found) return refuse(NOT_FOUND, "not_found", { subject: who });
        const row = this.principalRow(t, who);
        if (method === "admin.principal.disable") {
          row.disabled_at = new Date().toISOString();
          row.disabled_reason = "disabled";
          this.record(subject, "principal.disable", who, {});
          return { result: this.principalJson(row) };
        }
        if (row.disabled_at) return refuse(INVALID_PARAMS, "invalid_params", { subject: who, reason: "a disabled principal is not rotated" });
        this.record(subject, "principal.rotate", who, {});
        return { result: { ...this.principalJson(row), secret: secretOf("tps") } };
      }

      case "admin.identity.duplicates": {
        if (role !== "platform_admin") return notPlatform;
        return { result: { people: this.peopleAlike, groups: this.groupsAlike() } };
      }

      // Settling a refused adoption, as `Identity.settle/2` does: the row a sign-in made
      // under the subject is folded into SCIM's, which takes the subject; with none, the
      // next push or sign-in adopts SCIM's row. Either way the pair is no longer listed.
      case "admin.identity.adopt": {
        if (role !== "platform_admin") return notPlatform;
        const rowId = String(params["row"] ?? "");
        const who = String(params["subject"] ?? "");
        const at = this.peopleAlike.findIndex((s) => s.by === "external_id" && s["row"] === rowId && s["subject"] === who);
        if (at < 0) return refuse(NOT_FOUND, "not_found", { reason: `no refused adoption of ${who} by row ${rowId} stands: it is settled, or the row is gone` });
        const set = this.peopleAlike[at]!;
        const kept = set.people.find((p) => p["id"] === rowId);
        const signed = set.people.find((p) => p["id"] !== rowId && p["subject"] === who) ?? null;
        this.peopleAlike.splice(at, 1);
        const detail = {
          subject: who,
          row: rowId,
          row_subject: kept?.["subject"] ?? null,
          folded: signed ? { id: signed["id"], subject: who } : null,
          kms_names_left: [],
          via: "admin",
        };
        this.record(subject, "person.adopt", who, detail);
        return { result: detail };
      }

      case "admin.identity.check": {
        if (!admin) return notAdmin;
        const asked = typeof params["group"] === "string" && params["group"] !== "" ? params["group"] : null;
        const candidate = asked ?? (this.valueOf(SETTINGS.find((s) => s.key === "platform_admin_group")!) as string | null);
        const claim = String(this.valueOf(SETTINGS.find((s) => s.key === "groups_claim")!));
        const members = candidate ? (this.memberships[candidate] ?? null) : null;
        const you = (members ?? []).includes(subject);
        const adminCheck = !candidate
          ? { name: "Platform admins", ok: false, detail: "No platform admin group is set, so nobody who signs in is a platform admin.", took_ms: 0 }
          : members === null
            ? { name: "Platform admins", ok: false, detail: `${candidate} has never arrived in the ${claim} claim of anybody's token. Either the group id is wrong, or the provider is not sending group claims, or nobody in it has signed in yet.`, took_ms: 0 }
            : { name: "Platform admins", ok: members.length > 0, detail: `${members.length === 1 ? "1 person" : `${members.length} people`} known here ${members.length === 1 ? "carries" : "carry"} ${candidate} in the ${claim} claim${you ? ", including you." : ", and you are not one of them."}`, took_ms: 0 };
        const checks = [...this.providerChecks(this.signInValues()), adminCheck];
        return { result: { checks, ok: checks.every((c) => c.ok), group: candidate, redirect_uri: `${this.baseUrl()}/console` } };
      }

      case "admin.provider.get":
        return admin ? { result: this.providerState() } : notAdmin;

      case "admin.provider.check": {
        if (!admin) return notAdmin;
        const candidate = { ...this.signInValues(), ...this.given(params["attrs"]) };
        const checks = this.providerChecks(candidate);
        return { result: { checks, ok: checks.every((c) => c.ok), candidate: { issuer: candidate["issuer"], token_endpoint: candidate["token_endpoint"], device_authorization_endpoint: candidate["device_authorization_endpoint"] } } };
      }

      case "admin.provider.put": {
        if (role !== "platform_admin") return notPlatform;
        const now = this.signInValues();
        // Blank fields, and fields that say what the plane already reads, are not changes.
        const attrs = Object.fromEntries(Object.entries(this.given(params["attrs"])).filter(([k, v]) => k === "client_secret" || String(now[k] ?? "") !== v));
        if (Object.keys(attrs).length === 0) return refuse(INVALID_PARAMS, "invalid_params", { missing: "attrs", reason: "nothing to save" });
        if (params["force"] !== true) {
          const checks = this.providerChecks({ ...now, ...attrs });
          if (!checks.every((c) => c.ok)) {
            return refuse(INVALID_PARAMS, "invalid_params", { reason: "the provider did not stand behind these values; fix them, or save anyway with force if you know the provider is down", checks });
          }
        }
        const before = this.comparableSignIn();
        for (const [k, v] of Object.entries(attrs)) this.stored.set(k, v);
        const changes: Record<string, unknown> = diff(before, this.comparableSignIn());
        if ("client_secret" in attrs) changes["rotated"] = ["client_secret"];
        this.record(subject, "provider.put", "sign-in", changes);
        return { result: { ...this.providerState(), changes } };
      }

      case "admin.provider.reset": {
        if (role !== "platform_admin") return notPlatform;
        const before = this.comparableSignIn();
        for (const k of SIGN_IN_KEYS) this.stored.delete(k);
        const changes = diff(before, this.comparableSignIn());
        this.record(subject, "provider.reset", "sign-in", changes);
        return { result: { ...this.providerState(), changes } };
      }

      case "admin.scim.get":
        return admin ? { result: this.scimJson() } : notAdmin;

      case "admin.scim.rotate": {
        if (role !== "platform_admin") return notPlatform;
        Object.assign(this.scimState, { token_set: true, rotated_at: new Date().toISOString(), rotated_by: subject });
        this.record(subject, "scim.rotate", "connector", {});
        return { result: { ...this.scimJson(), token: secretOf("scim") } };
      }

      case "admin.scim.delete": {
        if (role !== "platform_admin") return notPlatform;
        const expected = `${this.baseUrl()}/scim/v2`;
        if (params["base_url"] !== expected) return refuse(INVALID_PARAMS, "invalid_params", { reason: `the base URL to confirm with is ${expected}`, base_url: expected });
        this.scimState.token_set = false;
        this.record(subject, "scim.delete", "connector", {});
        return { result: this.scimJson() };
      }

      case "admin.scim.update": {
        if (role !== "platform_admin") return notPlatform;
        const attrs = (params["attrs"] ?? {}) as Record<string, unknown>;
        if (typeof attrs["teams_from_groups"] !== "boolean") return refuse(INVALID_PARAMS, "invalid_params", { reason: "teams_from_groups is true or false" });
        const changes = diff({ teams_from_groups: this.scimState.teams_from_groups }, { teams_from_groups: attrs["teams_from_groups"] });
        this.scimState.teams_from_groups = attrs["teams_from_groups"];
        this.record(subject, "scim.update", "connector", changes);
        return { result: { ...this.scimJson(), changes } };
      }

      // The webhook notification channels (troupe #1346): an organisation's a platform
      // admin's, a team's its admins' too; on a gitops plane a repository holds them but for
      // their URL and key.
      case "admin.notification.channels.list": {
        if (!admin) return notAdmin;
        const teams = role === "platform_admin" ? null : this.visible(subject).map((t) => t.name);
        return { result: { channels: this.channels.visible(teams).map((c) => this.channels.row(c)), presets: PRESETS, placeholders: PLACEHOLDERS, managed_by_gitops: this.mode === "gitops" } };
      }

      case "admin.notification.channel.put": {
        if (!admin) return notAdmin;
        const attrs = (params["channel"] ?? {}) as Record<string, unknown>;
        const existing = this.channels.get(attrs["name"]);
        const mine = (team: string | null) => role === "platform_admin" || (team !== null && this.visible(subject).some((t) => t.name === team));
        if (existing && !mine(existing.team)) return refuse(NOT_FOUND, "not_found", { channel: attrs["name"] });
        if (this.mode === "gitops" && !(existing && Object.keys(attrs).every((k) => k === "name" || k === "url"))) {
          this.record(subject, "notification.channel.put", String(attrs["name"] ?? ""), { outcome: "refused", reason: "managed_by_gitops" });
          return refuse(MANAGED_BY_GITOPS, "managed_by_gitops", { kind: "NotificationChannel", name: attrs["name"], source: this.gitopsSource, reason: "this plane is in gitops mode: a notification channel is a NotificationChannel resource a repository holds, and a change to one is a commit there; its url and its signing key, which no repository holds, are set here" });
        }
        if (!existing) {
          const team = (attrs["team"] as string | null | undefined) ?? null;
          if (team === null && role !== "platform_admin") return refuse(FORBIDDEN, "forbidden", { required_role: "platform_admin", reason: "an instance of the organisation is a platform admin's; name your team" });
          if (team !== null && (!this.teams.has(team) || !mine(team))) return refuse(NOT_FOUND, "not_found", { team });
        }
        const put = this.channels.put(subject, attrs);
        if ("refused" in put) return refuse(INVALID_PARAMS, "invalid_params", put.refused);
        if (Object.keys(put.changes).length > 0) this.record(subject, "notification.channel.put", put.channel.name, { ...put.changes, ...(put.created ? { __key_minted__: put.secret !== undefined } : {}) });
        return { result: { channel: this.channels.row(put.channel), created: put.created, changes: put.changes, ...(put.secret ? { secret: put.secret } : {}) } };
      }

      case "admin.notification.channel.delete": {
        if (!admin) return notAdmin;
        const channel = this.channels.get(params["name"]);
        if (!channel || !(role === "platform_admin" || (channel.team !== null && this.visible(subject).some((t) => t.name === channel.team)))) return refuse(NOT_FOUND, "not_found", { channel: params["name"] });
        if (this.mode === "gitops" && channel.resource_generation != null) return refuse(MANAGED_BY_GITOPS, "managed_by_gitops", { kind: "NotificationChannel", name: channel.name, source: this.gitopsSource });
        this.channels.delete(channel);
        this.record(subject, "notification.channel.delete", channel.name, { team: channel.team });
        return { result: { name: channel.name, deleted: true } };
      }

      case "admin.notification.channel.test": {
        if (!admin) return notAdmin;
        const person = this.names[subject] ?? subject;
        if (typeof params["name"] === "string") {
          const channel = this.channels.get(params["name"]);
          if (!channel || !(role === "platform_admin" || (channel.team !== null && this.visible(subject).some((t) => t.name === channel.team)))) return refuse(NOT_FOUND, "not_found", { channel: params["name"] });
          if (params["send"] === false) return { result: { preview: render(this.channels.template(channel), sample(channel.team, person, null)), delivered: false, reason: null } };
          return { result: this.channels.test(channel, person, null, subject) };
        }
        const text = typeof params["preset"] === "string" ? (PRESETS.includes(params["preset"]) ? preset(params["preset"]).template : null) : typeof params["template"] === "string" ? params["template"] : null;
        if (text === null) return refuse(INVALID_PARAMS, "invalid_params", { field: "name", reason: "names the instance to test, or give a preset or a template instead" });
        const problem = templateProblem(text);
        if (problem) return refuse(INVALID_PARAMS, "invalid_params", { field: "template", reason: problem });
        return { result: { preview: render(text, sample(null, person, null)), delivered: false, reason: null } };
      }

      case "admin.notification.channel.key.rotate": {
        if (!admin) return notAdmin;
        const channel = this.channels.get(params["name"]);
        if (!channel || !(role === "platform_admin" || (channel.team !== null && this.visible(subject).some((t) => t.name === channel.team)))) return refuse(NOT_FOUND, "not_found", { channel: params["name"] });
        const rotated = this.channels.rotate(subject, channel, params["secret"]);
        this.record(subject, "notification.channel.key.rotate", channel.name, { minted: rotated.secret !== undefined });
        return { result: { channel: this.channels.row(channel), ...rotated } };
      }

      case "admin.notification.channel.presets":
        return admin ? { result: { presets: PRESETS.map(preset), placeholders: PLACEHOLDERS } } : notAdmin;

      case "admin.integrations.list": {
        if (!admin) return notAdmin;
        const servers = this.serversByProfile();
        return {
          result: {
            servers: servers.filter((s) => s.profiles.length > 1),
            profile_servers: servers.filter((s) => s.profiles.length <= 1),
            egress: this.egressHosts(servers),
            notify: this.visible(subject).flatMap((t) =>
              this.triggerRows
                .filter((r) => r.team === t.name && typeof r.notify_url === "string" && r.notify_url !== "")
                .map((r) => ({ team: t.name, trigger: r.name, url: r.notify_url!, refusal: notifyRefusal(r.notify_url!) })),
            ),
          },
        };
      }

      case "admin.github.get":
        return admin ? { result: this.githubJson() } : notAdmin;

      case "admin.github.put": {
        if (role !== "platform_admin") return notPlatform;
        const app = ((typeof params["app"] === "object" && params["app"] !== null ? params["app"] : params) ?? {}) as Record<string, unknown>;
        // On a gitops plane the App's settings are the `GitHubApp` resource's; its key and secret are not.
        if (["app_id", "api_url", "installations"].some((k) => k in app)) {
          const held = this.heldByRepository(subject, "github.put", "app", "GitHubApp");
          if (held) return held;
        }
        const read = this.readGithub(app);
        if ("error" in read) return read;
        const before = this.githubFields();
        Object.assign(this.github, read.changes, { updated_by: subject, updated_at: new Date().toISOString() });
        const changes = diff(before, this.githubFields());
        this.record(subject, "github.put", "app", changes);
        return { result: { ...this.githubJson(), changes } };
      }

      case "admin.github.deliveries": {
        if (role !== "platform_admin") return notPlatform;
        const limit = typeof params["limit"] === "number" && params["limit"] > 0 ? Math.min(params["limit"], 200) : 50;
        return { result: [...this.deliveries].reverse().slice(0, limit) };
      }

      case "admin.github.check":
        return role === "platform_admin" ? { result: this.githubCheck(typeof params["repository"] === "string" ? params["repository"] : null) } : notPlatform;

      case "admin.github.delete": {
        if (role !== "platform_admin") return notPlatform;
        const held = this.heldByRepository(subject, "github.delete", "app", "GitHubApp");
        if (held) return held;
        if (this.github.app_id === null && this.github.key === null && this.github.installations.length === 0) return refuse(NOT_FOUND, "not_found", { reason: "this plane has no GitHub App" });
        if (this.github.app_id !== null && String(params["app_id"]) !== String(this.github.app_id)) {
          return refuse(INVALID_PARAMS, "invalid_params", { reason: `the App ID to confirm with is ${this.github.app_id}`, app_id: this.github.app_id });
        }
        const before = this.githubFields();
        Object.assign(this.github, { app_id: null, api_url: null, installations: [], key: null, webhook_secret_version: null, updated_by: null, updated_at: null });
        const changes = diff(before, this.githubFields());
        this.record(subject, "github.delete", "app", changes);
        return { result: { ...this.githubJson(), changes } };
      }

      // The plane's own signing key (#657): made on first use, rotated by a platform admin
      // confirming the current fingerprint. Stand-in values: the fake signs nothing here.
      case "admin.signing.get":
        return admin ? { result: this.signingJson() } : notAdmin;

      case "admin.signing.rotate": {
        if (role !== "platform_admin") return notPlatform;
        const current = this.signingJson();
        if (params["fingerprint"] !== current.fingerprint) {
          return refuse(INVALID_PARAMS, "invalid_params", { reason: `the fingerprint to confirm with is the current key's, ${current.fingerprint}`, fingerprint: current.fingerprint });
        }
        this.signingVersions += 1;
        const now = this.signingJson();
        const changes = diff({ fingerprint: current.fingerprint, version: current.version }, { fingerprint: now.fingerprint, version: now.version });
        this.record(subject, "signing.rotate", "troupe-plane-signing", changes);
        return { result: { ...now, changes } };
      }

      // The releases kept in the plane's object store (#657): mirrored by a platform admin,
      // refused where the manifest is not the release key's, as the plane says it.
      case "admin.releases.list":
        return admin ? { result: { releases: this.releases, source: RELEASE_SOURCE, release_url: this.releaseUrl } } : notAdmin;

      case "admin.releases.mirror": {
        if (role !== "platform_admin") return notPlatform;
        const version = String(params["version"] ?? "").replace(/^v/, "");
        if (this.unsignedReleases.has(version)) {
          return refuse(INVALID_PARAMS, "invalid_params", {
            reason: `the manifest of the release at ${RELEASE_SOURCE}/v${version} is signed by key 0123456789ABCDEF, which this build does not trust (it trusts 513B504E4D472FED): it is not the release key's, and nothing is mirrored`,
          });
        }
        this.releases = [{ version, state: "mirroring", files: 0 }, ...this.releases.filter((r) => r.version !== version)];
        this.record(subject, "release.mirror", `v${version}`, { files: 4 });
        return { result: { version, state: "mirroring", files: 4 } };
      }

      // Platform news: a platform admin's, every message with its state, written, changed
      // and retired, each change audited without the body's text.
      case "admin.news.list":
        return role === "platform_admin" ? { result: this.news.list() } : notPlatform;

      case "admin.news.put": {
        if (role !== "platform_admin") return notPlatform;
        const put = this.news.put(subject, params["id"], params["attrs"]);
        if ("refused" in put) return refuse(INVALID_PARAMS, "invalid_params", put.refused);
        if ("missing" in put) return refuse(NOT_FOUND, "not_found", { news: params["id"] });
        const changes = diff(newsAudited(put.before), newsAudited(put.message));
        this.record(subject, "news.put", put.message.id, changes);
        return { result: { news: this.news.row(put.message), created: put.before === null, changes } };
      }

      case "admin.news.retire": {
        if (role !== "platform_admin") return notPlatform;
        const retired = this.news.retire(subject, params["id"]);
        if ("missing" in retired) return refuse(NOT_FOUND, "not_found", { news: params["id"] });
        const changes = diff(newsAudited(retired.before), newsAudited(retired.message));
        this.record(subject, "news.retire", retired.message.id, changes);
        return { result: { news: this.news.row(retired.message), changes } };
      }

      // Feedback people sent: a team admin their teams', a platform admin every row; read,
      // raised by the issue's address and closed, each audited without the person's words.
      case "admin.feedback.list": {
        if (!admin) return notAdmin;
        const listed = this.feedback.list(this.feedbackScope(subject), params);
        if ("refused" in listed) return refuse(INVALID_PARAMS, "invalid_params", listed.refused);
        return { result: { ...listed, teams: this.visible(subject).map((t) => t.name) } };
      }

      case "admin.feedback.get": {
        if (!admin) return notAdmin;
        const row = this.feedback.find(this.feedbackScope(subject), params["id"]);
        return row ? { result: { feedback: { ...row } } } : refuse(NOT_FOUND, "not_found", { feedback: params["id"] });
      }

      case "admin.feedback.mark":
      case "admin.feedback.raised": {
        if (!admin) return notAdmin;
        const row = this.feedback.find(this.feedbackScope(subject), params["id"]);
        if (!row) return refuse(NOT_FOUND, "not_found", { feedback: params["id"] });
        const marked = method === "admin.feedback.raised" ? this.feedback.mark(row, "raised", subject, params["issue_url"]) : this.feedback.mark(row, params["state"], subject);
        if ("refused" in marked) return refuse(INVALID_PARAMS, "invalid_params", marked.refused);
        const changes = diff({ state: marked.before.state, issue_url: marked.before.issue_url }, { state: marked.row.state, issue_url: marked.row.issue_url });
        if (Object.keys(changes).length > 0) this.record(subject, `feedback.${marked.row.state}`, marked.row.id, { ...changes, kind: marked.row.kind });
        return { result: { feedback: { ...marked.row }, changes } };
      }

      case "admin.memory.list": {
        if (!admin) return notAdmin;
        const platform = role === "platform_admin";
        return {
          result: {
            limit: MEMORY_LIMIT,
            organisation: this.memoryRow("organisation", null, platform),
            teams: this.visible(subject).map((t) => this.memoryRow("team", t.name, true)),
            profiles: platform ? this.profiles.map((p) => this.memoryRow("profile", p.name, true)) : [],
          },
        };
      }

      case "admin.memory.get": {
        const found = this.memoryOwner(subject, params["scope"], params["name"]);
        if ("error" in found) return found;
        const versions = this.memory.get(found.subject) ?? [];
        const asked = typeof params["version"] === "number" ? params["version"] : null;
        const shown = asked === null ? versions.at(-1) ?? null : versions.find((v) => v.version === asked) ?? null;
        if (asked !== null && !shown) return refuse(NOT_FOUND, "not_found", { version: asked });
        const against = typeof params["against"] === "number" ? params["against"] : null;
        const before = against !== null ? versions.find((v) => v.version === against) ?? null : shown ? versions.find((v) => v.version === shown.version - 1) ?? null : null;
        if (against !== null && !before) return refuse(NOT_FOUND, "not_found", { version: against });
        return {
          result: {
            scope: params["scope"],
            name: params["scope"] === "organisation" ? null : params["name"],
            subject: found.subject,
            limit: MEMORY_LIMIT,
            editable: found.editable,
            version: shown?.version ?? null,
            text: shown?.text ?? "",
            shown: shown ? memorySummary(shown) : null,
            against: before?.version ?? null,
            against_text: before?.text ?? null,
            diff: lineDiff(before?.text ?? "", shown?.text ?? ""),
            versions: [...versions].reverse().map(memorySummary),
            inherited: params["scope"] === "profile" ? this.memoryInherited(String(params["name"])) : [],
            readers: this.readersOf(found.subject),
            lines: shown ? memoryBlame(versions, shown.version) : [],
            // Its `## Topic` sections, as the plane reads them, with who saved the version shown.
            entries: shown ? parseEntries(shown.text).map((e) => ({ ...e, version: shown.version, by: shown.changed_by, at: shown.changed_at, used: 0 })) : [],
          },
        };
      }

      // A person's own memory, for a platform admin: who keeps one, and one read, each read
      // a row in the audit naming whose and which version, as the plane records it.
      case "admin.memory.people": {
        if (role !== "platform_admin") return notPlatform;
        const people = [...this.personal.entries()]
          .filter(([, versions]) => versions.length > 0)
          .sort(([a], [b]) => a.localeCompare(b))
          .map(([person, versions]) => ({ subject: person, name: this.names[person] ?? null, document: `user/${person}`, current: memorySummary(versions.at(-1)!) }));
        return { result: { limit: MEMORY_LIMIT, people } };
      }

      case "admin.memory.person": {
        if (role !== "platform_admin") return notPlatform;
        const person = String(params["person"] ?? "");
        const versions = this.personal.get(person) ?? [];
        if (versions.length === 0) return refuse(NOT_FOUND, "not_found", { person });
        const asked = typeof params["version"] === "number" ? params["version"] : null;
        const shown = asked === null ? versions.at(-1)! : versions.find((v) => v.version === asked) ?? null;
        if (!shown) return refuse(NOT_FOUND, "not_found", { version: asked });
        const against = typeof params["against"] === "number" ? params["against"] : null;
        const before = against !== null ? versions.find((v) => v.version === against) ?? null : versions.find((v) => v.version === shown.version - 1) ?? null;
        this.record(subject, "memory.read", `user/${person}`, { person, version: shown.version });
        return {
          result: {
            scope: "person",
            name: person,
            person: { subject: person, name: this.names[person] ?? null },
            subject: `user/${person}`,
            limit: MEMORY_LIMIT,
            editable: false,
            version: shown.version,
            text: shown.text,
            shown: memorySummary(shown),
            against: before?.version ?? null,
            against_text: before?.text ?? null,
            diff: lineDiff(before?.text ?? "", shown.text),
            versions: [...versions].reverse().map(memorySummary),
            lines: memoryBlame(versions, shown.version),
            entries: parseEntries(shown.text).map((e) => ({ ...e, version: shown.version, by: shown.changed_by, at: shown.changed_at, used: 0 })),
          },
        };
      }

      case "admin.memory.rollback": {
        const found = this.memoryOwner(subject, params["scope"], params["name"]);
        if ("error" in found) return found;
        if (!found.editable) return notPlatform;
        const versions = this.memory.get(found.subject) ?? [];
        const to = versions.find((v) => v.version === params["to"]);
        if (!to) return refuse(NOT_FOUND, "not_found", { version: params["to"] });
        const current = versions.at(-1) ?? null;
        if (typeof params["version"] === "number" && params["version"] !== (current?.version ?? 0)) {
          return refuse(CONFLICT, "conflict", {
            reason: `${found.subject} was saved by somebody else since version ${params["version"]}; version ${current?.version ?? 0} is in force now`,
            version: current?.version ?? 0,
          });
        }
        if (current && current.text === to.text) return { result: { document: memorySummary(current), changes: {} } };
        const now = { version: (current?.version ?? 0) + 1, text: to.text, changed_by: subject, changed_at: new Date().toISOString() };
        this.memory.set(found.subject, [...versions, now]);
        const fields = (v: typeof now | null) => ({ version: v?.version ?? 0, bytes: v ? new TextEncoder().encode(v.text).length : 0, hash: v ? memoryHash(v.text) : null });
        const changes = diff(fields(current), fields(now));
        this.record(subject, "memory.put", found.subject, { ...changes, rolled_back_to: to.version, note: `rolled back to v${to.version}` });
        return { result: { document: memorySummary(now), changes } };
      }

      case "admin.memory.nudge": {
        const found = this.memoryOwner(subject, params["scope"], params["name"]);
        if ("error" in found) return found;
        if (!found.editable) return notPlatform;
        const reader = (this.memoryReaders.get(found.subject) ?? []).find((r) => r.session_id === params["session_id"]);
        if (!reader) return refuse(NOT_FOUND, "not_found", { session_id: params["session_id"], reason: "no running session this document reaches" });
        if (reader.where === "machine") {
          return {
            result: {
              session_id: reader.session_id,
              where: "machine",
              told: false,
              reason: "a session on a person's machine is not told: its daemon asks for the memory at its next poll, within five minutes, and the session reads it at its next turn",
            },
          };
        }
        this.memoryNudged.push(reader.session_id);
        return { result: { session_id: reader.session_id, where: "pod", told: true } };
      }

      case "admin.memory.preview": {
        const found = this.memoryOwner(subject, params["scope"], params["name"]);
        if ("error" in found) return found;
        if (!found.editable) return notPlatform;
        const text = normaliseMemory(params["text"]);
        if (new TextEncoder().encode(text).length > MEMORY_LIMIT) {
          return refuse(INVALID_PARAMS, "invalid_params", { field: "text", reason: `a memory document holds at most ${MEMORY_LIMIT} bytes` });
        }
        const current = (this.memory.get(found.subject) ?? []).at(-1) ?? null;
        return {
          result: {
            subject: found.subject,
            version: current?.version ?? null,
            bytes: new TextEncoder().encode(text).length,
            limit: MEMORY_LIMIT,
            unchanged: (current?.text ?? "") === text,
            diff: lineDiff(current?.text ?? "", text),
            effect: memoryEffect(params["scope"], params["name"]),
            readers: this.readersOf(found.subject),
          },
        };
      }

      case "admin.memory.put": {
        const found = this.memoryOwner(subject, params["scope"], params["name"]);
        if ("error" in found) return found;
        if (!found.editable) return notPlatform;
        const text = normaliseMemory(params["text"]);
        if (new TextEncoder().encode(text).length > MEMORY_LIMIT) {
          return refuse(INVALID_PARAMS, "invalid_params", { field: "text", reason: `a memory document holds at most ${MEMORY_LIMIT} bytes` });
        }
        const versions = this.memory.get(found.subject) ?? [];
        const current = versions.at(-1) ?? null;
        const base = params["version"];
        if (typeof base === "number" && base !== (current?.version ?? 0)) {
          return refuse(CONFLICT, "conflict", {
            reason: `${found.subject} was saved by somebody else since version ${base}; version ${current?.version ?? 0} is in force now`,
            version: current?.version ?? 0,
          });
        }
        if (current && current.text === text) return { result: { document: memorySummary(current), changes: {} } };
        const now = { version: (current?.version ?? 0) + 1, text, changed_by: subject, changed_at: new Date().toISOString() };
        this.memory.set(found.subject, [...versions, now]);
        const fields = (v: typeof now | null) => ({ version: v?.version ?? 0, bytes: v ? new TextEncoder().encode(v.text).length : 0, hash: v ? memoryHash(v.text) : null });
        const changes = diff(fields(current), fields(now));
        this.record(subject, "memory.put", found.subject, changes);
        return { result: { document: memorySummary(now), changes } };
      }

      case "admin.memory.proposals": {
        if (!admin) return notAdmin;
        const mine = this.memoryProposals.filter((p) => p.state === "pending" && this.decides(subject, p));
        return { result: { enabled: this.memoryProposalsOn, proposals: mine } };
      }

      case "admin.memory.accept":
      case "admin.memory.decline": {
        if (!admin) return notAdmin;
        const p = this.memoryProposals.find((x) => x.id === params["id"]);
        if (!p || (!this.decides(subject, p) && p.scope === "team")) return refuse(NOT_FOUND, "not_found", { proposal: params["id"] });
        if (!this.decides(subject, p)) return refuse(FORBIDDEN, "forbidden", { required_role: "platform_admin", reason: "only a platform administrator changes the organisation's memory" });
        if (p.state !== "pending") return refuse(CONFLICT, "conflict", { reason: `somebody decided this proposal first: it was ${p.state} by ${p.decided_by}`, state: p.state });
        const where = p.scope === "team" ? `team/${p.team}` : "organisation";
        const detail: Record<string, unknown> = { proposal: p.id, topic: p.topic, by: p.by, ...(p.session_id ? { session: p.session_id } : {}) };
        if (method === "admin.memory.decline") {
          const reason = typeof params["reason"] === "string" ? params["reason"].trim().split(/\s+/).join(" ") : "";
          if (reason === "") return refuse(INVALID_PARAMS, "invalid_params", { reason: "a proposal is declined with a sentence saying why, which the session is told" });
          Object.assign(p, { state: "declined", decided_by: subject, decided_at: new Date().toISOString(), reason });
          p.message = proposalLine(p);
          this.record(subject, "memory.proposal.decline", where, { ...detail, reason });
          return { result: p };
        }
        const versions = this.memory.get(where) ?? [];
        const current = versions.at(-1) ?? null;
        const text = appendEntry(current?.text ?? "", p.topic, p.entry);
        if (new TextEncoder().encode(text).length > MEMORY_LIMIT) {
          return refuse(INVALID_PARAMS, "invalid_params", { full: true, reason: `${p.team ?? "the organisation"}'s memory is full: make room first` });
        }
        const now = { version: (current?.version ?? 0) + 1, text, changed_by: subject, changed_at: new Date().toISOString() };
        this.memory.set(where, [...versions, now]);
        this.record(subject, "memory.put", where, { "version": { from: current?.version ?? 0, to: now.version }, ...(p.session_id ? { session: p.session_id } : {}), ...(p.agent ? { agent: p.agent } : {}), proposal: p.id });
        Object.assign(p, { state: "accepted", decided_by: subject, decided_at: now.changed_at, version: now.version });
        p.message = proposalLine(p);
        this.record(subject, "memory.proposal.accept", where, { ...detail, version: now.version });
        return { result: p };
      }

      case "admin.provisioners.list":
        return admin ? { result: PROVISIONERS } : notAdmin;

      case "admin.profile.choices": {
        if (!admin) return notAdmin;
        const named = typeof params["profile"] === "string" ? params["profile"] : null;
        if (named !== null && !this.profiles.some((p) => p.name === named)) return refuse(NOT_FOUND, "not_found", { profile: named });
        return { result: { provider_types: PROVIDER_TYPES, size_classes: SIZE_CLASS_CHOICES, models: this.modelsKnown(named) } };
      }

      case "admin.profile.agents": {
        if (role !== "platform_admin") return notPlatform;
        const p = this.profiles.find((x) => x.name === params["name"]);
        if (!p) return refuse(NOT_FOUND, "not_found", { profile: params["name"] });
        return { result: this.profileAgents(p) };
      }

      case "admin.hosts.list": {
        if (role !== "platform_admin") return notPlatform;
        if (!this.profiles.some((p) => p.name === params["profile"])) return refuse(NOT_FOUND, "not_found", { profile: params["profile"] });
        return { result: this.hostRows.filter((h) => h.profile === params["profile"]).map((h) => hostJson(h)) };
      }

      case "admin.host.register": {
        if (role !== "platform_admin") return notPlatform;
        const profile = params["profile"];
        if (!this.profiles.some((p) => p.name === profile)) return refuse(NOT_FOUND, "not_found", { profile });
        const attrs = (params["host"] ?? {}) as Record<string, unknown>;
        const name = typeof attrs["name"] === "string" ? attrs["name"].trim() : "";
        if (!/^[a-z0-9]([a-z0-9.-]{0,61}[a-z0-9])?$/.test(name)) return refuse(INVALID_PARAMS, "invalid_params", { reason: "name: lowercase letters, digits, dots and dashes" });
        if (this.hostRows.some((h) => h.profile === profile && h.name === name)) return refuse(INVALID_PARAMS, "invalid_params", { reason: `name: ${name} is registered to ${String(profile)} already` });
        const address = typeof attrs["address"] === "string" && attrs["address"].trim() !== "" ? attrs["address"].trim() : null;
        const host: FakeHost = { name, profile: String(profile), address, enabled: true, registered_at: new Date().toISOString(), last_enrolled_at: null };
        this.hostRows.push(host);
        this.record(subject, "host.register", `${host.profile}/${name}`, { profile: host.profile, address });
        return { result: { ...hostJson(host), secret: secretOf("wh"), ca: CONTROL_CA } };
      }

      case "admin.host.rotate":
      case "admin.host.enabled": {
        if (role !== "platform_admin") return notPlatform;
        const host = this.hostRows.find((h) => h.profile === params["profile"] && h.name === params["name"]);
        if (!host) return refuse(NOT_FOUND, "not_found", { profile: params["profile"], host: params["name"] });
        if (method === "admin.host.rotate") {
          this.record(subject, "host.rotate", `${host.profile}/${host.name}`, {});
          return { result: { ...hostJson(host), secret: secretOf("wh"), ca: CONTROL_CA } };
        }
        if (typeof params["enabled"] !== "boolean") return refuse(INVALID_PARAMS, "invalid_params", { method, missing: ["enabled"] });
        host.enabled = params["enabled"];
        this.record(subject, host.enabled ? "host.enable" : "host.disable", `${host.profile}/${host.name}`, {});
        return { result: hostJson(host) };
      }

      case "admin.pod.drain": {
        if (role !== "platform_admin") return notPlatform;
        const owner = this.profiles.find((p) => p.pods.some((x) => x.worker_id === params["worker_id"]));
        const target = owner?.pods.find((x) => x.worker_id === params["worker_id"]);
        if (!owner || !target) return refuse(NOT_FOUND, "not_found", { worker_id: params["worker_id"] });
        this.record(subject, "pod.drain", target.pod, { profile: owner.name });
        const held = target.active_sessions;
        target.draining = true;
        target.active_sessions = 0;
        return { result: { pod: target.pod, worker_id: target.worker_id, sessions: held, drained: held, cancelled: [], took_ms: 1200 } };
      }

      case "admin.profiles.export": {
        if (role !== "platform_admin") return notPlatform;
        return { result: this.exported() };
      }

      case "admin.connections.list": {
        if (!admin) return notAdmin;
        let teams = this.visible(subject);
        if (params["team"] !== undefined) {
          const found = this.fetchTeam(subject, params["team"]);
          if ("error" in found) return found;
          teams = [found.team];
        }
        const granted = (t: FakeTeam, profiles: string[]) => t.grants.some((g) => profiles.includes(g.profile));
        const servers = this.personServers.filter((s) => teams.some((t) => granted(t, s.profiles)));
        const carried = new Set(servers.flatMap((s) => s.profiles));
        return {
          result: {
            servers: servers.map((s) => ({
              ...s,
              people: [...new Map(teams.filter((t) => granted(t, s.profiles)).flatMap((t) => t.members).map((m) => [m.subject, m])).values()]
                .sort((a, b) => a.subject.localeCompare(b.subject))
                .map((m) => ({ subject: m.subject, display_name: m.display_name, connected: this.connected.has(`${m.subject}|${s.slot}`) })),
            })),
            sessions: this.sessions
              .filter((x) => x.state !== "erased" && x.team !== null && teams.some((t) => t.name === x.team) && carried.has(x.profile))
              .map((x) => ({ id: x.id, profile: x.profile, team: x.team, owner: x.owner, ...this.ownerName(x.owner), state: x.state })),
            credentials_readable: false,
          },
        };
      }

      case "admin.person.budget": {
        if (role !== "platform_admin") return notPlatform;
        const who = params["subject"];
        const rows = [...this.teams.values()].flatMap((t) => t.members.filter((m) => m.subject === who));
        if (typeof who !== "string" || rows.length === 0) return refuse(NOT_FOUND, "not_found", { subject: who });
        const asked = params["budget_micros"];
        if (asked !== null && asked !== undefined && !(Number.isInteger(asked) && (asked as number) >= 0)) return refuse(INVALID_PARAMS, "invalid_params", { reason: "budget_micros: is a whole number of millionths, 0 or more" });
        const before = rows[0]!.budget_micros ?? null;
        const now = asked === 0 || asked === null || asked === undefined ? null : (asked as number);
        for (const r of rows) r.budget_micros = now;
        const changes = diff({ budget_micros: before }, { budget_micros: now });
        this.record(subject, "person.budget", who, changes);
        return { result: { subject: who, budget_micros: now, changes } };
      }

      case "admin.budget.explain": {
        if (role !== "platform_admin") return notPlatform;
        const who = params["subject"];
        if (typeof who !== "string" || who === "") return refuse(INVALID_PARAMS, "invalid_params", { method, missing: ["subject"] });
        let t: FakeTeam | null = null;
        if (params["team"] !== undefined) {
          const found = this.fetchTeam(subject, params["team"]);
          if ("error" in found) return found;
          t = found.team;
        }
        let profile: FakeProfile | null = null;
        if (params["profile"] !== undefined) {
          profile = this.profiles.find((p) => p.name === params["profile"]) ?? null;
          if (!profile) return refuse(NOT_FOUND, "not_found", { profile: params["profile"] });
        }
        return { result: this.ceilings(who, t, profile) };
      }


      case "admin.triggers.list": {
        const found = this.fetchTeam(subject, params["team"]);
        if ("error" in found) return found;
        return { result: this.triggerRows.filter((t) => t.team === found.team.name).sort((a, b) => a.name.localeCompare(b.name)).map((t) => this.triggerJson(t)) };
      }

      // A direct plane's view of the cluster's Trigger resources: never acted on until an
      // administrator copies one, as `Admin.triggers_repository/2` answers it.
      case "admin.triggers.repository": {
        const found = this.fetchTeam(subject, params["team"]);
        if ("error" in found) return found;
        if (this.triggersHeld()) return refuse(INVALID_REQUEST, "invalid_request", { method, reason: "this plane is in gitops mode, where its triggers follow the Trigger resources by themselves: admin.triggers.list says what each was read from" });
        const t = found.team;
        const answer = { team: t.name, source: this.gitopsSource };
        if (this.clusterRefusal) return { result: { ...answer, listed: false, reason: `the cluster did not list its Trigger resources: ${this.clusterRefusal}`, resources: [], gone: [] } };
        const rows = this.triggerRows.filter((r) => r.team === t.name);
        const resources = this.triggerResources.flatMap((res) => {
          const [team, name] = res.name.split(".");
          const placed = team !== undefined && this.teams.has(team);
          if (placed && team === t.name) return [this.resourceJson(res, rows.find((r) => r.name === name) ?? null, true)];
          if (!placed && this.role(subject) === "platform_admin") return [this.resourceJson(res, null, false)];
          return [];
        });
        const gone = rows
          .filter((r) => r.copied_from && !this.triggerResources.some((res) => res.name === `${t.name}.${r.name}`))
          .map((r) => ({ state: "gone", trigger_id: r.id, copied_generation: r.copied_generation ?? null, diff: null, resource: r.copied_from, team: t.name, name: r.name }));
        return { result: { ...answer, listed: true, reason: null, resources, gone } };
      }

      // `Admin.trigger_copy/2`: the row made from a resource, or made to say what it says now.
      case "admin.trigger.copy": {
        const resource = params["resource"];
        if (typeof resource !== "string") return refuse(INVALID_PARAMS, "invalid_params", { missing: "resource" });
        const [teamName, name] = resource.split(".");
        if (!teamName || !name || resource.split(".").length !== 2) {
          return refuse(INVALID_PARAMS, "invalid_params", { resource, reason: `a Trigger resource is named <team>.<trigger>, the team's name and the trigger's joined by one dot, and "${resource}" is not` });
        }
        const role = this.role(subject);
        if (role === "none") return refuse(FORBIDDEN, "forbidden", { required_role: "team_admin" });
        const owner = this.teams.get(teamName);
        if (role === "team_admin" && !(owner?.admins.includes(subject) ?? false)) return refuse(NOT_FOUND, "not_found", { team: teamName });
        const held = this.heldByRepository(subject, "trigger.copy", `${teamName}/${name}`, "Trigger");
        if (held) return held;
        if (this.clusterRefusal) return refuse(UNAVAILABLE, "unavailable", { resource, reason: `the cluster did not list its Trigger resources: ${this.clusterRefusal}` });
        const res = this.triggerResources.find((r) => r.name === resource);
        if (!res) return refuse(NOT_FOUND, "not_found", { resource, reason: `the cluster has no Trigger ${resource} in the plane's namespace` });
        if (res.reasons.length > 0) return refuse(INVALID_PARAMS, "invalid_params", { resource, generation: res.generation, reasons: res.reasons, reason: res.reasons.join("; ") });
        if (!owner) return refuse(NOT_FOUND, "not_found", { team: teamName });
        const existing = this.triggerRows.find((r) => r.team === teamName && r.name === name) ?? null;
        const before = existing ? this.comparable_trigger(existing) : {};
        const now = new Date().toISOString();
        const row: FakeTrigger = existing ?? {
          id: `trg-${teamName}-${name}`,
          team: teamName,
          name,
          principal: "",
          profile: "",
          agent: null,
          enabled: true,
          source: {},
          prompt_template: null,
          terms: null,
          visibility: "team",
          review: "required",
          notify: [],
          notify_url: null,
          concurrency: 1,
          last_fired_at: null,
          created_by: subject,
          updated_at: now,
          revisions: [],
        };
        Object.assign(row, this.resourceDocument(res), { updated_at: now, copied_from: resource, copied_generation: res.generation });
        if (!existing) this.triggerRows.push(row);
        // A webhook that names no repository and has no key yet gets one, answered this once.
        const keyed = row.source["kind"] === "webhook" && !row.source["repository"];
        const minted = keyed && !row.key && (!existing || row.has_key === false) ? mintKey() : null;
        if (!keyed) row.has_key = false;
        if (minted) Object.assign(row, { has_key: true, key: minted, key_rotated_at: now, key_rotated_by: subject });
        const changes = diff(before, this.comparable_trigger(row));
        const revision = this.revise(row, subject);
        this.record(subject, "trigger.copy", `${teamName}/${name}`, { ...changes, __revision__: revision.revision, __revision_hash__: revision.hash, __resource__: resource, __generation__: res.generation, ...(minted ? { __key_minted__: true } : {}) });
        return { result: { trigger: this.triggerJson(row), changes, revision: revisionJson(revision), resource, generation: res.generation, made: !existing, ...(minted ? { key: minted, url: `/trigger/${row.id}` } : {}) } };
      }

      case "admin.trigger.put": {
        const attrs = ((typeof params["trigger"] === "object" && params["trigger"] !== null ? params["trigger"] : params) ?? {}) as Record<string, unknown>;
        const found = this.fetchTeam(subject, attrs["team"]);
        if ("error" in found) return found;
        const t = found.team;
        const name = attrs["name"];
        if (typeof name !== "string" || name === "") return refuse(INVALID_PARAMS, "invalid_params", { reason: "a trigger has a name", missing: "name" });
        const held = this.heldByRepository(subject, "trigger.put", `${t.name}/${name}`, "Trigger");
        if (held) return held;
        if (typeof attrs["profile"] === "string" && !this.profiles.some((p) => p.name === attrs["profile"])) {
          return refuse(INVALID_PARAMS, "invalid_params", { profile: attrs["profile"], reason: `${String(attrs["profile"])} is not a profile this plane has` });
        }
        const existing = this.triggerRows.find((r) => r.team === t.name && r.name === name) ?? null;
        const refused = this.triggerRefusal(t, attrs, existing);
        if (refused) return refused;
        // A signature is read before anything is written, against the source the put leaves.
        let signature: { scheme: string; header: string; secret: string | null } | "drop" | null = null;
        if ("signature" in attrs) {
          if (attrs["signature"] === null) signature = "drop";
          else {
            const source = ((attrs["source"] as Record<string, unknown> | undefined) ?? existing?.source ?? {}) as Record<string, unknown>;
            if (source["kind"] !== "webhook" || source["repository"]) {
              return refuse(INVALID_PARAMS, "invalid_params", { field: "signature", trigger: name, reason: `${name} is not a webhook that names no repository, so it checks no sender's signature` });
            }
            const read = readSignature(attrs["signature"], existing?.signature);
            if ("reason" in read) return refuse(INVALID_PARAMS, "invalid_params", { field: "signature", reason: read.reason });
            signature = read;
          }
        }
        const before = existing ? this.comparable_trigger(existing) : {};
        const now = new Date().toISOString();
        const row: FakeTrigger = existing ?? {
          id: `trg-${t.name}-${name}`,
          team: t.name,
          name,
          principal: "",
          profile: "",
          agent: null,
          enabled: true,
          source: {},
          prompt_template: null,
          terms: null,
          visibility: "team",
          review: "required",
          notify: [],
          notify_url: null,
          concurrency: 1,
          last_fired_at: null,
          created_by: subject,
          updated_at: now,
          revisions: [],
        };
        for (const key of TRIGGER_KEYS) if (key in attrs) (row as unknown as Record<string, unknown>)[key] = attrs[key] ?? TRIGGER_DEFAULTS[key] ?? null;
        row.updated_at = now;
        if (!existing) this.triggerRows.push(row);
        // A new webhook trigger is made with its key, answered this once; one on a GitHub
        // repository is fired by the App and has none.
        const minted = !existing && row.source["kind"] === "webhook" && !row.source["repository"] ? mintKey() : null;
        if (!existing) row.has_key = minted !== null;
        if (minted) Object.assign(row, { key: minted, key_rotated_at: now, key_rotated_by: subject });
        if (row.source["kind"] !== "webhook" || row.source["repository"]) delete row.signature;
        let signed: Record<string, unknown> = {};
        let signedAudit: Record<string, unknown> = {};
        if (signature === "drop") {
          if (row.signature) signedAudit = { __signature__: "removed" };
          delete row.signature;
          delete row.signature_secret;
        } else if (signature) {
          const mintedSecret = signature.secret === null ? mintSignatureSecret(signature.scheme) : null;
          row.signature = { scheme: signature.scheme, header: signature.header, rotated_at: now, rotated_by: subject };
          row.signature_secret = mintedSecret ?? signature.secret ?? "";
          signed = { signature: { scheme: signature.scheme, header: signature.header, ...(mintedSecret ? { secret: mintedSecret } : {}) }, url: `/trigger/${row.id}` };
          signedAudit = { __signature__: { scheme: signature.scheme, header: signature.header, minted: mintedSecret !== null } };
        }
        const changes = diff(before, this.comparable_trigger(row));
        const revision = this.revise(row, subject);
        this.record(subject, "trigger.put", `${t.name}/${name}`, { ...changes, __revision__: revision.revision, __revision_hash__: revision.hash, ...(minted ? { __key_minted__: true } : {}), ...signedAudit });
        return { result: { trigger: this.triggerJson(row), changes, revision: revisionJson(revision), ...(minted ? { key: minted, url: `/trigger/${row.id}` } : {}), ...signed } };
      }

      case "admin.trigger.delete":
      case "admin.trigger.revisions": {
        const found = this.fetchTeam(subject, params["team"]);
        if ("error" in found) return found;
        const row = this.triggerRows.find((r) => r.team === found.team.name && r.name === params["name"]);
        if (!row) return refuse(NOT_FOUND, "not_found", { trigger: params["name"] });
        if (method === "admin.trigger.revisions") return { result: [...row.revisions].reverse().map((r) => ({ ...revisionJson(r), document: r.document })) };
        if (row.gitops?.problem !== "missing") {
          const held = this.heldByRepository(subject, "trigger.delete", `${row.team}/${row.name}`, "Trigger");
          if (held) return held;
        }
        this.record(subject, "trigger.delete", `${row.team}/${row.name}`, this.comparable_trigger(row));
        this.triggerRows.splice(this.triggerRows.indexOf(row), 1);
        return { result: { team: row.team, name: row.name, deleted: true } };
      }

      // Both are things done with a trigger rather than changes to what it is, so a gitops
      // plane takes them too, as `Admin.trigger_run/3` and `trigger_key_rotate/3` do.
      case "admin.trigger.run":
      case "admin.trigger.key.rotate": {
        const found = this.fetchTeam(subject, params["team"]);
        if ("error" in found) return found;
        const row = this.triggerRows.find((r) => r.team === found.team.name && r.name === params["name"]);
        if (!row) return refuse(NOT_FOUND, "not_found", { trigger: params["name"] });
        const now = new Date().toISOString();
        if (method === "admin.trigger.key.rotate") {
          // A webhook that names no repository is the only trigger a key fires.
          if (row.source["kind"] !== "webhook" || row.source["repository"]) {
            const by = row.source["kind"] === "schedule" ? "is fired by its schedule" : row.source["repository"] ? `is fired by the GitHub App's signed deliveries for ${String(row.source["repository"])}` : "is run by hand, or by a principal that signs in";
            return refuse(INVALID_PARAMS, "invalid_params", { trigger: row.name, reason: `${row.name} ${by}, so it has no key: one would let whoever held it fire it with any event they liked` });
          }
          const which = params["which"] ?? "key";
          if (which !== "key" && which !== "signature") return refuse(INVALID_PARAMS, "invalid_params", { which, reason: "which is key or signature" });
          if (which === "signature") {
            const read = readSignature(params["signature"] ?? {}, row.signature);
            if ("reason" in read) return refuse(INVALID_PARAMS, "invalid_params", { field: "signature", reason: read.reason });
            const mintedSecret = read.secret === null ? mintSignatureSecret(read.scheme) : null;
            const hadSignature = row.signature !== undefined;
            row.signature = { scheme: read.scheme, header: read.header, rotated_at: now, rotated_by: subject };
            row.signature_secret = mintedSecret ?? read.secret ?? "";
            this.record(subject, "trigger.key.rotate", `${row.team}/${row.name}`, { which: "signature", had_signature: hadSignature, __signature__: { scheme: read.scheme, header: read.header, minted: mintedSecret !== null } });
            return { result: { team: row.team, name: row.name, which: "signature", url: `/trigger/${row.id}`, signature: { scheme: read.scheme, header: read.header, ...(mintedSecret ? { secret: mintedSecret } : {}) }, rotated_at: now } };
          }
          // Replaces whatever it had, at once: no window in which the old one still fires.
          const had = this.triggerJson(row)["has_key"] === true;
          const key = mintKey();
          Object.assign(row, { has_key: true, key, key_rotated_at: now, key_rotated_by: subject });
          this.record(subject, "trigger.key.rotate", `${row.team}/${row.name}`, { had_key: had });
          return { result: { team: row.team, name: row.name, url: `/trigger/${row.id}`, key, rotated_at: now } };
        }
        // The caller, and a minute from the click before: a second click within it is the run already made.
        const at = `${now.slice(0, 19)}Z`;
        const window = `manual:${row.id}:${subject}:`;
        this.record(subject, "trigger.run", `${row.team}/${row.name}`, { run: `${window}${now}` });
        if (!row.enabled) return refuse(FORBIDDEN, "forbidden", { reason: "trigger is disabled", trigger: row.name });
        // The same instant as the audit row names: the key the page shows is the key the run has.
        return { result: this.byHand(row, subject, window, { kind: "manual", by: subject, at }, {}, now) };
      }

      // `Admin.trigger_fix/4`, the console's "fix this": one run of a trigger on a GitHub
      // repository on one of its issues, by its number or its link, by hand.
      case "admin.trigger.fix": {
        const found = this.fetchTeam(subject, params["team"]);
        if ("error" in found) return found;
        const row = this.triggerRows.find((r) => r.team === found.team.name && r.name === params["name"]);
        if (!row) return refuse(NOT_FOUND, "not_found", { trigger: params["name"] });
        const repository = row.source["repository"];
        if (row.source["kind"] !== "webhook" || typeof repository !== "string") {
          return refuse(INVALID_PARAMS, "invalid_params", { trigger: row.name, reason: `${row.name} is not a trigger on a GitHub repository: run it with admin.trigger.run` });
        }
        const text = String(params["issue"] ?? "").trim();
        this.record(subject, "trigger.fix", `${row.team}/${row.name}`, { issue: text });
        if (!row.enabled) return refuse(FORBIDDEN, "forbidden", { trigger: row.name, reason: `${row.name} is paused: resume it first` });
        const link = /^https?:\/\/[^/]+\/([^/]+\/[^/]+)\/issues\/(\d+)$/.exec(text);
        if (link && link[1]!.toLowerCase() !== repository.toLowerCase()) {
          return refuse(INVALID_PARAMS, "invalid_params", { field: "issue", reason: `that issue is on ${link[1]}, and this trigger works on ${repository}` });
        }
        const number = /^#?\d+$/.test(text) ? Number(text.replace("#", "")) : link ? Number(link[2]) : NaN;
        if (!Number.isInteger(number) || number <= 0) {
          return refuse(INVALID_PARAMS, "invalid_params", { field: "issue", reason: `an issue is its number, or its link, such as https://github.com/${repository}/issues/7` });
        }
        const window = `fix:${row.id}:${number}:${subject}:`;
        const issue = { number, url: `https://github.com/${repository}/issues/${number}`, title: `Issue ${number}` };
        const event = { github: { event: "fix", action: null, delivery: null }, repository, sender: subject, issue };
        return { result: this.byHand(row, subject, window, event, { repository, issue }) };
      }

      case "admin.runs.list": {
        if (!admin) return notAdmin;
        const filter = this.filterOf(params);
        let teams = this.visible(subject);
        if (typeof filter["team"] === "string") {
          const found = this.fetchTeam(subject, filter["team"]);
          if ("error" in found) return found;
          teams = [found.team];
        }
        const names = teams.map((t) => t.name);
        let rows = this.runRows.filter((r) => names.includes(r.team));
        if (typeof filter["trigger"] === "string") rows = rows.filter((r) => r.trigger === filter["trigger"]);
        rows = [...rows].sort((a, b) => b.fired_at.localeCompare(a.fired_at));
        const limit = typeof filter["limit"] === "number" ? filter["limit"] : 50;
        return { result: rows.slice(0, limit).map((r) => ({ ...r })) };
      }

      case "admin.run.review": {
        if (!admin) return notAdmin;
        const names = this.visible(subject).map((t) => t.name);
        const row = this.runRows.find((r) => r.session_id === params["session_id"] && names.includes(r.team));
        if (!row) return refuse(NOT_FOUND, "not_found", { session_id: params["session_id"] });
        row.reviewed_by = subject;
        row.reviewed_at = new Date().toISOString();
        this.record(subject, "run.review", row.session_id!, {});
        return { result: { session_id: row.session_id, reviewed_by: subject } };
      }

      case "admin.sessions.list": {
        if (!admin) return notAdmin;
        const filter = this.filterOf(params);
        let rows = this.sessionsFor(subject);
        if (typeof filter["profile"] === "string") rows = rows.filter((s) => s.profile === filter["profile"]);
        if (typeof filter["agent"] === "string") rows = rows.filter((s) => (s.agent ?? "build") === filter["agent"]);
        if (filter["state"] !== undefined) {
          const states = [filter["state"]].flat();
          rows = rows.filter((s) => states.includes(s.state));
        }
        if (filter["needs_review"] === true || filter["needs_review"] === "true") rows = rows.filter((s) => s.origin !== "user" && !s.reviewed);
        // A `team` in the filter is declared by the plane's schema and not applied by it.
        rows = [...rows].sort((a, b) => b.last_active_at.localeCompare(a.last_active_at));
        const limit = typeof filter["limit"] === "number" ? filter["limit"] : 200;
        return { result: rows.slice(0, limit).map((s) => this.sessionJson(s)) };
      }

      // A session parked for its agent moved to one its profile offers (troupe #1267), and
      // every session on a profile across a rename: asleep again, audited one row each.
      case "admin.sessions.agent.set": {
        if (!admin) return notAdmin;
        const session = this.sessionsFor(subject).find((s) => s.id === params["session_id"]);
        if (!session) return refuse(NOT_FOUND, "not_found", { session_id: params["session_id"] });
        if (session.state !== "read_only" || session.failed_reason !== "agent_not_here") {
          return refuse(CONFLICT, "conflict", { reason: "this session is not parked for its agent, so there is nothing to move it from", state: session.state });
        }
        const agent = String(params["agent"] ?? "");
        const offered = this.offeredPrimaries(session.profile);
        if (!offered.includes(agent)) return refuse(INVALID_PARAMS, "invalid_params", { field: "agent", agent, agents: offered, reason: notOffered(session.profile, agent, offered) });
        this.moveAgent(subject, session, agent, "admin");
        return { result: this.sessionJson(session) };
      }

      case "admin.sessions.agent.move": {
        if (!admin) return notAdmin;
        const [profile, from, to] = [String(params["profile"] ?? ""), String(params["from"] ?? ""), String(params["to"] ?? "")];
        const offered = this.offeredPrimaries(profile);
        if (!offered.includes(to)) return refuse(INVALID_PARAMS, "invalid_params", { field: "to", agent: to, agents: offered, reason: notOffered(profile, to, offered) });
        if (from === to) return refuse(INVALID_PARAMS, "invalid_params", { field: "to", reason: `from and to are the same agent, ${from}` });
        const named = this.sessionsFor(subject).filter((s) => s.profile === profile && (s.agent ?? "build") === from && s.state !== "erased" && s.state !== "erasure_pending");
        const parkedOrAsleep = named.filter((s) => s.state === "dormant" || (s.state === "read_only" && s.failed_reason === "agent_not_here"));
        for (const s of parkedOrAsleep) this.moveAgent(subject, s, to, "bulk");
        return { result: { profile, from, to, moved: parkedOrAsleep.length, running: named.filter((s) => s.state === "active").length, refused: [] } };
      }

      case "admin.session.erase.preview":
      case "admin.session.erase": {
        if (!admin) return notAdmin;
        const id = params["session_id"];
        if (typeof id !== "string") return refuse(INVALID_PARAMS, "invalid_params", { method, missing: ["session_id"] });
        const session = this.sessionsFor(subject).find((s) => s.id === id);
        if (!session) return refuse(NOT_FOUND, "not_found", { session_id: id });
        if (method === "admin.session.erase.preview") {
          const forks = this.sessions.filter((s) => s.parent === id && s.state !== "erased");
          return {
            result: {
              session_id: id,
              owner: session.owner,
              ...this.ownerName(session.owner),
              profile: session.profile,
              object_bytes: session.object_bytes,
              workspace_bytes: session.workspace_bytes,
              survivors: forks.map((f) => f.id),
              survivor_count: forks.length,
              confirm: id,
            },
          };
        }
        this.record(subject, "session.erase", id, { profile: session.profile });
        session.state = "erased";
        return { result: { session_id: id, head_hash: `sha256:${id.replace(/[^0-9a-f]/g, "").padEnd(16, "0")}`, state: "erased" } };
      }

      case "admin.audit.verify":
        if (role !== "platform_admin") return notPlatform;
        return { result: { checked: this.audit.length, unchained: 0, from: this.audit[0]?.occurred_at ?? null, result: "ok" } };

      case "admin.settings.list":
        if (!admin) return notAdmin;
        return {
          result: {
            groups: GROUPS.map((g) => (g.key === "assistant" ? { ...g, note: this.assistantNote() } : g)),
            settings: SETTINGS.map((s) => this.describe(s)),
            ladder: ["deployment", "platform", "team", "profile", "session"],
            laddered: Object.keys(LADDERED).sort(),
          },
        };

      case "admin.setting.put":
      case "admin.setting.reset": {
        if (role !== "platform_admin") return notPlatform;
        const key = String(params["key"] ?? "");
        const setting = SETTINGS.find((s) => s.key === key);
        if (!setting) return refuse(NOT_FOUND, "not_found", { setting: key });
        if (setting.editable === false) return refuse(INVALID_PARAMS, "invalid_params", { setting: key, reason: "this one belongs to the deployment and cannot be changed from here" });
        const before = this.valueOf(setting);
        if (method === "admin.setting.reset") {
          this.stored.delete(key);
        } else {
          const parsed = this.parse(setting, params["value"]);
          if ("error" in parsed) return refuse(INVALID_PARAMS, "invalid_params", { setting: key, reason: parsed.error });
          this.stored.set(key, parsed.value);
        }
        const value = this.valueOf(setting);
        const changes = diff({ [key]: before }, { [key]: value });
        this.record(subject, method === "admin.setting.put" ? "setting.put" : "setting.reset", key, changes);
        return { result: { key, value, effect: "Takes effect on the next request.", changes } };
      }

      case "admin.setting.effective": {
        if (!admin) return notAdmin;
        const key = String(params["key"] ?? "");
        let team: FakeTeam | null = null;
        if (params["team"] !== undefined) {
          const found = this.fetchTeam(subject, params["team"]);
          if ("error" in found) return found;
          team = found.team;
        }
        if (!LADDERED[key]) return refuse(NOT_FOUND, "not_found", { setting: key, reason: "not a setting more than one rung decides", laddered: Object.keys(LADDERED).sort() });
        return { result: { ...this.effective(key, team), team: team?.name ?? null } };
      }

      case "admin.clients.get": {
        if (!admin) return notAdmin;
        // A team admin's fleet is their teams' people; a platform admin's, everybody's.
        const people = role === "platform_admin" ? null : new Set(this.visible(subject).flatMap((t) => t.members.map((m) => m.subject)));
        const fleet = Object.fromEntries(
          COMPONENTS.map((c) => {
            const rows = this.seen
              .filter((s) => s.component === c && (!people || people.has(s.subject)))
              .map(({ component: _component, ...s }) => ({ ...s, standing: standing(this.policies[c]!, s.version) }));
            return [c, { ...counts(rows.map((r) => r.standing)), people: rows }];
          }),
        );
        return { result: { clients: Object.fromEntries(COMPONENTS.map((c) => [c, { component: c, ...this.policies[c] }])), fleet } };
      }

      case "admin.clients.put": {
        if (role !== "platform_admin") return notPlatform;
        const component = String(params["component"] ?? "");
        if (!COMPONENTS.includes(component)) {
          return refuse(INVALID_PARAMS, "invalid_params", { field: "component", reason: `a policy is held for ${COMPONENTS.join(", ")}; not "${component}"` });
        }
        const policy = (params["policy"] ?? {}) as Record<string, unknown>;
        const current = this.policies[component]!;
        const next = { ...current, blocked: [...current.blocked] };
        for (const key of ["recommended", "minimum"] as const) {
          if (!(key in policy)) continue;
          const v = policy[key];
          if (v === null || v === "") next[key] = null;
          else {
            const m = typeof v === "string" ? VERSION.exec(v.trim()) : null;
            if (!m) return refuse(INVALID_PARAMS, "invalid_params", { field: key, reason: `${key} ${JSON.stringify(v)} is not a version, as releases are numbered (0.13.0-beta)` });
            next[key] = m[1]!;
          }
        }
        if ("blocked" in policy) {
          const list = policy["blocked"] ?? [];
          if (!Array.isArray(list)) return refuse(INVALID_PARAMS, "invalid_params", { field: "blocked", reason: "blocked is a list of versions" });
          const versions: string[] = [];
          for (const v of list) {
            const m = typeof v === "string" ? VERSION.exec(v.trim()) : null;
            if (!m) return refuse(INVALID_PARAMS, "invalid_params", { field: "blocked", reason: `${JSON.stringify(v)} is not a version, as releases are numbered (0.13.0-beta)` });
            if (!versions.includes(m[1]!)) versions.push(m[1]!);
          }
          next.blocked = versions;
        }
        if (next.recommended && next.minimum && older(next.recommended, next.minimum)) {
          return refuse(INVALID_PARAMS, "invalid_params", { field: "minimum", reason: `the minimum ${next.minimum} is newer than the recommended version ${next.recommended}` });
        }
        if (next.recommended && next.blocked.includes(next.recommended)) {
          return refuse(INVALID_PARAMS, "invalid_params", { field: "recommended", reason: `the recommended version ${next.recommended} is blocked` });
        }
        const fields = (p: Policy) => ({ recommended: p.recommended, minimum: p.minimum, blocked: p.blocked });
        const changes = diff(fields(current), fields(next));
        const affected = counts(this.seen.filter((s) => s.component === component).map((s) => standing(next, s.version)));
        // A dry run makes every check and answers the same, and writes and audits nothing.
        if (params["dry_run"] === true) return { result: { component, ...next, updated_by: subject, changes, affected, dry_run: true } };
        this.policies[component] = { ...next, updated_by: subject, updated_at: new Date().toISOString() };
        this.record(subject, "clients.put", component, { ...changes, affected });
        return { result: { component, ...this.policies[component], changes, affected, dry_run: false } };
      }

      case "admin.audit.list": {
        if (!admin) return notAdmin;
        // Newest first, narrowed as the plane narrows: by actor, by kind (the action's first
        // word) and by subject, at most `limit` rows, a hundred where none is given.
        const filter = this.filterOf(params);
        let rows = [...this.audit].reverse();
        if (typeof filter["actor"] === "string") rows = rows.filter((r) => r.actor === filter["actor"]);
        if (typeof filter["kind"] === "string") rows = rows.filter((r) => r.subject_kind === filter["kind"]);
        if (typeof filter["subject_id"] === "string") rows = rows.filter((r) => r.subject_id === filter["subject_id"]);
        const limit = typeof filter["limit"] === "number" ? filter["limit"] : 100;
        return {
          result: rows.slice(0, limit).map((r) => {
            const name = this.nameOf(r.actor);
            return name ? { ...r, actor_name: name } : r;
          }),
        };
      }

      case "admin.access.check": {
        if (!admin) return notAdmin;
        const server = params["server"];
        if (typeof server !== "string" || server === "") return refuse(INVALID_PARAMS, "invalid_params", { field: "server", reason: "server is one of the toolkit's MCP servers by name, or built_in", server });
        const asOf = params["as_of"] ?? "last_turn";
        if (asOf !== "last_turn" && asOf !== "now") return refuse(INVALID_PARAMS, "invalid_params", { field: "as_of", reason: "as_of is last_turn or now", as_of: asOf });
        return { result: this.accessCheck(subject, this.filterOf(params), server, asOf) };
      }

      default:
        return refuse(METHOD_NOT_FOUND, "method_not_found", { method });
    }
  }

  // -- teams ---------------------------------------------------------------------------

  // -- memory ----------------------------------------------------------------------------

  /** Which document, and whether the subject may change it, as the plane decides: the organisation's any admin reads and a platform admin changes; a team's is its admins'; a profile's a platform admin's. */
  private memoryOwner(subject: string, scope: unknown, name: unknown): { subject: string; editable: boolean } | Refusal {
    const role = this.role(subject);
    if (scope === "organisation") {
      if (role === "none") return refuse(FORBIDDEN, "forbidden", { required_role: "team_admin" });
      return { subject: "organisation", editable: role === "platform_admin" };
    }
    if (scope === "team") {
      const found = this.fetchTeam(subject, name);
      return "error" in found ? found : { subject: `team/${found.team.name}`, editable: true };
    }
    if (scope === "profile") {
      if (role !== "platform_admin") return refuse(FORBIDDEN, "forbidden", { required_role: "platform_admin" });
      if (!this.profiles.some((p) => p.name === name)) return refuse(NOT_FOUND, "not_found", { profile: name });
      return { subject: `profile/${String(name)}`, editable: true };
    }
    return refuse(INVALID_PARAMS, "invalid_params", { field: "scope", reason: "scope is one of organisation, team, profile", scope });
  }

  /** Whether the subject may decide a proposal: a platform admin any, a team admin their team's. */
  private decides(subject: string, p: FakeProposal): boolean {
    const role = this.role(subject);
    if (role === "platform_admin") return true;
    return p.scope === "team" && this.visible(subject).some((t) => t.name === p.team);
  }

  /** An agent's proposal, as `Memory.Proposals.propose/5` keeps it: what a test or the fake's example starts with. */
  propose(p: Pick<FakeProposal, "scope" | "team" | "topic" | "entry" | "by"> & Partial<FakeProposal>): FakeProposal {
    const base: Omit<FakeProposal, "message"> = {
      id: p.id ?? `p-${this.memoryProposals.length + 1}`,
      session_id: null,
      agent: null,
      where: "pod",
      state: "pending",
      at: new Date().toISOString(),
      decided_by: null,
      decided_at: null,
      reason: null,
      version: null,
      ...p,
    };
    const made = { ...base, message: proposalLine(base) };
    this.memoryProposals.push(made);
    return made;
  }

  /** What a profile's sessions read before its own: the documents of the profiles it extends, the one that extends nothing first. */
  private memoryInherited(name: string): Array<Record<string, unknown>> {
    const chain: string[] = [];
    let at = this.profiles.find((p) => p.name === name)?.extends ?? null;
    while (at && !chain.includes(at) && chain.length < MAX_DEPTH) {
      const parent: string = at;
      chain.unshift(parent);
      at = this.profiles.find((p) => p.name === parent)?.extends ?? null;
    }
    return chain.flatMap((parent) => {
      const current = (this.memory.get(`profile/${parent}`) ?? []).at(-1);
      return current && current.text !== "" ? [{ ...memorySummary(current), profile: parent, text: current.text }] : [];
    });
  }

  // Which running sessions read a document and which are behind the version in force, as
  // `Memory.readers/1` answers it.
  private readersOf(subject: string): Record<string, unknown> {
    const current = (this.memory.get(subject) ?? []).at(-1) ?? null;
    const inForce = current && current.text !== "" ? current.version : 0;
    const sessions = (this.memoryReaders.get(subject) ?? [])
      .map((r) => ({ ...r, ...this.ownerName(r.owner), behind: r.version !== inForce }))
      .sort((a, b) => a.session_id.localeCompare(b.session_id));
    return { version: current?.version ?? 0, behind: sessions.filter((s) => s.behind).length, sessions };
  }

  private memoryRow(scope: "organisation" | "team" | "profile", name: string | null, editable: boolean): Record<string, unknown> {
    const subject = scope === "organisation" ? "organisation" : `${scope}/${name}`;
    const current = (this.memory.get(subject) ?? []).at(-1) ?? null;
    return { scope, name, subject, editable, current: current ? memorySummary(current) : null };
  }

  private fetchTeam(subject: string, name: unknown): { team: FakeTeam } | Refusal {
    const role = this.role(subject);
    if (role === "none") return refuse(FORBIDDEN, "forbidden", { required_role: "team_admin" });
    if (typeof name !== "string") return refuse(INVALID_PARAMS, "invalid_params", { missing: "team" });
    const team = this.teams.get(name);
    // Not found, rather than forbidden, for a team that is not this team admin's: whether it
    // exists is itself something they should not learn.
    if (!team || (role === "team_admin" && !team.admins.includes(subject))) return refuse(NOT_FOUND, "not_found", { team: name });
    return { team };
  }

  private comparable(team: FakeTeam): Record<string, unknown> {
    return Object.fromEntries(TEAM_KEYS.map((k) => [k, (team as unknown as Record<string, unknown>)[k] ?? null]));
  }

  private teamJson(team: FakeTeam): Record<string, unknown> {
    const { principals: _p, triggers: _t, ...shown } = team;
    return { ...shown, effective: Object.keys(LADDERED).sort().map((key) => this.effective(key, team)) };
  }

  /** Draw a team's members from a group too: its people join, once each. */
  private link(team: FakeTeam, group: { external_id: string; display_name: string | null }, by: string): void {
    if (!team.groups.some((g) => g.external_id === group.external_id)) {
      team.groups.push({ external_id: group.external_id, display_name: group.display_name, issuer: "https://idp.example.com", linked_by: by });
    }
    for (const person of this.memberships[group.external_id] ?? []) {
      if (team.members.some((m) => m.subject === person)) continue;
      team.members.push({ subject: person, display_name: this.names[person] ?? null, budget_micros: null, spent_micros: 0, reserved_micros: 0 });
    }
  }

  /** Who is in the group, who keeps the team through another of its groups, and who loses it. */
  private unlinkEffect(team: FakeTeam, groupId: string): Record<string, unknown> & { losing: string[] } {
    const inGroup = new Set(this.memberships[groupId] ?? []);
    const remaining = new Set(team.groups.filter((g) => g.external_id !== groupId).flatMap((g) => this.memberships[g.external_id] ?? []));
    const losing = [...inGroup].filter((p) => !remaining.has(p)).sort();
    return {
      team: team.name,
      group: groupId,
      in_group: inGroup.size,
      keep_access: [...inGroup].filter((p) => remaining.has(p)).length,
      lose_access: losing.length,
      losing,
      sessions_they_can_open: this.sessions.filter((s) => s.state !== "erased" && losing.includes(s.owner)).length,
    };
  }

  // -- profiles and sessions --------------------------------------------------------

  /**
   * A profile's record of use, as `admin.fleet.history` answers it: made up rather than
   * kept, the same for the same period, busy in the working day and quiet at night, the
   * pods' places running out around midday, when a session waits. A profile with no pod
   * has a record of nothing running. `fleetRecords` holds an answer of a test's own by profile.
   */
  private fleetHistory(p: FakeProfile, fromMs: number, toMs: number): Record<string, unknown> {
    const kept = this.fleetRecords[p.name];
    if (kept) return kept;
    const minute = 60_000;
    const start = Math.floor(fromMs / minute) * minute;
    const span = Math.max(Math.floor((Math.floor(toMs / minute) * minute - start) / minute), 1);
    const step = Math.max(Math.ceil(span / 1440), 1);
    const perPod = p.sessions_per_pod || 4;
    const pods = p.pods.filter((x) => !x.gone).length;
    const places = pods * perPod;
    const ceiling = p.max_sessions ?? null;
    const minutes = [];
    let sessionMinutes = 0;
    let podMinutes = 0;
    let atCeiling = 0;
    let waits = 0;
    for (let at = start; at < start + span * minute; at += step * minute) {
      const hour = new Date(at).getUTCHours() + new Date(at).getUTCMinutes() / 60;
      const day = hour >= 8 && hour < 17 ? Math.sin(((hour - 8) / 9) * Math.PI) : 0;
      const active = places === 0 ? 0 : Math.min(places, Math.round(day * places * 1.1));
      const full = places > 0 && active >= places;
      const pending = full ? 1 : 0;
      const waited = pending * step;
      minutes.push({ at: new Date(at).toISOString(), minutes: step, pods, wanted: pods, capacity: places, active, pending, turns: Math.round(active / 3), ceiling, scale_ups: 0, scale_downs: 0, waits: waited, wait_ms_max: waited ? 41_000 : null, refused: 0 });
      sessionMinutes += active * step;
      podMinutes += pods * step;
      if (ceiling !== null && active + pending >= ceiling) atCeiling += step;
      waits += waited;
    }
    const actives = minutes.map((m) => m.active).sort((a, b) => a - b);
    const peak = actives[actives.length - 1] ?? 0;
    return {
      profile: p.name,
      from: new Date(start).toISOString(),
      to: new Date(start + span * minute).toISOString(),
      step_minutes: step,
      kept_days: 30,
      minutes,
      summary: {
        minutes: span,
        peak_active: peak,
        typical_active: actives[Math.floor((actives.length - 1) / 2)] ?? 0,
        peak_turns: Math.round(peak / 3),
        typical_turns: Math.round((actives[Math.floor((actives.length - 1) / 2)] ?? 0) / 3),
        peak_pods: pods,
        minutes_at_ceiling: atCeiling,
        pod_hours: Math.round((podMinutes / 60) * 10) / 10,
        session_hours: Math.round((sessionMinutes / 60) * 10) / 10,
        turn_hours: Math.round((sessionMinutes / 180) * 10) / 10,
        fill: places === 0 ? null : Math.round((sessionMinutes / (podMinutes * perPod)) * 1000) / 1000,
        scale_ups: 0,
        scale_downs: 0,
        starts: Math.round(sessionMinutes / 45),
        start_ms_typical: sessionMinutes ? 4_200 : null,
        start_ms_max: sessionMinutes ? 9_800 : 0,
        waits,
        wait_ms_typical: waits ? 32_000 : null,
        wait_ms_max: waits ? 41_000 : 0,
        refused: 0,
      },
      by_sessions:
        pods === 0
          ? []
          : Array.from({ length: perPod + 1 }, (_, n) => ({
              sessions: n,
              pod_minutes: Math.round(podMinutes / (perPod + 1)),
              memory_bytes_peak: (520 + n * 410) * 1_048_576,
              memory_bytes_typical: (480 + n * 350) * 1_048_576,
              cpu_millicores_peak: 60 + n * 380,
              cpu_millicores_typical: 25 + n * 140,
            })),
    };
  }

  /** Every profile for a platform admin; a team admin's teams' granted ones for a team admin. */
  private profilesFor(subject: string): FakeProfile[] {
    if (this.role(subject) === "platform_admin") return this.profiles;
    const granted = new Set(this.visible(subject).flatMap((t) => t.grants.map((g) => g.profile)));
    return this.profiles.filter((p) => granted.has(p.name));
  }

  /** Every session not erased for a platform admin; their teams' for a team admin. */
  private sessionsFor(subject: string): FakeSession[] {
    const all = this.role(subject) === "platform_admin";
    const teams = new Set(this.visible(subject).map((t) => t.name));
    return this.sessions.filter((s) => s.state !== "erased" && (all || (s.team !== null && teams.has(s.team))));
  }

  // -- a profile that extends another, as `Troupe.Plane.Fleet.Extends` resolves it -------

  /** What a profile wrote: `own` for one that extends another, its own fields otherwise. */
  private writtenOf(p: FakeProfile): Record<string, unknown> {
    if (p.extends) return { ...(p.own ?? {}) };
    return { image: p.image, size_class: p.size_class, max_sessions: p.max_sessions ?? null, budget_micros: p.budget_micros ?? null, warm_workers: p.warm_workers ?? 0, provisioner: p.provisioner, spec: p.spec ?? {} };
  }

  /** What a write that names no parent leaves a profile having written: its fields, the write's over them. */
  private rootWritten(before: FakeProfile | null, attrs: Record<string, unknown>): Record<string, unknown> {
    const base = before ? this.writtenOf({ ...before, extends: null }) : {};
    return { ...base, ...Object.fromEntries(WRITTEN_KEYS.filter((k) => k in attrs).map((k) => [k, attrs[k]])) };
  }

  private childrenOf(name: string): string[] {
    return this.profiles
      .filter((p) => p.extends === name)
      .map((p) => p.name)
      .sort();
  }

  /** Every profile below `name`, each after the one it extends. */
  private descendantsOf(name: string): string[] {
    const out: string[] = [];
    const queue = [name];
    while (queue.length) {
      for (const child of this.childrenOf(queue.shift() as string)) {
        if (out.includes(child)) continue;
        out.push(child);
        queue.push(child);
      }
    }
    return out;
  }

  /** From the profile that extends nothing down to `name`, with what each wrote, or why there is no such chain. */
  private chainOf(name: string, overrides: Record<string, { extends: string | null; written: Record<string, unknown> }>): Array<[string, Record<string, unknown>]> | { missing: string } | { cycle: string[] } {
    const below: Array<[string, Record<string, unknown>]> = [];
    let at: string | null = name;
    while (at) {
      if (below.some(([n]) => n === at) || below.length >= MAX_DEPTH) return { cycle: below.map(([n]) => n) };
      const step: string = at;
      const override: { extends: string | null; written: Record<string, unknown> } | undefined = overrides[step];
      const row = this.profiles.find((p) => p.name === step);
      if (!override && !row) return { missing: step };
      below.unshift([step, override ? override.written : this.writtenOf(row as FakeProfile)]);
      at = override ? override.extends : (row?.extends ?? null);
    }
    return below;
  }

  private resolveProfile(name: string, overrides: Record<string, { extends: string | null; written: Record<string, unknown> }>): (Resolved & { chain: string[]; channels: Array<[string, string]> }) | string {
    const chain = this.chainOf(name, overrides);
    if ("missing" in chain) return `${chain.missing} is extended in this chain and is not a profile on this plane any more`;
    if ("cycle" in chain) return `${chain.cycle.join(" → ")} extend each other in a circle`;
    // Each profile with the channel it follows in effect, for the bundle its pods load.
    const channels: Array<[string, string]> = [];
    const resolved = chain.reduce<Resolved>((parent, [profile, written]) => {
      const merged = mergeExtends(parent, written, profile);
      channels.push([profile, String(rowOf(merged)["channel"])]);
      return merged;
    }, emptyResolved());
    return { ...resolved, chain: chain.map(([n]) => n), channels };
  }

  /** The bundle a profile's pods load, each entry with the profile whose channel gave it, as `effective.bundle` answers. */
  private effectiveBundle(channels: Array<[string, string]>): Record<string, unknown> {
    const composed = composeBundle(channels, (channel) => this.current(channel)?.content ?? null, this.settingText("organisation_channel"));
    const single = composed.composed ? null : this.current(composed.channel);
    return { ...composed, hash: single ? single.hash : null };
  }

  /** A profile's own monthly ceiling as `admin.profile.get` answers `budget`. */
  private budgetOf(p: FakeProfile): Record<string, unknown> {
    let setBy: string | null = p.budget_micros ? p.name : null;
    if (p.budget_micros && p.extends) {
      const resolved = this.resolveProfile(p.name, {});
      if (typeof resolved !== "string") setBy = String(resolved.from["budget_micros"] ?? p.name);
    }
    const unpriced = p.unpriced ? { ...p.unpriced, since: monthStart() } : null;
    return { budget_micros: p.budget_micros ?? null, budget_period: "monthly", set_by: setBy, spent_micros: p.spent_micros ?? 0, reserved_micros: 0, unpriced };
  }

  /** Whether `name` may extend `parent`, in the plane's sentences where it may not. */
  private extendsProblem(name: string, parent: string): string | null {
    if (name === parent) return `${name} cannot extend itself`;
    const above = this.chainOf(parent, {});
    if ("missing" in above) return `${name} extends ${parent}, which is not a profile on this plane: create ${parent} first, or extend another`;
    if ("cycle" in above) return `${above.cycle.join(" → ")} extend each other in a circle`;
    const names = above.map(([n]) => n);
    if (names.includes(name)) return `${name} cannot extend ${parent}, because ${parent} already extends ${name} (${names.join(" → ")}): a profile cannot be its own ancestor`;
    const height = (n: string): number => Math.max(0, ...this.childrenOf(n).map((c) => 1 + height(c)));
    const length = names.length + 1 + height(name);
    if (length > MAX_DEPTH) return `${name} extending ${parent} would make a chain of ${length} profiles (${[...names, name].join(" → ")}), and a chain is at most ${MAX_DEPTH}: extend a profile nearer the one that extends nothing`;
    return null;
  }

  /**
   * The write as the plane reads it: resolved where it names a parent, and for a profile
   * that stops naming one, what it had in effect with the write laid over it.
   */
  private inEffect(name: string, sent: Record<string, unknown>, parent: string | null, before: FakeProfile | null): { attrs: Record<string, unknown>; own: Record<string, unknown> | null; problems?: string[] } | string {
    const own = { ...(before?.extends ? (before.own ?? {}) : {}), ...Object.fromEntries(WRITTEN_KEYS.filter((k) => k in sent).map((k) => [k, sent[k]])) };
    const via = parent ?? before?.extends ?? null;
    if (!via) return { attrs: sent, own: null };
    if (parent) {
      const problem = this.extendsProblem(name, parent);
      if (problem) return problem;
    }
    const resolved = this.resolveProfile(name, { [name]: { extends: via, written: own } });
    if (typeof resolved === "string") return resolved;
    // A budget above the one it has from above is refused, as the plane refuses it.
    const wrote = own["budget_micros"];
    const ceiling = resolved.attrs["budget_micros"];
    const source = resolved.from["budget_micros"];
    if (parent && typeof wrote === "number" && wrote > 0 && typeof ceiling === "number" && source !== name && ceiling < wrote) {
      const dollars = `$${(ceiling / 1_000_000).toFixed(2)}`;
      return `${name} has a monthly budget of ${dollars} from ${String(source)}, and a profile that extends another can only lower its budget: set ${name}'s at or below ${dollars}, or raise ${String(source)}'s`;
    }
    const { channel: _channel, ...row } = rowOf(resolved);
    return { attrs: { ...row, name }, own: parent ? own : null, problems: parent ? resolved.problems : [] };
  }

  /** Each profile below `name` as this write would leave it: its diff, the policy's verdict, and what would refuse the write. */
  private effectsBelow(name: string, write: { extends: string | null; written: Record<string, unknown> }): Array<{ name: string; changes: Changes; policy: unknown; problem: string | null }> {
    return this.descendantsOf(name).map((child) => {
      const current = this.profiles.find((p) => p.name === child) ?? null;
      const resolved = this.resolveProfile(child, { [name]: write });
      if (typeof resolved === "string") return { name: child, changes: {}, policy: null, problem: resolved };
      const { channel, ...row } = rowOf(resolved);
      const was = this.comparable_profile(current);
      const llm = ((row["spec"] ?? {}) as Record<string, unknown>)["llm"];
      const llmWrong = typeof llm === "object" && llm !== null ? llmProblem(llm as Record<string, unknown>) : null;
      const policy = this.verdict({ ...row, name: child });
      return {
        name: child,
        changes: diff(was, { ...was, ...row, config_bundle_channel: channel, sessions_per_pod: row["size_class"] === "heavy" ? 2 : 4 }),
        policy,
        problem: llmWrong ? `spec: ${llmWrong}` : policy["allowed?"] ? null : policy.violations.join("; "),
      };
    });
  }

  private profileJson(p: FakeProfile): Record<string, unknown> {
    // What only a row keeps is null in one read from its resource.
    const kept = p.resource
      ? { size_class: null, size_class_summary: null, max_sessions: null, budget_micros: null, warm_workers: null, replicas: null, sessions_per_pod: null, capacity_sessions: null, at_once: null, channel: null }
      : {};
    return {
      ...this.rowJson(p),
      ...kept,
      source: p.resource ? "resource" : "row",
    };
  }

  private rowJson(p: FakeProfile): Record<string, unknown> {
    return {
      name: p.name,
      extends: p.extends ?? null,
      size_class: p.size_class,
      size_class_summary: SIZE_CLASSES[p.size_class] ?? null,
      max_sessions: p.max_sessions ?? null,
      budget_micros: p.budget_micros ?? null,
      warm_workers: p.warm_workers ?? 0,
      gitops: this.gitopsOf(p.gitops),
      replicas: p.replicas,
      sessions_per_pod: p.sessions_per_pod,
      capacity_sessions: p.replicas * p.sessions_per_pod,
      at_once: this.atOnce(p),
      channel: p.channel,
      image: p.image,
      provisioner: p.provisioner,
      missing_guarantees: p.missing_guarantees,
      unenforced: p.unenforced,
      conditions: p.conditions ?? [],
      pods: p.pods,
      capacity: p.pods.reduce((n, pod) => n + pod.capacity, 0),
      active_sessions: p.pods.reduce((n, pod) => n + pod.active_sessions, 0),
    };
  }

  /** What the plane's summary of a session says: no team, no cost, never content. */
  /** A person's name as the plane's identity record has it, where it is more than the subject again. */
  nameOf(subject: string): string | undefined {
    const member = [...this.teams.values()].flatMap((t) => t.members).find((m) => m.subject === subject);
    const name = member?.display_name ?? this.names[subject];
    return name && name !== subject ? name : undefined;
  }

  /**
   * The most sessions a profile's pods could run at once, as `Scaler.at_once/2`: its hosts
   * registered and enabled, or the policy's most replicas, times the size class's sessions.
   */
  atOnce(p: { name: string; provisioner?: string | null; size_class?: string | null }): { sessions: number | null; by: "hosts" | "policy" | null } {
    const perPod = p.size_class === "heavy" ? 2 : 4;
    if (p.provisioner === "ssh") return { sessions: this.hostRows.filter((h) => h.profile === p.name && h.enabled).length * perPod, by: "hosts" };
    return this.policy.maxReplicas ? { sessions: this.policy.maxReplicas * perPod, by: "policy" } : { sessions: null, by: null };
  }

  /** `owner_name` beside an owner, as `Names.decorate` puts it: absent where there is no name. */
  private ownerName(owner: string | null | undefined): { owner_name?: string } {
    const name = owner ? this.nameOf(owner) : undefined;
    return name ? { owner_name: name } : {};
  }

  private sessionJson(s: FakeSession): Record<string, unknown> {
    const ownerName = this.nameOf(s.owner);
    return {
      id: s.id,
      owner: s.owner,
      ...(ownerName ? { owner_name: ownerName } : {}),
      profile: s.profile,
      state: s.state,
      agent: s.agent ?? "build",
      failed_reason: s.failed_reason ?? null,
      visibility: s.visibility,
      epoch: 1,
      last_seq: s.last_seq,
      object_bytes: s.object_bytes,
      workspace_bytes: s.workspace_bytes,
      pinned: s.pinned,
      pinned_by: s.pinned_by,
      lifespan: s.lifespan ?? "normal",
      erases_at: s.erases_at ?? null,
      sensitive: s.sensitive ?? null,
      proposals: s.proposals ?? [],
      last_active_at: s.last_active_at,
      repository: s.repository ?? null,
      github: s.github ?? null,
      ...(s.repositories ? { repositories: s.repositories } : {}),
      memory: this.memoryStanding.get(s.id) ?? null,
      toolkit: s.toolkit ?? null,
      pod: s.pod ?? null,
    };
  }

  /** What the audit compares of a profile, as the plane's `comparable/1` takes it. */
  private comparable_profile(p: FakeProfile | null): Record<string, unknown> {
    if (!p) return {};
    return {
      size_class: p.size_class,
      max_sessions: p.max_sessions ?? null,
      budget_micros: p.budget_micros ?? null,
      warm_workers: p.warm_workers ?? 0,
      provisioner: p.provisioner,
      replicas: p.replicas,
      sessions_per_pod: p.sessions_per_pod,
      config_bundle_channel: p.channel,
      image: p.image,
      spec: p.spec ?? {},
      extends: p.extends ?? null,
    };
  }

  /** A write's fields as the plane's preview compares them: what was sent, and the channel its spec names. */
  private comparable_attrs(attrs: Record<string, unknown>): Record<string, unknown> {
    const spec = attrs["spec"];
    if (typeof spec !== "object" || spec === null) return { ...attrs };
    const channel = (spec as Record<string, unknown>)["configBundleChannel"];
    return { ...attrs, config_bundle_channel: typeof channel === "string" && channel !== "" ? channel : "stable" };
  }

  /** What the plane refuses of a profile before it writes one, in its words. */
  private profileRefusal(attrs: Record<string, unknown>): Refusal | null {
    const spec = (attrs["spec"] ?? {}) as Record<string, unknown>;
    const storage = spec["storage"];
    const derived = ["replicas", "sessionsPerPod", "sessions_per_pod", "resources", "storage"].filter((k) =>
      k === "storage"
        ? "storage" in attrs || (storage !== undefined && (typeof storage !== "object" || storage === null || Object.keys(storage).some((s) => s !== "storageClassName")))
        : k in attrs || k in spec,
    );
    if (derived.length) {
      return refuse(INVALID_PARAMS, "invalid_params", { reason: "the plane writes these; set size_class, max_sessions and warm_workers instead", not_yours: derived });
    }
    if ("config_bundle_channel" in attrs) {
      return refuse(INVALID_PARAMS, "invalid_params", { reason: "a profile's bundle channel is spec.configBundleChannel, which its pods follow", not_yours: ["config_bundle_channel"] });
    }
    if (typeof attrs["image"] !== "string" || attrs["image"] === "") return refuse(INVALID_PARAMS, "invalid_params", { reason: "image: can't be blank" });
    const llm = spec["llm"];
    if (typeof llm === "object" && llm !== null) {
      const cap = (llm as Record<string, unknown>)["maxTokens"];
      if (cap !== undefined && cap !== null && !(Number.isInteger(cap) && (cap as number) > 0)) {
        return refuse(INVALID_PARAMS, "invalid_params", { reason: `spec: llm.maxTokens must be a whole number of tokens above 0, not ${JSON.stringify(cap)}` });
      }
      const effort = (llm as Record<string, unknown>)["maxEffort"];
      if (effort !== undefined && effort !== null && !EFFORTS.includes(effort as string)) {
        return refuse(INVALID_PARAMS, "invalid_params", { reason: `spec: llm.maxEffort must be one of ${EFFORTS.join(", ")}` });
      }
      const problem = llmProblem(llm as Record<string, unknown>);
      if (problem) return refuse(INVALID_PARAMS, "invalid_params", { reason: `spec: ${problem}` });
    }
    const verdict = this.verdict(attrs);
    if (!verdict["allowed?"]) return refuse(INVALID_PARAMS, "invalid_params", { policy_violations: verdict.violations });
    return null;
  }

  /** What the cluster policy makes of a profile: its image's repository, and the hosts its egress names. */
  private verdict(attrs: Record<string, unknown>): { "allowed?": boolean; violations: string[] } {
    const violations: string[] = [];
    const image = attrs["image"];
    if (typeof image === "string" && image !== "release" && !this.policy.imageRepositories.some((r) => image === r || image.startsWith(`${r}/`) || image.startsWith(`${r}:`) || image.startsWith(`${r}@`))) {
      violations.push(`image ${image} is not from a repository the cluster policy allows (${this.policy.imageRepositories.join(", ")})`);
    }
    const egress = ((attrs["spec"] ?? {}) as Record<string, unknown>)["egress"] as Record<string, unknown> | undefined;
    for (const host of (egress?.["fqdns"] as string[] | undefined) ?? []) {
      if (!this.egressAllowed(host)) violations.push(`egress to ${host} is not a host the cluster policy allows`);
    }
    return { "allowed?": violations.length === 0, violations };
  }

  /**
   * `admin.session.access`, composed as the plane composes it (troupe #1563) from what the
   * fake hands a pod: the toolkit's servers and tool lists, the profile's egress and
   * identities, the server's permission as the agent's, a few profile rules (`FAKE_RULES`),
   * and the row's sensitive mark. Seven layers per tool, the strictest wins; `last_turn`
   * reads the row's toolkit record where it has one the fake still holds, else `now` with
   * the reason. A `tools: all` server has no rows, as on the plane, and says it is not listed.
   */
  private sessionAccess(subject: string, params: Record<string, unknown>): Answer {
    const id = params["session_id"];
    if (typeof id !== "string") return refuse(INVALID_PARAMS, "invalid_params", { method: "admin.session.access", missing: ["session_id"] });
    const session = this.sessionsFor(subject).find((s) => s.id === id);
    if (!session) return refuse(NOT_FOUND, "not_found", { session_id: id });
    if (session.visibility === "private") {
      return refuse(INVALID_PARAMS, "invalid_params", { field: "session_id", reason: "a private session runs on its owner's computer under their own configuration, which the plane does not read" });
    }
    const asked = params["as_of"] ?? "last_turn";
    if (asked !== "last_turn" && asked !== "now") return refuse(INVALID_PARAMS, "invalid_params", { field: "as_of", reason: "as_of is last_turn or now", as_of: asked });
    const profile = this.profiles.find((p) => p.name === session.profile);
    if (!profile) return refuse(NOT_FOUND, "not_found", { profile: session.profile, reason: `the plane has no record of the profile ${session.profile}, so it cannot say what sessions on it get` });
    const channel = profile.channel ?? "stable";

    // The reading: the turn's toolkit where the row records one the fake still holds.
    let as_of: "last_turn" | "now" = asked;
    let reason: string | null = null;
    let bundle = this.current(channel);
    let turnAt: string | null = null;
    if (asked === "last_turn") {
      const record = session.toolkit;
      const held = record ? (this.bundles.get(channel) ?? []).find((b) => b.version === record.version && !b.retired_at) : undefined;
      if (!record) {
        as_of = "now";
        reason = "the session has no recorded turn, so this is what it would get now";
      } else if (!held) {
        as_of = "now";
        reason = `toolkit v${record.version}, which the last turn ran with, is no longer on the plane, so this is what it would get now`;
      } else {
        bundle = held;
        turnAt = record.at;
      }
    }

    const agent = session.agent ?? "build";
    const sensitiveNow = Boolean(session.sensitive);
    const spec = (profile.spec ?? {}) as Record<string, unknown>;
    const bundled = (bundle?.content["mcp_servers"] ?? []) as Array<Record<string, unknown>>;
    const own = (Array.isArray(spec["mcpServers"]) ? spec["mcpServers"] : []) as Array<Record<string, unknown>>;
    const servers = [...bundled, ...own.filter((o) => !bundled.some((b) => b["name"] === o["name"]))];
    const egress = ((spec["egress"] as { fqdns?: string[] } | undefined)?.fqdns ?? []) as string[];
    const identities = new Map((Array.isArray(spec["mcpIdentities"]) ? (spec["mcpIdentities"] as Array<Record<string, unknown>>) : []).map((i) => [String(i["server"]), i]));
    const rules = FAKE_RULES[profile.name] ?? [];
    const toolkitSource = bundle ? `toolkit v${bundle.version}` : "harness";
    const profileSource = `profile ${profile.name}`;
    const ok = (n: number, layer: string, value: string, source: string) => ({ n, layer, mark: "ok", value, source });
    const no = (n: number, layer: string, value: string, source: string) => ({ n, layer, mark: "no", value, source });
    const ask = (n: number, layer: string, value: string, source: string) => ({ n, layer, mark: "ask", value, source });
    const na = (n: number, layer: string, value: string) => ({ n, layer, mark: "na", value, source: "harness" });
    type Layer = { n: number; layer: string; mark: string; value: string; source: string };

    // What a rule says of `server.tool` or a built-in's name: the most specific covering rule.
    const ruleOn = (subjectName: string, server: string | null): { action: string; text: string } | null => {
      const covering = rules.filter((r) => r.text === subjectName || (server !== null && (r.text === `mcp(${server})` || r.text === `mcp(${server}.${subjectName})`)));
      const strictest = ["deny", "ask", "allow"].find((a) => covering.some((r) => r.action === a));
      const rule = covering.find((r) => r.action === strictest);
      return rule ?? null;
    };
    // Refused once the session is sensitive: a server tool not marked read-only, and the fetch.
    const refusedOnce = (server: string | null, tool: string, readOnly: boolean) => (server === null ? tool === "web_fetch" : !readOnly);

    const rows: Array<Record<string, unknown>> = [];
    const once: string[] = [];
    const judge = (server: string | null, tool: string, layers: Layer[], readOnly: boolean, rule: { action: string; text: string } | null) => {
      const refused = layers.find((l) => l.mark === "no");
      const agentLayer = layers.find((l) => l.layer === "agent");
      let verdict: string;
      let decidedBy: string;
      if (refused) {
        verdict = "refused";
        decidedBy =
          refused.layer === "toolkit_tools" ? "the toolkit's tool list leaves it out" : refused.layer === "rules" ? `profile rule: ${refused.value}` : refused.layer === "sensitive" ? "refused since the session turned sensitive" : refused.value;
      } else if (rule?.action === "ask") {
        verdict = "ask";
        decidedBy = `profile rule: ask ${rule.text}`;
      } else if (rule?.action === "allow") {
        verdict = "allowed";
        decidedBy = `profile rule: allow ${rule.text}`;
      } else if (agentLayer?.mark === "ask") {
        verdict = "ask";
        decidedBy = `the agent asks first (${agentLayer.value})`;
      } else {
        verdict = "allowed";
        decidedBy = "every layer allows";
      }
      const onceRefused = refusedOnce(server, tool, readOnly) && !sensitiveNow;
      if (onceRefused && verdict !== "refused") decidedBy += "; refused once sensitive";
      if (refusedOnce(server, tool, readOnly)) once.push(server === null ? tool : `${server}.${tool}`);
      rows.push({ server: server ?? "built_in", tool, verdict, decided_by: decidedBy, layers });
    };
    const sensitiveLayer = (server: string | null, tool: string, readOnly: boolean): Layer => {
      if (!refusedOnce(server, tool, readOnly)) return ok(7, "sensitive", sensitiveNow ? "sensitive; no rule names it" : "not sensitive; no effect", "session");
      return sensitiveNow ? no(7, "sensitive", "refused: the session is sensitive", "session") : ask(7, "sensitive", "not sensitive now; refused once it is", "session");
    };

    // The harness's own tools, each with its default permission, as the protocol carries them.
    for (const [tool, permission] of Object.entries(BUILT_IN_DEFAULTS)) {
      const rule = ruleOn(tool, null);
      const layers: Layer[] = [
        na(1, "toolkit_server", "a built-in tool, no server"),
        na(2, "toolkit_tools", "not applicable"),
        na(3, "reach", "not applicable"),
        na(4, "identity", "not applicable"),
        permission === "ask" ? ask(5, "agent", `${agent}: ask`, `agent ${agent}`) : ok(5, "agent", `${agent}: auto`, `agent ${agent}`),
        rule?.action === "deny" ? no(6, "rules", `deny ${rule.text}`, profileSource) : rule ? ask(6, "rules", `${rule.action} ${rule.text}`, profileSource) : ok(6, "rules", "no organisation or profile rule matches; no person's own rules apply on a pod", profileSource),
        sensitiveLayer(null, tool, tool !== "web_fetch"),
      ];
      judge(null, tool, layers, tool !== "web_fetch", rule);
    }

    const serverRows = servers.map((server) => {
      const name = String(server["name"]);
      const url = String(server["url"] ?? "");
      const host = url ? new URL(url).hostname : null;
      const mode = String(server["credential_mode"] ?? server["credentialMode"] ?? "profile");
      const listed = Array.isArray(server["tools"]) ? (server["tools"] as string[]) : null;
      const fromBundle = bundled.includes(server);
      const source = fromBundle ? toolkitSource : profileSource;
      const known = FAKE_MCP_TOOLS[name] ?? FAKE_MCP_TOOLS["*"] ?? [];
      // The rows: the listed tools, and a tool a rule names that the list leaves out.
      const named = rules.flatMap((r) => (r.text.startsWith(`mcp(${name}.`) ? [r.text.slice(name.length + 5, -1)] : []));
      const tools = listed ? [...new Set([...listed, ...named])] : named;
      for (const tool of tools) {
        const readOnly = known.find((t) => t.name === tool)?.read_only ?? true;
        const rule = ruleOn(tool, name);
        const inList = listed === null || listed.includes(tool);
        const reach = host !== null && (egress.includes(host) || host.endsWith(".svc"));
        const identity: Layer =
          mode === "client_credentials"
            ? identities.has(name)
              ? ok(4, "identity", `as the profile's client ${String(identities.get(name)?.["clientId"])}`, profileSource)
              : no(4, "identity", `no mcpIdentities entry for ${name}, so the profile has no client to call it as`, profileSource)
            : mode === "person"
              ? this.connected.has(`${session.owner}|${name}`)
                ? ok(4, "identity", "as the session's owner, with the credential they connected", "session")
                : no(4, "identity", `its owner has not connected ${name}`, "session")
              : ok(4, "identity", `as the profile: its credential ${String(server["credential_ref"] ?? server["credentialRef"] ?? "")}`.trim(), profileSource);
        const layers: Layer[] = [
          ok(1, "toolkit_server", `${name} at ${host ?? "no host"}`, source),
          inList ? ok(2, "toolkit_tools", listed ? "listed" : "the toolkit lists none by name", source) : no(2, "toolkit_tools", `not in the list of ${name}'s tools`, source),
          reach ? ok(3, "reach", `pod may reach ${host}`, profileSource) : no(3, "reach", `the profile's egress does not name ${host}`, profileSource),
          identity,
          server["permission"] === "ask" ? ask(5, "agent", `${agent}: ask before ${name}'s tools`, `agent ${agent}`) : ok(5, "agent", `${agent}: auto`, `agent ${agent}`),
          rule?.action === "deny" ? no(6, "rules", `deny ${rule.text}`, profileSource) : rule ? ask(6, "rules", `${rule.action} ${rule.text}`, profileSource) : ok(6, "rules", "no organisation or profile rule matches; no person's own rules apply on a pod", profileSource),
          sensitiveLayer(name, tool, readOnly),
        ];
        judge(name, tool, layers, readOnly, rule);
      }
      return { server: name, host, credential: mode, offered: true, why: null, tools: listed ?? "all", listed: listed !== null };
    });

    const count = (verdict: string) => rows.filter((r) => r["verdict"] === verdict).length;
    return {
      result: {
        session_id: id,
        agent,
        as_of,
        reason,
        read: {
          toolkit: bundle ? { channel, version: bundle.version, hash: bundle.hash, at: as_of === "last_turn" ? turnAt : null } : null,
          profile: { name: profile.name, generation: 1, updated_at: null },
          at: new Date().toISOString(),
        },
        sensitive: { now: sensitiveNow, since: session.sensitive?.at ?? null, by: session.sensitive?.by ?? null, how: session.sensitive?.how ?? null, refused_once: once },
        summary: { servers: serverRows.length, allowed: count("allowed"), ask: count("ask"), refused: count("refused") },
        servers: serverRows,
        tools: rows,
        own_rules: "none_on_platform",
      },
    };
  }

  /**
   * `admin.mcp.call`, stepped as a pod answers it: each server offers the tools in
   * `FAKE_MCP_TOOLS`, a client_credentials one fails at its token, a person one is explained,
   * a profile with no healthy pod says so, and a tool not marked read-only waits for its name.
   */
  private mcpCall(subject: string, params: Record<string, unknown>): Answer {
    const profile = this.profiles.find((x) => x.name === params["profile"]);
    if (!profile) return refuse(NOT_FOUND, "not_found", { profile: params["profile"] });
    const bundled = (this.current(profile.channel ?? "stable")?.content["mcp_servers"] ?? []) as Array<Record<string, unknown>>;
    const own = (Array.isArray(profile.spec?.["mcpServers"]) ? profile.spec["mcpServers"] : []) as Array<Record<string, unknown>>;
    const servers = [...bundled, ...own.filter((o) => !bundled.some((b) => b["name"] === o["name"]))];
    const name = params["server"];
    const server = servers.find((x) => x["name"] === name);
    if (!server) return refuse(NOT_FOUND, "not_found", { profile: profile.name, server: name, servers: servers.map((x) => x["name"]), reason: `${profile.name}'s pods load no MCP server named ${String(name)}` });
    const args = params["arguments"] ?? {};
    if (typeof args !== "object" || args === null || Array.isArray(args)) return refuse(INVALID_PARAMS, "invalid_params", { field: "arguments", reason: "arguments is a JSON object" });
    const tool = typeof params["tool"] === "string" ? params["tool"] : null;
    const mode = String(server["credential_mode"] ?? server["credentialMode"] ?? "profile");
    const url = String(server["url"]);
    const base = { profile: profile.name, server: String(name), tool, mode, url };
    const at = (n: number) => new Date(Date.UTC(2026, 9, 13, 9, 0, n)).toISOString();
    const step = (n: number, stepName: string, outcome: string, detail: Record<string, unknown>, ms: number) => ({ name: stepName, started_at: at(n), duration_ms: ms, outcome, detail });
    const done = (answer: Record<string, unknown>) => {
      this.record(subject, "mcp.call", profile.name, { server: base.server, tool, outcome: answer["outcome"], stopped_at: answer["stopped_at"] ?? null, pod: answer["pod"] ?? null });
      return { result: { ...base, ...answer } };
    };

    if (mode === "person") {
      const reason = `${base.server} is called with the credential of the person who runs the session, and the plane holds nobody's, so it cannot be called from here: a session's owner connects it and calls it as themselves`;
      return done({ outcome: "person", pod: null, stopped_at: "credential", steps: [step(0, "credential", "skipped", { mode, reason }, 0)] });
    }
    const pod = profile.pods.find((x) => x.healthy && !x.gone && !x.draining) ?? profile.pods.find((x) => x.healthy && !x.gone);
    if (!pod) {
      return done({
        outcome: "no_pod",
        pod: null,
        steps: [],
        stopped_at: null,
        reason: `no pod of ${profile.name} is up, and the call is made from one so that it sees the network and the identity its sessions do: start a session on ${profile.name}, or keep a pod warm, and call again`,
      });
    }
    const host = new URL(url).hostname;
    const request = (method: string, status: number, ms: number) => ({ method, status, duration_ms: ms, headers: { accept: "application/json, text/event-stream", "mcp-protocol-version": "2025-06-18" }, response_headers: { "content-type": "application/json" } });
    const steps: Array<Record<string, unknown>> = [];
    const stop = (stopped: string, extra: Record<string, unknown> = {}) => done({ outcome: extra["confirm"] ? "confirm" : "failed", pod: pod.pod, steps, stopped_at: stopped, ...extra });

    if (mode === "client_credentials") {
      steps.push(step(0, "credential", "failed", { mode, error: `mcp server ${base.server}: the token endpoint login.example.com refused client troupe-${profile.name} (401: invalid_client: the certificate's thumbprint is not registered)` }, 412));
      return stop("credential");
    }
    steps.push(step(0, "credential", "ok", { mode, credential_ref: server["credential_ref"] ?? server["credentialRef"] ?? null, set: true }, 0));
    const egress = { host, allowed: this.egressAllowed(host) };
    if (!egress.allowed) {
      // The network policy drops what it does not allow, so the pod hears nothing back.
      steps.push(step(0, "connection", "failed", { url, host, addresses: ["10.20.0.31"], egress, error: "the MCP server could not be reached: timeout", requests: [{ ...request("initialize", 0, 30_000), status: undefined, error: "timeout" }] }, 30_004));
      return stop("connection");
    }
    steps.push(
      step(0, "connection", "ok", { url, host, addresses: ["10.20.0.14"], egress, protocol_version: "2025-06-18", server_info: { name: base.server, version: "2.4.1" }, requests: [request("initialize", 200, 38), request("notifications/initialized", 202, 6)] }, 51),
    );
    const listed = FAKE_MCP_TOOLS[base.server] ?? FAKE_MCP_TOOLS["*"]!;
    const allowlist = Array.isArray(server["tools"]) ? (server["tools"] as string[]) : null;
    const tools = listed.map((t) => ({ name: t.name, title: t.title, summary: t.summary, read_only: t.read_only, allowed: allowlist === null || allowlist.includes(t.name), input_schema: t.input_schema }));
    const chosen = tool === null ? null : listed.find((t) => t.name === tool);
    const discovery: Record<string, unknown> = { tools, requests: [request("tools/list", 200, 44)] };
    if (chosen) discovery["selected"] = { name: chosen.name, title: chosen.title, summary: chosen.summary, read_only: chosen.read_only, input_schema: chosen.input_schema };
    if (tool !== null && !chosen) {
      steps.push(step(1, "discovery", "failed", { ...discovery, error: `${base.server} offers no tool named ${tool}` }, 47));
      return stop("discovery");
    }
    if (chosen && allowlist !== null && !allowlist.includes(chosen.name)) {
      steps.push(step(1, "discovery", "failed", { ...discovery, error: `the bundle's tools list for ${base.server} leaves ${chosen.name} out, so a session on this profile is never offered it` }, 47));
      return stop("discovery");
    }
    steps.push(step(1, "discovery", "ok", discovery, 47));
    if (!chosen) {
      steps.push(step(1, "call", "skipped", { reason: "no tool was named: discovery lists the ones there are" }, 0));
      return done({ outcome: "ok", pod: pod.pod, steps, stopped_at: null });
    }
    const call = { method: "tools/call", params: { name: chosen.name, arguments: args } };
    if (!chosen.read_only && params["confirm"] !== chosen.name) {
      steps.push(step(1, "call", "skipped", { request: call, reason: `${base.server} does not mark ${chosen.name} read-only, so it may change something there: type its name to call it` }, 0));
      return stop("call", { confirm: chosen.name });
    }
    const missing = (chosen.input_schema.required ?? []).filter((k) => !(k in (args as Record<string, unknown>)));
    if (missing.length) {
      const error_object = { code: -32602, message: `${missing.join(", ")} is required` };
      steps.push(step(1, "call", "failed", { request: call, error_object, error: `the MCP server refused: ${error_object.message}`, requests: [request("tools/call", 200, 29)] }, 31));
      return stop("call");
    }
    steps.push(step(1, "call", "ok", { request: call, requests: [request("tools/call", 200, 162)] }, 165));
    return done({ outcome: "ok", pod: pod.pod, steps, stopped_at: null, result: chosen.answer(args as Record<string, unknown>) });
  }

  private egressAllowed(host: string): boolean {
    return this.policy.egress.includes(host) || host.endsWith(".svc") || host.endsWith(".svc.cluster.local");
  }

  /** A server the channel's bundle calls with client credentials that the profile names no identity for. */
  private identityProblems(spec: Record<string, unknown>): string[] {
    const channel = typeof spec["configBundleChannel"] === "string" ? spec["configBundleChannel"] : "stable";
    const servers = ((this.current(channel)?.content["mcp_servers"] ?? []) as Array<Record<string, unknown>>).filter((s) => s["credential_mode"] === "client_credentials");
    const named = new Set(((spec["mcpIdentities"] ?? []) as Array<Record<string, unknown>>).map((i) => i["server"]));
    return servers.filter((s) => !named.has(s["name"])).map((s) => `mcp server ${String(s["name"])} is called with client credentials, and the profile gives it no identity in mcpIdentities`);
  }

  private gitopsOf(g: FakeProfile["gitops"]): Record<string, unknown> | null {
    if (this.mode !== "gitops") return null;
    return { locked: true, source: this.gitopsSource, generation: g?.generation ?? null, problem: g?.problem ?? null, problem_generation: null, reasons: g?.reasons ?? [] };
  }

  /**
   * A run fired by hand, `admin.trigger.run`'s or `admin.trigger.fix`'s, or the one a click
   * under the same `window` less than a minute before already made, on either side of the
   * clock's minute, as `Triggers.fire_by_hand/5` keys it; skipped, saying why, over the
   * trigger's cap.
   */
  private byHand(row: FakeTrigger, subject: string, window: string, event: Record<string, unknown>, extra: Partial<FakeRun>, now = new Date().toISOString()): Record<string, unknown> {
    const key = `${window}${now}`;
    const again = this.runRows
      .filter((r) => r.idempotency_key.startsWith(window) && Math.abs(Date.parse(r.fired_at) - Date.parse(now)) < 60_000)
      .at(-1);
    const live = this.runRows.filter((r) => r.trigger_id === row.id && ["created", "running", "waiting"].includes(r.state)).length;
    const last = row.revisions.at(-1);
    const id = `run-${row.name}-manual-${this.runRows.length + 1}`;
    const skipped = live >= row.concurrency;
    const made: FakeRun = again ?? {
      id,
      team: row.team,
      trigger: row.name,
      trigger_id: row.id,
      idempotency_key: key,
      session_id: skipped ? null : `s-${id}`,
      fired_at: now,
      fired_by: subject,
      source: "manual",
      revision: last?.revision ?? null,
      revision_hash: last?.hash ?? null,
      event,
      state: skipped ? "skipped" : "created",
      status: null,
      done_reason: null,
      failed_reason: null,
      pending_approvals: null,
      pending_questions: null,
      cost_micros: null,
      repository: null,
      issue: null,
      github: null,
      reason: skipped ? `${row.name} allows ${row.concurrency === 1 ? "1 run at once (concurrency), and one is" : `${row.concurrency} runs at once (concurrency), and that many are`} going` : null,
      reviewed_by: null,
      reviewed_at: null,
      ...extra,
    };
    if (!again) {
      this.runRows.push(made);
      row.last_fired_at = now;
    }
    return { run: { ...made }, session_id: made.session_id, state: made.state };
  }

  /** Whether a repository holds the triggers: a gitops plane that did not leave them to the plane. */
  triggersHeld(): boolean {
    return this.mode === "gitops" && this.gitopsTriggers === "repository";
  }

  /** The refusal a write to what a repository holds gets on a gitops plane, the attempt recorded; null on a direct one. */
  heldByRepository(subject: string, action: string, name: string, kind: string): Refusal | null {
    if (kind === "Trigger" ? !this.triggersHeld() : this.mode !== "gitops") return null;
    this.record(subject, action, name, { outcome: "refused", reason: "managed_by_gitops" });
    return refuse(MANAGED_BY_GITOPS, "managed_by_gitops", {
      kind,
      name,
      source: this.gitopsSource,
      reason: `this plane is in gitops mode: a ${kind} is a resource a repository holds${this.gitopsSource ? ` (${this.gitopsSource})` : ""}, and a change to one is a commit there`,
    });
  }

  // -- bundles -------------------------------------------------------------------------

  private bundleSummary(b: FakeBundle): Record<string, unknown> {
    return {
      channel: b.channel,
      version: b.version,
      hash: b.hash,
      summary: bundleSummaryOf(b.content),
      published_at: b.published_at,
      published_by: b.published_by,
      retired_at: b.retired_at,
    };
  }

  private bundleAt(channel: unknown, version: unknown): FakeBundle | null {
    if (typeof channel !== "string") return null;
    const n = typeof version === "string" ? Number(version) : version;
    return (this.bundles.get(channel) ?? []).find((b) => b.version === n) ?? null;
  }

  /** The newest version of a channel that is not retired: what a new session gets. */
  private current(channel: string): FakeBundle | null {
    return [...(this.bundles.get(channel) ?? [])].reverse().find((b) => b.retired_at === null) ?? null;
  }

  private adoption(p: FakeProfile, hash: string): Record<string, unknown> {
    const current = p.pods.filter((pod) => pod.bundle_hash === hash);
    const stale = p.pods.filter((pod) => pod.bundle_hash !== hash).map((pod) => ({ pod: pod.pod, reported: pod.bundle_hash }));
    return { profile: p.name, expected: hash, pods: p.pods.length, current: current.map((pod) => pod.pod), ahead: [], stale, "adopted?": stale.length === 0 && p.pods.length > 0 };
  }

  private bundleState(p: FakeProfile): Record<string, unknown> {
    const channel = p.channel ?? "stable";
    const b = this.current(channel);
    if (!b) return { channel, published: null, "adopted?": null };
    return { channel, published: b.version, ...this.adoption(p, b.hash) };
  }

  // -- access --------------------------------------------------------------------------

  /**
   * `admin.access.check`, as the plane composes it (troupe #1563): the sessions the filter
   * names that this subject may see (active and asleep unless `all`), each read as of its last
   * turn (the toolkit its row records, while that version is published) or now (the channel's
   * current one), the reason where the last turn was asked and not given; the server's tools
   * as the toolkits list them (the harness's own for `built_in`); and a verdict a tool, judged
   * as the gate judges: a server not in the toolkit or a tool not in its list is refused, a
   * sensitive session is refused what the profile's `sensitive.deny` names, else the server's
   * permission asks or allows (`auto`) and a built-in asks where the harness's default does.
   * The exceptions first, in the plane's words; a private session is in `unread`.
   */
  private accessCheck(subject: string, filter: Record<string, unknown>, server: string, asOf: "last_turn" | "now"): Record<string, unknown> {
    let rows = this.sessionsFor(subject);
    if (typeof filter["team"] === "string") rows = rows.filter((s) => s.team === filter["team"]);
    if (typeof filter["profile"] === "string") rows = rows.filter((s) => s.profile === filter["profile"]);
    if (typeof filter["owner"] === "string") rows = rows.filter((s) => s.owner === filter["owner"]);
    if (Array.isArray(filter["session_ids"])) rows = rows.filter((s) => (filter["session_ids"] as unknown[]).includes(s.id));
    rows = rows.filter((s) => filter["state"] === "all" || s.state === "active" || s.state === "dormant");
    rows = [...rows].sort((a, b) => b.last_active_at.localeCompare(a.last_active_at)).slice(0, typeof filter["limit"] === "number" ? filter["limit"] : 200);

    const unread: Array<{ session_id: string; reason: string }> = [];
    const readings: AccessReading[] = [];
    for (const s of rows) {
      const profile = this.profiles.find((p) => p.name === s.profile);
      if (s.visibility === "private") {
        unread.push({ session_id: s.id, reason: "a private session runs on its owner's computer under their own configuration, which the plane does not read, so it has no access the plane can compose" });
      } else if (!profile) {
        unread.push({ session_id: s.id, reason: `the plane has no record of the profile ${s.profile}, so it cannot say what sessions on it get` });
      } else {
        readings.push(this.accessReading(s, profile, asOf));
      }
    }

    const builtIn = server === "built_in";
    const entry = (bundle: FakeBundle | null): Record<string, unknown> | null => ((bundle?.content["mcp_servers"] ?? []) as Array<Record<string, unknown>>).find((e) => e["name"] === server) ?? null;
    const listOf = (e: Record<string, unknown>): string[] | null => (Array.isArray(e["tools"]) ? (e["tools"] as string[]) : null);
    const tools = builtIn ? [...HARNESS_TOOLS] : [...new Set(readings.flatMap((r) => listOf(entry(r.bundle) ?? {}) ?? []))];
    const listed = builtIn || readings.every((r) => entry(r.bundle) === null || listOf(entry(r.bundle)!) !== null);
    const denied = (p: FakeProfile): string[] => {
      const sensitive = (p.spec?.["sensitive"] ?? {}) as Record<string, unknown>;
      return Array.isArray(sensitive["deny"]) ? (sensitive["deny"] as string[]) : [];
    };
    // Whether the profile refuses this tool once a session is sensitive: a built-in by name, an MCP tool by `mcp(server)` or `mcp(server.tool)`, a trailing `*` matching the rest.
    const refusedOnce = (p: FakeProfile, tool: string): boolean =>
      denied(p).some((rule) => {
        if (builtIn) return rule === tool;
        if (!rule.startsWith("mcp(") || !rule.endsWith(")")) return rule === "mcp";
        const pattern = rule.slice(4, -1);
        const text = pattern.includes(".") ? `${server}.${tool}` : server;
        return pattern.endsWith("*") ? text.startsWith(pattern.slice(0, -1)) : text === pattern;
      });
    const judge = (r: { profile: FakeProfile; bundle: FakeBundle | null; sensitive: boolean }, tool: string): "allowed" | "ask" | "refused" => {
      const e = builtIn ? null : entry(r.bundle);
      if (!builtIn && e === null) return "refused";
      if (e && listOf(e)?.includes(tool) === false) return "refused";
      if (r.sensitive && refusedOnce(r.profile, tool)) return "refused";
      if (builtIn) return ASKED_BUILT_INS.has(tool) ? "ask" : "allowed";
      return e!["permission"] === "auto" ? "allowed" : "ask";
    };
    const standing = (r: AccessReading): Record<string, unknown> | null =>
      r.bundle ? { version: r.bundle.version, hash: r.bundle.hash, standing: r.current ? (r.bundle.version < r.current.version ? "behind" : "current") : "unknown" } : null;
    const matrix = readings.map((r) => ({
      session_id: r.session.id,
      title: r.session.title ?? null,
      owner: r.session.owner,
      ...this.ownerName(r.session.owner),
      profile: r.profile.name,
      agent: r.agent,
      as_of: r.as_of,
      reason: r.reason,
      toolkit: standing(r),
      sensitive: r.sensitive,
      verdicts: tools.map((t) => judge(r, t)),
    }));

    const are = (n: number, noun: string) => (n === 1 ? `1 ${noun} is` : `${n} ${noun}s are`);
    const versions = (vs: number[]) => [...new Set(vs)].sort((a, b) => a - b).map((v) => `v${v}`).join(", ");
    const named = builtIn ? "the harness's built-in tools" : server;
    const columns = tools.map((_, i) => matrix.map((row) => row.verdicts[i]!));
    const answer =
      tools.length === 0 && !builtIn
        ? `${matrix.length} sessions; the toolkit does not list ${server}'s tools and no rule or agent names one, so there is no tool to judge: a test call from a pod (admin.mcp.call without a tool) lists them`
        : `${matrix.length} sessions; of ${builtIn ? `the harness's ${tools.length} built-in tools` : `${server}'s ${tools.length} tools`}, ${columns.filter((c) => c.every((v) => v === "allowed")).length} allowed for every session, ${columns.filter((c) => c.includes("ask")).length} ask a person first in at least one, ${columns.filter((c) => c.includes("refused")).length} refused in at least one`;

    const exceptions: Array<{ kind: string; text: string; session_ids: string[] }> = [];
    const behind = readings.filter((r) => standing(r)?.["standing"] === "behind");
    if (behind.length > 0) {
      const ran = behind.some((r) => r.as_of === "last_turn") ? "last ran on" : "would wake on";
      exceptions.push({
        kind: "behind",
        text: `${are(behind.length, "session")} ${ran} toolkit ${versions(behind.map((r) => r.bundle!.version))}, behind the current ${versions(behind.map((r) => r.current!.version))}; a pinned session moves at its next wake once its version is retired or its owner raises it`,
        session_ids: behind.map((r) => r.session.id),
      });
    }
    const sensitive = readings.filter((r) => r.sensitive);
    if (sensitive.length > 0) {
      const refused = [...new Set(sensitive.flatMap((r) => tools.filter((t) => refusedOnce(r.profile, t) && (builtIn || listOf(entry(r.bundle) ?? { tools: [] })?.includes(t)))))];
      exceptions.push({
        kind: "sensitive",
        text: `${are(sensitive.length, "session")} sensitive; ${refused.length === 0 ? `no tool of ${named} is refused once a session is sensitive` : `${named}'s ${refused.join(", ")} refused for them`}`,
        session_ids: sensitive.map((r) => r.session.id),
      });
    }
    const differing = readings.flatMap((r, i) => {
      const plain = tools.map((t) => judge({ profile: r.profile, bundle: r.current, sensitive: false }, t));
      if (tools.length === 0 || plain.join() === matrix[i]!.verdicts.join()) return [];
      const causes = [r.agent !== "build" ? `run as another agent (${r.agent})` : null, r.bundle && r.current && r.bundle.version !== r.current.version ? "on another toolkit version" : null, r.sensitive ? "sensitive" : null].filter((c): c is string => c !== null);
      return [{ id: r.session.id, causes: causes.length ? causes : ["differ for a reason the trace shows"] }];
    });
    if (differing.length > 0) {
      const counted = new Map<string, number>();
      for (const cause of differing.flatMap((d) => d.causes)) counted.set(cause, (counted.get(cause) ?? 0) + 1);
      const said = [...counted].sort(([a], [b]) => a.localeCompare(b)).map(([cause, n]) => `${n} ${cause}`).join(", ");
      exceptions.push({
        kind: "differs",
        text: `${are(differing.length, "session")} answered differently from the profile's plain answer (its default agent on the current toolkit, no grant narrowing, not sensitive): ${said}`,
        session_ids: differing.map((d) => d.id),
      });
    }

    const profiles = [...new Map(readings.map((r) => [r.profile.name, r])).values()].map((r) => ({
      name: r.profile.name,
      generation: r.profile.gitops?.generation ?? 1,
      updated_at: null,
      channel: r.channel,
      current_version: r.current?.version ?? null,
      current_hash: r.current?.hash ?? null,
    }));
    return { server, as_of: asOf, tools, tools_listed: listed, answer, exceptions, sessions: matrix, unread, read: { at: new Date().toISOString(), profiles } };
  }

  /** The toolkit one session is judged on: as of its last turn where its row records one still published, else now, with why. */
  private accessReading(s: FakeSession, profile: FakeProfile, asked: "last_turn" | "now"): AccessReading {
    const channel = profile.channel ?? "stable";
    const current = this.current(channel);
    const reading: AccessReading = { session: s, profile, channel, current, bundle: current, as_of: "now", reason: null, agent: s.agent ?? "build", sensitive: Boolean(s.sensitive) };
    if (asked === "now") return reading;
    const record = s.toolkit ?? null;
    if (!record) return { ...reading, reason: "the session has no recorded turn, so this is what it would get now" };
    const was = this.bundleAt(channel, record.version);
    if (!was) return { ...reading, reason: `toolkit v${record.version}, which the last turn ran with, is no longer on the plane, so this is what it would get now` };
    return { ...reading, bundle: was, as_of: "last_turn" };
  }

  // -- triggers ------------------------------------------------------------------------

  /**
   * Put a Trigger resource in the namespace, as an applier would: its generation moves when
   * its spec does. `reasons` is what the plane's checks would say of it; none is a pass.
   */
  applyTrigger(name: string, spec: Record<string, unknown>, reasons: string[] = []): FakeTriggerResource {
    const existing = this.triggerResources.find((r) => r.name === name);
    if (existing) {
      if (JSON.stringify(existing.spec) !== JSON.stringify(spec)) existing.generation += 1;
      Object.assign(existing, { spec, reasons });
      return existing;
    }
    const made = { name, generation: 1, spec, reasons };
    this.triggerResources.push(made);
    return made;
  }

  /** Take a Trigger resource out of the namespace, as a commit that removes its file does. */
  removeTrigger(name: string): void {
    const at = this.triggerResources.findIndex((r) => r.name === name);
    if (at >= 0) this.triggerResources.splice(at, 1);
  }

  /** The whole document a resource makes: a field it leaves out is that field's default. */
  private resourceDocument(res: FakeTriggerResource): Record<string, unknown> {
    return Object.fromEntries(TRIGGER_KEYS.map((k) => [k, res.spec[k] ?? TRIGGER_DEFAULTS[k] ?? null]));
  }

  private resourceJson(res: FakeTriggerResource, row: FakeTrigger | null, placed: boolean): Record<string, unknown> {
    const [team, name] = res.name.split(".");
    const passes = res.reasons.length === 0;
    let copy: Record<string, unknown> | null = null;
    if (row) {
      const changes = passes ? diff(this.comparable_trigger(row), this.resourceDocument(res)) : null;
      const empty = changes !== null && Object.keys(changes).length === 0;
      const state = !row.copied_from ? "not_copied" : empty ? "copied" : res.generation > (row.copied_generation ?? 0) ? "changed" : changes === null ? "copied" : "differs";
      copy = { state, trigger_id: row.id, copied_generation: row.copied_generation ?? null, diff: changes };
    }
    return {
      resource: res.name,
      team: placed ? team : null,
      name: placed ? name : res.name,
      generation: res.generation,
      principal: res.spec["principal"] ?? null,
      profile: res.spec["profile"] ?? null,
      source: res.spec["source"] ?? null,
      passes,
      reasons: res.reasons,
      copy,
    };
  }

  private comparable_trigger(row: FakeTrigger): Record<string, unknown> {
    return Object.fromEntries(TRIGGER_KEYS.map((k) => [k, (row as unknown as Record<string, unknown>)[k] ?? null]));
  }

  /** What `trigger_put` refuses, in its words: what creating one needs, and each field's rule. */
  private triggerRefusal(team: FakeTeam, attrs: Record<string, unknown>, existing: FakeTrigger | null): Refusal | null {
    if (!existing) {
      for (const needed of ["principal", "profile", "source"]) {
        if (attrs[needed] === undefined || attrs[needed] === null || attrs[needed] === "") return refuse(INVALID_PARAMS, "invalid_params", { missing: needed });
      }
    }
    if ("principal" in attrs && !team.principals.includes(String(attrs["principal"]))) {
      return refuse(INVALID_PARAMS, "invalid_params", { reason: `${String(attrs["principal"])} is not a service principal of ${team.name}` });
    }
    if ("source" in attrs) {
      const source = (attrs["source"] ?? {}) as Record<string, unknown>;
      if (!["schedule", "webhook", "manual"].includes(String(source["kind"]))) return refuse(INVALID_PARAMS, "invalid_params", { reason: "source: has a kind of schedule, webhook, manual" });
      if (source["kind"] === "schedule" && (typeof source["cron"] !== "string" || source["cron"].trim().split(/\s+/).length !== 5)) {
        return refuse(INVALID_PARAMS, "invalid_params", { reason: "source: a schedule's cron is five fields, minute hour day-of-month month day-of-week" });
      }
      if (source["kind"] === "webhook" && source["repository"] !== undefined) {
        if (typeof source["repository"] !== "string" || !/^[A-Za-z0-9][A-Za-z0-9-]*\/[A-Za-z0-9._-]+$/.test(source["repository"])) {
          return refuse(INVALID_PARAMS, "invalid_params", { reason: `source: ${String(source["repository"])} is not a GitHub repository, owner/name` });
        }
        if (!source["label"] && !source["command"] && !source["sweep"]) {
          return refuse(INVALID_PARAMS, "invalid_params", { reason: "source: a GitHub trigger names a label, a command or a sweep, or more than one: what on an issue starts a run" });
        }
        if (source["sweep"] !== undefined && (typeof source["sweep"] !== "string" || source["sweep"].trim().split(/\s+/).length !== 5)) {
          return refuse(INVALID_PARAMS, "invalid_params", { reason: "source: sweep is a five-field cron in UTC" });
        }
        if (source["sweep"] && !source["label"] && !source["query"]) {
          return refuse(INVALID_PARAMS, "invalid_params", { reason: "source: a sweep looks for the trigger's label, or for what a query finds: it has neither" });
        }
        if (source["query"] && !source["sweep"]) return refuse(INVALID_PARAMS, "invalid_params", { reason: "source: a query is what a sweep looks for, and this source has no sweep" });
      }
      if (source["tz"] !== undefined && source["tz"] !== null && source["tz"] !== "" && source["tz"] !== "UTC") {
        return refuse(INVALID_PARAMS, "invalid_params", { reason: `source: ${String(source["tz"])} is not a zone this plane keeps; it keeps UTC` });
      }
    }
    if ("visibility" in attrs && !["private", "team"].includes(String(attrs["visibility"]))) return refuse(INVALID_PARAMS, "invalid_params", { reason: "visibility: is private or team" });
    if ("review" in attrs && !["required", "none"].includes(String(attrs["review"]))) return refuse(INVALID_PARAMS, "invalid_params", { reason: "review: is required or none" });
    if ("concurrency" in attrs && attrs["concurrency"] !== null && !(Number.isInteger(attrs["concurrency"]) && (attrs["concurrency"] as number) >= 1 && (attrs["concurrency"] as number) <= 100)) {
      return refuse(INVALID_PARAMS, "invalid_params", { reason: "concurrency: is 1 to 100" });
    }
    const terms = (attrs["terms"] ?? {}) as Record<string, unknown>;
    if (terms["max_turns"] !== undefined && !(Number.isInteger(terms["max_turns"]) && (terms["max_turns"] as number) >= 1 && (terms["max_turns"] as number) <= 500)) {
      return refuse(INVALID_PARAMS, "invalid_params", { reason: "terms: max_turns is 1 to 500" });
    }
    if (typeof attrs["notify_url"] === "string" && attrs["notify_url"] !== "") {
      const host = hostOf(attrs["notify_url"]);
      if (!host || !/^https?:\/\//.test(attrs["notify_url"])) return refuse(INVALID_PARAMS, "invalid_params", { reason: "notify_url: is an absolute http or https URL" });
      if (!this.egressAllowed(host)) return refuse(INVALID_PARAMS, "invalid_params", { reason: `notify_url: ${host} is not a host this deployment's egress policy allows` });
    }
    return null;
  }

  /** A new revision where the document moved; the last one where it did not, as switching it on or off does not. */
  revise(row: FakeTrigger, by: string, at = new Date().toISOString()): FakeTrigger["revisions"][number] {
    const { enabled: _enabled, ...document } = this.comparable_trigger(row);
    const hash = hashOf(document);
    const last = row.revisions.at(-1);
    if (last && last.hash === hash) return last;
    const made = { revision: (last?.revision ?? 0) + 1, hash, created_by: by, created_at: at, document };
    row.revisions.push(made);
    return made;
  }

  private triggerJson(row: FakeTrigger): Record<string, unknown> {
    const last = row.revisions.at(-1);
    const kind = (row.source ?? {})["kind"];
    const rerun = row.made ? { kind: "rerun", starts_from: { session_id: row.made.session_id, seq: 1 } } : { kind: "prompt" };
    const hasKey = row.has_key ?? (kind === "webhook" && !(row.source ?? {})["repository"]);
    return {
      id: row.id,
      team: row.team,
      name: row.name,
      principal: row.principal,
      own_by: row.own_by ?? null,
      profile: row.profile,
      agent: row.agent,
      enabled: row.enabled,
      source: row.source,
      prompt_template: row.prompt_template,
      terms: row.terms,
      visibility: row.visibility,
      review: row.review,
      notify: row.notify,
      notify_url: row.notify_url,
      concurrency: row.concurrency,
      ...(row.lifespan ? { lifespan: row.lifespan } : {}),
      ...rerun,
      has_key: hasKey,
      key_rotated_at: hasKey ? (row.key_rotated_at ?? row.updated_at) : null,
      key_rotated_by: hasKey ? (row.key_rotated_by ?? row.created_by) : null,
      has_signature: row.signature !== undefined,
      signature: row.signature ?? null,
      last_fired_at: row.last_fired_at,
      created_by: row.created_by,
      updated_at: row.updated_at,
      revision: last ? revisionJson(last) : null,
      copied_from: row.copied_from ?? null,
      copied_generation: row.copied_generation ?? null,
      ...(this.triggersHeld() ? { gitops: { ...this.gitopsOf(row.gitops), resource: `${row.team}.${row.name}` } } : {}),
    };
  }

  /** A list method's narrowing: under `filter`, or the params themselves, as the plane reads either. */
  private filterOf(params: Record<string, unknown>): Record<string, unknown> {
    const filter = params["filter"];
    return typeof filter === "object" && filter !== null ? (filter as Record<string, unknown>) : params;
  }

  // -- the ladder ----------------------------------------------------------------------

  private tightness(spec: Laddered, value: unknown): number {
    if (spec.narrower === "lower") return typeof value === "number" ? value : Infinity;
    return value === false ? 0 : value === true ? 1 : Infinity;
  }

  private opinions(key: string, team: FakeTeam | null): Array<{ rung: string; value: unknown }> {
    const spec = LADDERED[key]!;
    const teamValue = team ? (team as unknown as Record<string, unknown>)[spec.field] : null;
    return [
      { rung: "deployment", value: spec.deployed },
      { rung: "platform", value: this.stored.has(key) ? this.stored.get(key) : null },
      { rung: "team", value: teamValue ?? null },
    ].filter((o) => o.value !== null && o.value !== undefined);
  }

  private ceiling(key: string): unknown {
    const spec = LADDERED[key]!;
    const above = this.opinions(key, null);
    return above.reduce((best, o) => (this.tightness(spec, o.value) < this.tightness(spec, best) ? o.value : best), above[0]!.value);
  }

  private effective(key: string, team: FakeTeam | null): Record<string, unknown> {
    const spec = LADDERED[key]!;
    const opinions = this.opinions(key, team);
    const winner = opinions.reduce((best, o) => (this.tightness(spec, o.value) < this.tightness(spec, best.value) ? o : best), opinions[0]!);
    return { key, field: spec.field, value: winner.value, decided_by: winner.rung, ceiling: this.ceiling(key), opinions, ...naming(key, this.named) };
  }

  // -- settings ------------------------------------------------------------------------

  /** A switch's value as the plane reads it: the stored one, else the deployment's, else off. */
  settingOn(key: string): boolean {
    const setting = SETTINGS.find((s) => s.key === key);
    return setting ? this.valueOf(setting) === true : false;
  }

  /** A text setting's value, or empty. */
  settingText(key: string): string {
    const setting = SETTINGS.find((s) => s.key === key);
    return setting ? String(this.valueOf(setting) ?? "") : "";
  }

  private valueOf(setting: Setting): unknown {
    if (setting.key === "provisioning_mode") return this.mode;
    if (this.stored.has(setting.key)) return this.stored.get(setting.key);
    return this.deployed[setting.key] ?? setting.fallback ?? null;
  }

  private describe(setting: Setting): Record<string, unknown> {
    const value = this.valueOf(setting);
    const deployed = this.deployed[setting.key] ?? setting.fallback ?? null;
    const shown = (v: unknown) => (v === null ? null : setting.type === "enforced" ? JSON.stringify(v) : v);
    return {
      key: setting.key,
      group: setting.group,
      type: setting.type,
      ...naming(setting.key, this.named),
      values: setting.values ?? null,
      summary: setting.summary,
      consequence: setting.consequence,
      effect: "immediate",
      effect_description: "Takes effect on the next request.",
      editable: setting.editable ?? true,
      secret: setting.secret ?? false,
      set: value !== null && value !== "",
      source: this.stored.has(setting.key) ? "stored" : value === null ? "unset" : "deployed",
      // A secret is in the answer as whether it is set, and nothing else.
      ...(setting.secret ? {} : { deployed: shown(deployed), value: shown(value) }),
      ...(setting.type === "enforced" && this.enforceable ? { enforceable: this.enforceable } : {}),
      ...(setting.shown_when ? { shown_when: setting.shown_when } : {}),
    };
  }

  /** The names of the plane's model's purposes that may be asked now, as `admin.overview` says them. */
  private assistantAsks(): string[] {
    const on = (key: string) => this.valueOf(SETTINGS.find((s) => s.key === key)!) === true;
    return on("assistant") && on("assistant_usage_analysis") ? ["usage_analysis"] : [];
  }

  /** What the settings screen says under the plane's model's group: the key, and what an ask lacks. */
  private assistantNote(): string {
    const key = this.assistantKeySet ? "Key: set." : "Key: missing.";
    const model = this.valueOf(SETTINGS.find((s) => s.key === "assistant_model")!);
    const on = this.valueOf(SETTINGS.find((s) => s.key === "assistant")!) === true;
    const missing = [...(this.assistantKeySet ? [] : ["the key (TROUPE_ASSISTANT_KEY)"]), ...(model ? [] : ["the model (assistant_model)"])];
    if (!on) return key;
    return missing.length === 0 ? `${key} Every piece is there.` : `${key} Not configured: every ask answers so until ${missing.join(", ")} ${missing.length === 1 ? "is" : "are"} set.`;
  }

  private parse(setting: Setting, raw: unknown): { value: unknown } | { error: string } {
    const text = typeof raw === "string" ? raw : JSON.stringify(raw);
    switch (setting.type) {
      case "string":
      case "list":
        return { value: text };
      case "enum":
        return setting.values!.includes(text) ? { value: text } : { error: `must be one of: ${setting.values!.join(", ")}` };
      case "integer":
        return /^\d+$/.test(text.trim()) ? { value: Number(text.trim()) } : { error: "must be a whole number" };
      case "boolean":
        return ["true", "false"].includes(text) ? { value: text === "true" } : { error: "must be true or false" };
      case "enforced": {
        if (text.trim() === "") return { value: {} };
        let set: unknown;
        try {
          set = JSON.parse(text);
        } catch {
          return { error: 'must be a JSON object, such as {"approvals": "deny"}' };
        }
        if (typeof set !== "object" || set === null || Array.isArray(set)) return { error: "the enforced set must be an object of keys and values" };
        const kept: Record<string, unknown> = {};
        const reasons: string[] = [];
        const listed = (this.enforceable ?? ENFORCEABLE) as ReadonlyArray<{ key: string; type?: unknown; values?: unknown; min?: unknown }>;
        for (const [key, value] of Object.entries(set as Record<string, unknown>).sort(([a], [b]) => a.localeCompare(b))) {
          if (value === null) continue;
          const spec = listed.find((e) => e.key === key);
          if (!spec) {
            const keys = listed.map((e) => e.key);
            reasons.push(`${key} is not a key an organisation may enforce; the ones it may are ${keys.slice(0, -1).join(", ")} and ${keys.at(-1)}`);
            continue;
          }
          // Rules are checked one by one, each refused in its own words, as `PermissionRule.check_set/1` does.
          if (spec.type === "rules") {
            const why = checkRuleSet(value);
            if (why.length) reasons.push(...why);
            else kept[key] = value;
            continue;
          }
          const values = (spec.values ?? []) as string[];
          const min = typeof spec.min === "number" ? spec.min : 0;
          const ok =
            spec.type === "enum"
              ? typeof value === "string" && values.includes(value)
              : spec.type === "string"
                ? typeof value === "string" && value !== ""
                : spec.type === "boolean"
                  ? typeof value === "boolean"
                  : Number.isInteger(value) && (value as number) >= min;
          if (ok) kept[key] = value;
          else
            reasons.push(
              `${key} must be ${spec.type === "integer" ? `a whole number, at least ${min}` : spec.type === "enum" ? `one of ${values.join(", ")}` : spec.type === "boolean" ? "true or false" : "a non-empty string"}, not ${JSON.stringify(value)}`,
            );
        }
        return reasons.length ? { error: reasons.join("; ") } : { value: kept };
      }
    }
  }

  // -- identity ------------------------------------------------------------------------

  /** A principal's row, made from its subject where nothing more was ever said of it. */
  private principalRow(team: FakeTeam, subject: string): FakePrincipal {
    const known = this.principalRows.get(subject);
    if (known) return known;
    const made: FakePrincipal = {
      subject,
      team: team.name,
      name: subject.split("/").at(-1) ?? subject,
      description: null,
      profiles: team.grants.map((g) => g.profile),
      sponsor: team.admins[0] ?? null,
      created_by: "alice@example.com",
      created_at: "2026-10-01T09:30:00Z",
      disabled_at: null,
      disabled_reason: null,
      last_used_at: null,
    };
    this.principalRows.set(subject, made);
    return made;
  }

  /** A principal as `principal_summary/1` answers: three states, said apart. */
  private principalJson(row: FakePrincipal): Record<string, unknown> {
    const team = this.teams.get(row.team);
    const sponsored = row.sponsor !== null && (team?.members.some((m) => m.subject === row.sponsor) ?? false);
    // As `ServicePrincipal.state/1`: one the plane disabled because its sponsor left still
    // needs a sponsor, and is not somebody's decision to disable.
    const state = row.disabled_at ? (row.disabled_reason === "sponsor_left" ? "needs_sponsor" : "disabled") : sponsored ? "active" : "needs_sponsor";
    return {
      subject: row.subject,
      name: row.name,
      description: row.description,
      profiles: row.profiles,
      created_by: row.created_by,
      created_at: row.created_at,
      sponsor: row.sponsor,
      disabled_at: row.disabled_at,
      disabled_reason: row.disabled_reason,
      last_used_at: row.last_used_at,
      // As `ServicePrincipal.enabled?/1`: whether it may still authenticate, so one held for want
      // of a sponsor that nobody disabled is still enabled.
      enabled: row.disabled_at === null,
      state,
    };
  }

  /** Groups sharing a display name under different ids, as `Identity.group_lookalikes/0` sets them out. */
  private groupsAlike(): Array<Record<string, unknown>> {
    const by = new Map<string, FakeGroup[]>();
    for (const g of this.groups) {
      if (!g.display_name) continue;
      const key = g.display_name.toLowerCase();
      by.set(key, [...(by.get(key) ?? []), g]);
    }
    return [...by.values()]
      .filter((set) => set.length > 1)
      .map((set) => ({
        by: "display_name",
        groups: set.map((g) => ({ external_id: g.external_id, display_name: g.display_name })),
        likely: set.find((g) => g.looks_duplicated)?.looks_duplicated?.likely ?? "the provider sent two groups of this name under different ids",
      }));
  }

  // -- sign-in -------------------------------------------------------------------------

  private baseUrl(): string {
    return String(this.deployed["base_url"] ?? "https://troupe.example.com").replace(/\/+$/, "");
  }

  /** The sign-in settings as the plane reads them now, a secret as whether it is set. */
  private signInValues(): Record<string, string> {
    return Object.fromEntries(
      SETTINGS.filter((s) => s.group === "sign_in" && s.editable !== false).map((s) => {
        const v = this.valueOf(s);
        return [s.key, v === null || v === undefined ? "" : String(v)];
      }),
    );
  }

  /** The non-blank fields of an `attrs`, as strings: what a form changed. */
  private given(attrs: unknown): Record<string, string> {
    const raw = (typeof attrs === "object" && attrs !== null ? attrs : {}) as Record<string, unknown>;
    return Object.fromEntries(
      Object.entries(raw)
        .filter(([k, v]) => SIGN_IN_KEYS.includes(k) && v !== null && v !== undefined && String(v).trim() !== "")
        .map(([k, v]) => [k, String(v).trim()]),
    );
  }

  /** `OIDC.check/1`'s three, against a candidate: discovery answers, its keys can be read, the endpoints given agree with it. */
  private providerChecks(candidate: Record<string, string>): IdentityCheckRow[] {
    const issuer = (candidate["issuer"] ?? "").replace(/\/+$/, "");
    const answers = this.answeringIssuers.has(issuer);
    const disagree = ["authorization_endpoint", "device_authorization_endpoint", "token_endpoint"].filter((k) => candidate[k] && !candidate[k]!.startsWith(issuer));
    return [
      { name: "Discovery", ok: answers, detail: answers ? `${issuer}/.well-known/openid-configuration answered and names itself ${issuer}.` : `${issuer || "No issuer"} did not answer for its discovery document.`, took_ms: 41 },
      { name: "Signing keys", ok: answers, detail: answers ? "The provider's keys could be read: 2 keys." : "Not tried: discovery did not answer.", took_ms: answers ? 23 : 0 },
      {
        name: "Endpoints",
        ok: answers && disagree.length === 0,
        detail: disagree.length ? `${disagree.join(", ")} disagree with what ${issuer} publishes.` : "Every endpoint given agrees with what the provider publishes.",
        took_ms: 0,
      },
    ];
  }

  private providerState(): Record<string, unknown> {
    const base = this.baseUrl();
    return {
      settings: SETTINGS.filter((s) => s.group === "sign_in").map((s) => this.describe(s)),
      urls: {
        redirect: `${base}/console`,
        discovery: `${base}/.well-known/troupe`,
        jwks: `${base}/.well-known/jwks.json`,
        resource_metadata: `${base}/.well-known/oauth-protected-resource`,
      },
      protocol: "oidc",
      known_people: Object.keys(this.names).length,
    };
  }

  /** The sign-in settings as an audit diff holds them: a secret as `set`, never its value. */
  private comparableSignIn(): Record<string, unknown> {
    return Object.fromEntries(
      SETTINGS.filter((s) => s.group === "sign_in").map((s) => {
        const v = this.valueOf(s);
        return [s.key, s.secret ? (v ? "set" : null) : v];
      }),
    );
  }

  private scimJson(): Record<string, unknown> {
    const deployed = typeof this.deployed["scim_token"] === "string" && this.deployed["scim_token"] !== "";
    const s = this.scimState;
    const status = !s.token_set && !deployed ? "no_token" : s.last_seen_at === null ? "never_pushed" : Date.now() - Date.parse(s.last_seen_at) < 86_400_000 ? "connected" : "quiet";
    return { ...s, base_url: `${this.baseUrl()}/scim/v2`, deployed_token_set: deployed, status };
  }

  // -- integrations --------------------------------------------------------------------

  /** Every MCP server a profile's channel carries, with the profiles that carry it. */
  private serversByProfile(): Array<{ name: string; url: string; credential_mode: string; credential_ref: string | null; profiles: string[] }> {
    const by = new Map<string, { name: string; url: string; credential_mode: string; credential_ref: string | null; profiles: string[] }>();
    for (const p of this.profiles) {
      const servers = (this.current(p.channel ?? "stable")?.content["mcp_servers"] ?? []) as Array<Record<string, unknown>>;
      for (const s of servers) {
        const name = String(s["name"]);
        const entry = by.get(name) ?? { name, url: String(s["url"] ?? ""), credential_mode: String(s["credential_mode"] ?? "profile"), credential_ref: typeof s["credential_ref"] === "string" ? s["credential_ref"] : null, profiles: [] };
        if (!entry.profiles.includes(p.name)) entry.profiles.push(p.name);
        by.set(name, entry);
      }
    }
    return [...by.values()].sort((a, b) => a.name.localeCompare(b.name));
  }

  /** Every host anything dials: a server's, and a profile's declared ones, each once, against the policy. */
  private egressHosts(servers: Array<{ name: string; url: string }>): Array<{ host: string; from: string; allowed: boolean }> {
    const seen = new Map<string, string>();
    for (const s of servers) {
      const host = hostOf(s.url);
      if (host && !seen.has(host)) seen.set(host, s.name);
    }
    for (const p of this.profiles) {
      const fqdns = (((p.spec ?? {})["egress"] ?? {}) as Record<string, unknown>)["fqdns"];
      for (const host of Array.isArray(fqdns) ? fqdns.map(String) : []) if (!seen.has(host)) seen.set(host, p.name);
    }
    return [...seen.entries()].sort(([a], [b]) => a.localeCompare(b)).map(([host, from]) => ({ host, from, allowed: this.egressAllowed(host) }));
  }

  // -- the plane's signing key -----------------------------------------------------------

  /** How many versions the plane's signing key has: one, made on first use, and one more a rotation. */
  signingVersions = 1;

  /** The releases in the plane's object store, newest first, as `admin.releases.list` answers them. */
  releases: Array<{ version: string; state: "mirrored" | "mirroring"; files: number }> = [];
  /** Versions whose manifest the release keys did not sign: mirroring one is refused. */
  readonly unsignedReleases = new Set<string>();
  /** The `client_release_url` setting, as the settings list holds it: empty or unset is GitHub's. */
  get releaseUrl(): string | null {
    const url = this.stored.get("client_release_url");
    return typeof url === "string" && url !== "" ? url : null;
  }

  set releaseUrl(url: string | null) {
    if (url === null) this.stored.delete("client_release_url");
    else this.stored.set("client_release_url", url);
  }

  /** One person's clients as `me.clients` answers them: the same records Client versions counts, against the policy now. */
  clientsOf(subject: string): Array<Record<string, unknown>> {
    return this.seen
      .filter((s) => s.subject === subject)
      .map((s) => ({ component: s.component, version: s.version, platform: s.platform, since: s.since, seen_at: s.seen_at, standing: standing(this.policies[s.component]!, s.version), recommended: this.policies[s.component]!.recommended }));
  }

  private signingJson(): { algorithm: string; public_key: string; fingerprint: string; version: number; created_at: string; versions: unknown[] } {
    const versions = Array.from({ length: this.signingVersions }, (_v, i) => this.signingVersions - i).map((version) => ({
      algorithm: "ed25519",
      public_key: Buffer.alloc(32, version).toString("base64"),
      fingerprint: `SHA256:fake-plane-key-${version}`,
      version,
      created_at: `2026-10-${String(10 + version).padStart(2, "0")}T09:00:00Z`,
    }));
    return { ...versions[0]!, versions };
  }

  // -- the GitHub App ------------------------------------------------------------------

  private githubJson(): Record<string, unknown> {
    const g = this.github;
    const api = g.api_url ?? "https://api.github.com";
    return {
      configured: g.app_id !== null && g.key !== null && g.installations.length > 0,
      app_id: g.app_id,
      api_url: api,
      git_url: gitUrlOf(api),
      installations: g.installations,
      private_key: { set: g.key !== null, type: g.key?.type ?? null, fingerprint: g.key?.fingerprint ?? null, transit_key: "troupe-github-app", version: g.key?.version ?? null },
      webhook: { path: "/webhook/github", secret: { set: g.webhook_secret_version !== null, transit_key: "troupe-github-webhook", version: g.webhook_secret_version } },
      permissions: { contents: "read" },
      resource_generation: this.mode === "gitops" && g.app_id !== null ? 1 : null,
      updated_by: g.updated_by,
      updated_at: g.updated_at,
      // On a gitops plane its settings are a `GitHubApp` resource's, as the plane says.
      ...(this.mode === "gitops" ? { gitops: { resource: "github", generation: g.app_id !== null ? 1 : null, source: this.gitopsSource, problem: null, reasons: [] } } : {}),
    };
  }

  /** What a diff of the App shows: the key by its fingerprint and version, never more. */
  private githubFields(): Record<string, unknown> {
    const g = this.github;
    return { app_id: g.app_id, api_url: g.api_url, installations: g.installations, fingerprint: g.key?.fingerprint ?? null, transit_version: g.key?.version ?? null, webhook_secret_version: g.webhook_secret_version };
  }

  /** `GitHub.put/3`'s reading of the keys sent: each checked, a refusal naming the field, nothing written on one. */
  private readGithub(app: Record<string, unknown>): { changes: Partial<FakeAdmin["github"]> } | Refusal {
    const fields = ["app_id", "api_url", "installations", "private_key", "webhook_secret"];
    const unknown = Object.keys(app).find((k) => !fields.includes(k));
    if (unknown) return refuse(INVALID_PARAMS, "invalid_params", { field: unknown, reason: `the App takes ${fields.join(", ")}` });
    const changes: Partial<FakeAdmin["github"]> = {};
    if ("app_id" in app) {
      const id = typeof app["app_id"] === "string" && /^\d+$/.test(app["app_id"]) ? Number(app["app_id"]) : app["app_id"];
      if (id !== null && !(Number.isInteger(id) && (id as number) > 0)) return refuse(INVALID_PARAMS, "invalid_params", { field: "app_id", reason: "an App ID is a positive whole number" });
      changes.app_id = id as number | null;
    }
    if ("api_url" in app) {
      const url = app["api_url"];
      if (url === null || url === "") changes.api_url = null;
      else if (typeof url !== "string" || !/^https:\/\/[^/]+/.test(url) || gitUrlOf(url) === null) {
        return refuse(INVALID_PARAMS, "invalid_params", { field: "api_url", reason: "the API URL is GitHub's (https://api.github.com), an Enterprise Cloud one (https://api.<name>.ghe.com) or an Enterprise Server's (https://<host>/api/v3)" });
      } else changes.api_url = url;
    }
    if ("installations" in app) {
      const list = app["installations"] ?? [];
      if (!Array.isArray(list)) return refuse(INVALID_PARAMS, "invalid_params", { field: "installations", reason: "installations is a list of {owner, installation_id}" });
      const read: Array<{ owner: string; installation_id: number }> = [];
      for (const entry of list as Array<Record<string, unknown>>) {
        const owner = typeof entry?.["owner"] === "string" ? entry["owner"] : "";
        const id = typeof entry?.["installation_id"] === "string" && /^\d+$/.test(entry["installation_id"]) ? Number(entry["installation_id"]) : entry?.["installation_id"];
        if (!GITHUB_OWNER.test(owner)) return refuse(INVALID_PARAMS, "invalid_params", { field: "installations", reason: `${JSON.stringify(owner)} is not an organisation or account name` });
        if (!(Number.isInteger(id) && (id as number) > 0)) return refuse(INVALID_PARAMS, "invalid_params", { field: "installations", reason: "an installation_id is a positive whole number" });
        if (read.some((r) => r.owner.toLowerCase() === owner.toLowerCase())) return refuse(INVALID_PARAMS, "invalid_params", { field: "installations", reason: `${owner} is named twice` });
        read.push({ owner, installation_id: id as number });
      }
      changes.installations = read;
    }
    if (typeof app["private_key"] === "string" && app["private_key"] !== "") {
      const pem = app["private_key"];
      if (!/-----BEGIN (RSA )?PRIVATE KEY-----/.test(pem)) return refuse(INVALID_PARAMS, "invalid_params", { field: "private_key", reason: "not a PEM private key" });
      changes.key = { type: "rsa-2048", fingerprint: `SHA256:${hashOf(pem).slice(7, 50)}`, version: (this.github.key?.version ?? 0) + 1 };
    }
    if (typeof app["webhook_secret"] === "string" && app["webhook_secret"] !== "") {
      if (app["webhook_secret"].length < 32) return refuse(INVALID_PARAMS, "invalid_params", { field: "webhook_secret", reason: "a webhook secret is at least 32 characters; openssl rand -hex 32 makes one" });
      changes.webhook_secret_version = (this.github.webhook_secret_version ?? 0) + 1;
    }
    return { changes };
  }

  /** `GitHub.check/1`: four checks, each after the one before it passed. */
  /**
   * The check, and asked about a repository the fifth, as the plane makes it: a token minted
   * there through the owner's installation, its permissions as GitHub granted them, revoked.
   * Not tried where a check before it failed.
   */
  private githubCheck(repository: string | null = null): Record<string, unknown> {
    const answer = this.githubAppCheck();
    if (repository === null) return answer;
    const checks = answer["checks"] as Array<{ name: string; ok: boolean; detail: string; took_ms: number }>;
    const failed = checks.find((c) => !c.ok);
    const said = (ok: boolean, detail: string, tested: Record<string, unknown> | null) => ({
      ...answer,
      ok: Boolean(answer["ok"]) && ok,
      checks: [...checks, { name: "Repository", ok, detail, took_ms: ok ? 140 : 0 }],
      repository: tested,
    });
    if (failed) return said(false, `Not tried: ${failed.name} did not pass.`, null);
    const [owner, name, ...rest] = repository.split("/");
    if (!owner || !name || rest.length > 0) return said(false, "a repository is owner/name", null);
    const installation = this.github.installations.find((i) => i.owner.toLowerCase() === owner.toLowerCase());
    if (!installation) {
      return said(false, `The App has no installation for ${owner}: it is installed for ${this.github.installations.map((i) => i.owner).join(", ") || "nobody"}.`, null);
    }
    return said(true, `A token for ${owner}/${name} was minted and revoked.`, {
      name: `${owner}/${name}`,
      installation_id: installation.installation_id,
      permissions: { ...this.githubTokenPermissions },
      revoked: true,
    });
  }

  /** The agents of a profile's bundle in effect, each with its channel and who may run it; and every built-in, to copy from. */
  private profileAgents(p: FakeProfile): Record<string, unknown> {
    const resolved = this.resolveProfile(p.name, {});
    const chain = typeof resolved === "string" ? [[p.name, p.channel ?? "stable"] as [string, string]] : resolved.channels;
    const seen = new Set<string>();
    const found: Array<{ name: string; definition: string; from: string | null; channel: string | null; builtin: boolean }> = [];
    for (const [profile, channel] of chain) {
      if (seen.has(channel)) continue;
      seen.add(channel);
      for (const a of (this.current(channel)?.content["agents"] as Array<Record<string, unknown>> | undefined) ?? []) {
        const entry = { name: String(a["name"]), definition: String(a["definition"] ?? ""), from: profile, channel, builtin: false };
        const at = found.findIndex((f) => f.name === entry.name);
        if (at < 0) found.push(entry);
        else if (a["override"] === true || /\noverride:\s*true\s*\n/.test(entry.definition)) found[at] = entry;
      }
    }
    const fields = (text: string) => parseAgent(text).fields;
    for (const b of BUILTIN_AGENTS.filter((x) => ["build", "plan"].includes(x.name))) {
      if (!found.some((f) => f.name === b.name && fields(f.definition)?.mode === "primary")) found.push({ name: b.name, definition: b.text, from: null, channel: null, builtin: true });
    }
    const teams = [...this.teams.values()].filter((t) => t.grants.some((g) => g.profile === p.name)).map((t) => t.name).sort();
    const may = (team: string, agent: string): boolean => {
      const rows = this.entitlements.filter((e) => e.team === team && e.profile === p.name && e.kind === "agent");
      if (rows.some((r) => r.mode === "deny" && r.name === agent)) return false;
      const allowed = rows.filter((r) => r.mode === "allow");
      return allowed.length === 0 || allowed.some((r) => r.name === agent);
    };
    // The profile's `spec.agents` rule, as the plane applies it: deny over allow, every mode.
    const ruleOf = (spec: Record<string, unknown> | undefined): { allow?: string[]; deny: string[] } | null => {
      const r = spec?.["agents"];
      if (typeof r !== "object" || r === null) return null;
      const list = (v: unknown): string[] | undefined => (Array.isArray(v) ? v.filter((n): n is string => typeof n === "string") : undefined);
      const allow = list((r as Record<string, unknown>)["allow"]);
      return { ...(allow ? { allow } : {}), deny: list((r as Record<string, unknown>)["deny"]) ?? [] };
    };
    const rule = ruleOf(p.spec);
    const offered = (agent: string): boolean => !rule || (!rule.deny.includes(agent) && (!rule.allow || rule.allow.includes(agent)));
    const subagents = found.filter((f) => fields(f.definition)?.mode === "subagent" && offered(f.name)).map((f) => f.name);
    return {
      profile: p.name,
      channel: chain.at(-1)?.[1] ?? null,
      agents: found.map((f) => {
        const read = fields(f.definition);
        const mode = read?.mode === "subagent" ? "subagent" : "primary";
        const tools = read?.tools ?? "all";
        const delegates = mode === "primary" && (tools === "all" || tools.includes("delegate"));
        return {
          ...f,
          mode,
          description: read?.description || null,
          model: read?.model || null,
          delegate: delegates ? subagents : null,
          max_turns: read?.max_turns ? Number(read.max_turns) : null,
          skills: read ? read.skills : null,
          permissions: read?.permissions ?? {},
          teams: teams.map((team) => ({ team, may: may(team, f.name) })),
          offered: offered(f.name),
        };
      }),
      builtins: BUILTIN_AGENTS.map((b) => ({ name: b.name, mode: fields(b.text)?.mode === "subagent" ? "subagent" : "primary", description: fields(b.text)?.description || null, definition: b.text })),
      teams,
      rule,
      unmatched: rule ? [...(rule.allow ?? []), ...rule.deny].filter((n) => !found.some((f) => f.name === n) && !BUILTIN_AGENTS.some((b) => b.name === n)) : [],
    };
  }

  /** The models the plane knows a profile's provider by, as `admin.profile.choices` lists them: each once, with the first reason. */
  private modelsKnown(profile: string | null): Array<{ name: string; why: string }> {
    const out = new Map<string, string>();
    const add = (name: unknown, why: string) => {
      if (typeof name === "string" && name !== "" && !out.has(name)) out.set(name, why);
    };
    const p = profile ? this.profiles.find((x) => x.name === profile) : null;
    const llm = (p?.spec?.["llm"] ?? {}) as Record<string, unknown>;
    add(llm["model"], "the profile's model");
    add(llm["smallModel"], "the profile's model");
    for (const key of ["client_model_default", "client_model_cheap", "client_model_expensive"]) add(this.stored.get(key) ?? this.deployed[key], "a model the organisation gives people's machines");
    for (const t of this.teams.values()) if (!p || t.grants.some((g) => g.profile === p.name)) for (const s of t.spend_by_model ?? []) add(s["model"], "a model this profile's sessions have run on");
    if (p) for (const a of (this.profileAgents(p)["agents"] as Array<{ model: string | null }>)) add(a.model, "a model an agent of its bundle names");
    return [...out.entries()].map(([name, why]) => ({ name, why })).sort((x, y) => x.name.localeCompare(y.name));
  }

  /** What GitHub grants an installation token on a repository here, for the repository test. */
  githubTokenPermissions: Record<string, string> = { contents: "write", metadata: "read", pull_requests: "write", checks: "read", issues: "read" };

  private githubAppCheck(): Record<string, unknown> {
    const g = this.github;
    const known = this.githubKnows;
    const notTried = (name: string, after: string) => ({ name, ok: false, detail: `Not tried: ${after} did not pass.`, took_ms: 0 });
    if (g.app_id === null) {
      return { ok: false, app: null, checks: [{ name: "App", ok: false, detail: "No App ID is set.", took_ms: 0 }, notTried("Private key", "App"), notTried("GitHub", "App"), notTried("Installations", "App")] };
    }
    const app = { name: "App", ok: true, detail: `App ${g.app_id}, at ${g.api_url ?? "https://api.github.com"}.`, took_ms: 0 };
    if (!g.key) {
      return { ok: false, app: null, checks: [app, { name: "Private key", ok: false, detail: "the App's private key is not in OpenBao", took_ms: 3 }, notTried("GitHub", "Private key"), notTried("Installations", "Private key")] };
    }
    const key = { name: "Private key", ok: true, detail: `Transit signs with version ${g.key.version} (${g.key.fingerprint}).`, took_ms: 4 };
    if (!known || known.app_id !== g.app_id || known.fingerprint !== g.key.fingerprint) {
      const refused = { name: "GitHub", ok: false, detail: `GitHub refused the App's JWT: the key is not App ${g.app_id}'s, or the App ID is wrong.`, took_ms: 87 };
      return { ok: false, app: null, checks: [app, key, refused, notTried("Installations", "GitHub")] };
    }
    const github = { name: "GitHub", ok: true, detail: `GitHub knows the App as ${known.slug}.`, took_ms: 92 };
    const missing = g.installations.filter((i) => !known.installations.some((k) => k.owner === i.owner && k.installation_id === i.installation_id));
    const installations =
      g.installations.length === 0
        ? { name: "Installations", ok: false, detail: "No installation is set, so nothing can be cloned.", took_ms: 61 }
        : missing.length === 0
          ? { name: "Installations", ok: true, detail: `GitHub lists every installation set here: ${g.installations.map((i) => i.owner).join(", ")}.`, took_ms: 61 }
          : { name: "Installations", ok: false, detail: `GitHub lists no installation of the App for ${missing.map((i) => `${i.owner} (${i.installation_id})`).join(", ")}.`, took_ms: 61 };
    return { ok: installations.ok, app: { slug: known.slug, name: known.slug }, checks: [app, key, github, installations] };
  }

  // -- the fleet -----------------------------------------------------------------------

  /** `Gitops.export/0`: every profile, the policy and every trigger as files a repository would hold. */
  private exported(): Record<string, unknown> {
    const profiles = this.profiles.map((p) => {
      const manifest = { apiVersion: "troupe.dev/v1alpha1", kind: "WorkerProfile", metadata: { name: p.name }, spec: { ...Object.fromEntries(Object.entries(p.spec ?? {}).filter(([k]) => k !== "sessionsPerPod")), image: p.image, sizeClass: p.size_class } };
      const notes = p.image === "release" ? ["image: release is pinned to the image it resolves to on this plane"] : [];
      return { name: p.name, path: `profiles/${p.name}.yaml`, notes, yaml: yamlOf(manifest, notes) };
    });
    const policy = { apiVersion: "troupe.dev/v1alpha1", kind: "TroupePolicy", metadata: { name: "troupe" }, spec: { imageRepositories: this.policy.imageRepositories, egress: { fqdns: this.policy.egress } } };
    const triggers = this.triggerRows.map((r) => {
      const manifest = { apiVersion: "troupe.dev/v1alpha1", kind: "Trigger", metadata: { name: `${r.team}.${r.name}` }, spec: { team: r.team, name: r.name, ...this.comparable_trigger(r) } };
      return { name: `${r.team}.${r.name}`, path: `triggers/${r.team}/${r.name}.yaml`, notes: [], yaml: yamlOf(manifest, []) };
    });
    return {
      profiles,
      policy: { name: "troupe", path: "policy/troupe.yaml", notes: [], yaml: yamlOf(policy, []) },
      triggers,
      left_out: ["spec.replicas", "spec.teams", "spec.mcpServers", "metadata.annotations.troupe.dev/drained", "status"],
    };
  }

  /** `Budget.ceilings/3`: the person's own, the profile's where it has one, the team's and the platform's, narrowest first. */
  private ceilings(subject: string, team: FakeTeam | null, profile: FakeProfile | null = null): Array<Record<string, unknown>> {
    const rows = [...this.teams.values()].flatMap((t) => t.members.filter((m) => m.subject === subject));
    const cap = rows[0]?.budget_micros ?? null;
    const spent = rows.reduce((n, m) => n + m.spent_micros, 0);
    const remaining = (budget: number | null, used: number) => (budget ? Math.max(budget - used, 0) : "unlimited");
    const person = { scope: "person", subject, budget_micros: cap ?? 0, budget_period: "monthly", spent_micros: spent, reserved_micros: 0, remaining_micros: remaining(cap, spent) };
    const teamRung = team
      ? [{ scope: "team", team_id: team.name, budget_micros: team.budget_micros ?? 0, budget_period: team.budget_period, spent_micros: team.spent_micros, reserved_micros: team.reserved_micros, remaining_micros: remaining(team.budget_micros, team.spent_micros + team.reserved_micros) }]
      : [];
    const platformCap = (this.stored.get("platform_budget_micros") as number | undefined) ?? null;
    const all = [...this.teams.values()].reduce((n, t) => n + t.spent_micros, 0);
    const platform = {
      scope: "platform",
      budget_period: "monthly",
      spent_micros: all,
      reserved_micros: 0,
      bound_by: platformCap ? "platform" : null,
      budget_micros: platformCap ?? 0,
      remaining_micros: remaining(platformCap, all),
    };
    const profileRung = profile?.budget_micros
      ? [{ scope: "profile", profile: profile.name, ...this.budgetOf(profile), remaining_micros: remaining(profile.budget_micros, profile.spent_micros ?? 0) }]
      : [];
    return [person, ...profileRung, ...teamRung, platform];
  }

  /** The primaries a profile offers, its rule applied, as `admin.profile.agents` lists them. */
  private offeredPrimaries(profile: string): string[] {
    const p = this.profiles.find((x) => x.name === profile);
    if (!p) return [];
    const answer = this.profileAgents(p) as { agents: Array<{ name: string; mode: string; offered: boolean }> };
    return answer.agents.filter((a) => a.mode === "primary" && a.offered).map((a) => a.name);
  }

  /** One session moved to another agent, asleep again if it was parked, with its audit row. */
  private moveAgent(actor: string, session: FakeSession, to: string, via: string): void {
    this.record(actor, "session.agent.set", session.id, { profile: session.profile, from: session.agent ?? "build", to, via });
    session.agent = to;
    if (session.state === "read_only") session.state = "dormant";
    session.failed_reason = null;
  }

  /** A row in the audit, as the plane writes one: what a fake plane sharing this admin records too. */
  record(actor: string, action: string, subject: string, detail: Record<string, unknown>): void {
    this.audit.push({ actor, action, subject_kind: action.split(".")[0] ?? null, subject_id: subject, detail, occurred_at: new Date().toISOString() });
  }
}

/** A team with the plane's shape, everything not given empty or unset. */
export function team(name: string, fields: Partial<FakeTeam> = {}): FakeTeam {
  return {
    name,
    budget_micros: null,
    budget_period: "monthly",
    spent_micros: 0,
    reserved_micros: 0,
    members_may_control: null,
    idle_timeout_seconds: null,
    cache_eviction_days: null,
    erase_after_days: null,
    pins_allowed: null,
    volume_storage_class: null,
    volume_size: null,
    allow_unenforced_workers: false,
    remote_offering_allowed: true,
    github: { repositories: [], max_pushes: null, max_runs: null },
    artifact_bytes: 0,
    artifact_quota_bytes: 0,
    admins: [],
    grants: [],
    groups: [],
    members: [],
    spend_by_model: [],
    principals: [],
    triggers: [],
    ...fields,
  };
}

/** A limit's refusal in the plane's words (Admin.limit_refusal/3): a length of time as the console says one, days counted. */
function limitRefusal(field: string, asked: unknown, ceiling: unknown): string {
  const time = (seconds: number): string => {
    const [h, m, s] = [Math.floor(seconds / 3600), Math.floor((seconds % 3600) / 60), seconds % 60];
    return [h ? `${h} h` : "", m ? `${m} min` : "", s ? `${s} s` : ""].filter(Boolean).join(" ") || "0 s";
  };
  const days = (n: unknown): string => (Number(n) === 1 ? "1 day" : `${String(n)} days`);
  if (field === "idle_timeout_seconds") return `The platform allows at most ${time(Number(ceiling))} idle; ${time(Number(asked))} is more than that.`;
  if (field === "cache_eviction_days") return `The platform allows at most ${days(ceiling)} for a sleeping session's cache; ${days(asked)} is more than that.`;
  if (field === "erase_after_days") return `The platform allows at most ${days(ceiling)} before a session is erased; ${days(asked)} is more than that.`;
  if (field === "pins_allowed") return "The platform does not let members pin a session; a team may not turn it on.";
  if (field === "members_may_control") return "The platform does not let members steer a team session; a team may not turn it on.";
  if (field === "members_may_schedule") return "The platform does not let members turn on a proposed trigger; a team may not turn it on.";
  return `The platform allows at most ${String(ceiling)} for ${field}; ${String(asked)} is more than that.`;
}

/** A pod, healthy and reporting unless told otherwise. */
export function pod(name: string, ordinal: number, fields: Partial<FakePod> = {}): FakePod {
  return {
    pod: name,
    ordinal,
    healthy: true,
    draining: false,
    last_seen_at: "2026-10-13T08:59:30Z",
    capacity: 4,
    active_sessions: 0,
    disk_fraction: 0.2,
    version: "0.17.0-beta",
    bundle_hash: "sha256:5d1c0b7e",
    worker_id: `w-${name}`,
    ...fields,
  };
}

/** A session with the plane's shape, a person's, active and unpinned unless told otherwise. */
export function session(id: string, owner: string, team: string | null, profile: string, fields: Partial<FakeSession> = {}): FakeSession {
  return {
    id,
    owner,
    team,
    profile,
    state: "active",
    visibility: "team",
    last_seq: 40,
    object_bytes: 2_400_000,
    workspace_bytes: 180_000_000,
    pinned: false,
    pinned_by: null,
    last_active_at: "2026-10-13T08:00:00Z",
    parent: null,
    origin: "user",
    reviewed: false,
    ...fields,
  };
}

/**
 * An organisation to look at: Alice administers the platform, Bob the design team, and
 * Carol nothing. Three teams — one with everything set, one over its budget, one with
 * nothing yet — four profiles (one short of a pod, one draining, one on machines nothing
 * is enforced on), sessions on them, a gateway the clients default to, and an audit with
 * some history in it.
 */
/**
 * A pod session's MCP tool calls, as its gate decided them (troupe #1564) and the audit
 * records them: metadata only, never an argument or an answer. Not in `exampleAdmin()`'s
 * trail, whose length the Audit screen's tests count; added where a session's activity is read.
 */
export function exampleMcpCalls(): FakeAdmin["audit"] {
  return [
  {
    actor: "alice@example.com",
    action: "session.mcp_call",
    subject_kind: "session",
    subject_id: "s-7f3a9c21",
    detail: { server: "jira", tool: "search_issues", verdict: "allowed", agent: "build", at: "2026-10-13T08:51:12Z" },
    occurred_at: "2026-10-13T08:52:01Z",
  },
  {
    actor: "alice@example.com",
    action: "session.mcp_call",
    subject_kind: "session",
    subject_id: "s-7f3a9c21",
    detail: { server: "jira", tool: "create_issue", verdict: "asked", answer: "allow", agent: "build", at: "2026-10-13T08:51:40Z" },
    occurred_at: "2026-10-13T08:52:01Z",
  },
  {
    actor: "alice@example.com",
    action: "session.mcp_call",
    subject_kind: "session",
    subject_id: "s-7f3a9c21",
    detail: { server: "built_in", tool: "shell", verdict: "refused", agent: "build", at: "2026-10-13T08:51:55Z" },
    occurred_at: "2026-10-13T08:52:01Z",
  },
  ];
}

export function exampleAdmin(): FakeAdmin {
  const member = (subject: string, display_name: string, spent_micros = 0, budget_micros: number | null = null) => ({
    subject,
    display_name,
    budget_micros,
    spent_micros,
    reserved_micros: 0,
  });
  const admin = new FakeAdmin({
    platformAdmins: ["alice@example.com"],
    groups: [
      { external_id: "grp-core", display_name: "Core engineering", last_seen_at: "2026-09-20T09:12:00Z" },
      { external_id: "grp-design", display_name: "Design", last_seen_at: "2026-09-20T08:40:00Z" },
      // Seen in a sign-in and drawn on by no team: the group a platform admin links next.
      { external_id: "grp-research", display_name: "Research", last_seen_at: "2026-09-19T16:05:00Z" },
      // Pushed by SCIM and never in a sign-in.
      { external_id: "grp-platform", display_name: "Platform owners", last_seen_at: null },
    ],
    memberships: {
      "grp-core": ["alice@example.com", "dan@example.com", "erin@example.com"],
      "grp-design": ["bob@example.com", "fay@example.com"],
      "grp-research": ["gus@example.com"],
      "grp-platform": ["alice@example.com", "hana@example.com"],
    },
    names: {
      "alice@example.com": "Alice",
      "bob@example.com": "Bob",
      "dan@example.com": "Dan",
      "erin@example.com": "Erin",
      "fay@example.com": "Fay",
      "gus@example.com": "Gus",
      "hana@example.com": "Hana",
    },
    deployed: {
      client_provider: "openai",
      client_base_url: "https://llm-gw.example.com/v1",
      client_auth: "bearer",
      platform_admin_group: "grp-platform",
      issuer: "https://idp.example.com",
      client_id: "troupe-plane",
      client_secret: "deployed-client-secret",
      audience: "troupe",
      base_url: "https://troupe.example.com",
    },
    teams: [
      team("core", {
        budget_micros: 500_000_000,
        spent_micros: 212_400_000,
        reserved_micros: 4_000_000,
        idle_timeout_seconds: 1200,
        cache_eviction_days: 5,
        erase_after_days: 90,
        pins_allowed: true,
        members_may_schedule: true,
        members_may_control: true,
        volume_size: "20Gi",
        volume_storage_class: "fast-ssd",
        github: { repositories: ["example-org/widgets"], max_pushes: 5, max_runs: null },
        artifact_bytes: 12 * 1024 * 1024,
        artifact_quota_bytes: 100 * 1024 * 1024,
        admins: ["dan@example.com"],
        grants: [
          { profile: "dev", volume_mode: "rw" },
          { profile: "ux", volume_mode: "ro" },
        ],
        groups: [{ external_id: "grp-core", display_name: "Core engineering", issuer: "https://idp.example.com", linked_by: "alice@example.com" }],
        members: [member("alice@example.com", "Alice", 80_000_000), member("dan@example.com", "Dan", 120_000_000, 150_000_000), member("erin@example.com", "Erin", 12_400_000)],
        spend_by_model: [{ model: "sonnet", spent_micros: 180_000_000 }],
        principals: ["svc:core/nightly"],
      }),
      team("design", {
        budget_micros: 250_000_000,
        spent_micros: 261_100_000,
        erase_after_days: 30,
        members_may_control: false,
        admins: ["bob@example.com"],
        grants: [{ profile: "ux", volume_mode: "ro" }],
        groups: [{ external_id: "grp-design", display_name: "Design", issuer: "https://idp.example.com", linked_by: "alice@example.com" }],
        members: [member("bob@example.com", "Bob", 200_000_000), member("fay@example.com", "Fay", 61_100_000)],
        principals: ["svc:design/digest"],
      }),
      team("research"),
    ],
    profiles: [
      {
        name: "dev",
        size_class: "standard",
        replicas: 2,
        sessions_per_pod: 4,
        channel: "stable",
        image: "registry.example.com/troupe/worker:0.17.0-beta",
        provisioner: "kubernetes",
        missing_guarantees: [],
        unenforced: false,
        pods: [pod("troupe-w-dev-0", 0, { active_sessions: 3 }), pod("troupe-w-dev-1", 1, { draining: true, active_sessions: 1 })],
        max_sessions: 12,
        warm_workers: 1,
        // Every part of a spec: what the editor has fields for, what it has none for
        // (identities, GitHub, prices, a server's credential settings, a field the console
        // has never heard of) and what the plane writes itself (`sessionsPerPod`).
        spec: {
          llm: {
            endpoint: "https://llm-gw.example.com/v1",
            provider: "openai",
            model: "glm-5.2",
            smallModel: "qwen3.6-35b",
            secretRef: { name: "llm-gateway", key: "api-key" },
            prices: { "glm-5.2": { input: 0.5, output: 1.5 } },
          },
          egress: { fqdns: ["llm-gw.example.com", "mcp.example.com"], gitHosts: ["github.example.com"] },
          storage: { storageClassName: "fast-ssd" },
          mcpServers: [
            {
              name: "jira",
              url: "https://mcp.example.com/jira",
              credentialRef: "JIRA_TOKEN",
              header: "authorization",
              timeoutMs: 30000,
              secretRef: { name: "jira-mcp", key: "token" },
              credentialMode: "profile",
            },
          ],
          mcpIdentities: [
            {
              server: "wiki",
              clientId: "troupe-dev",
              subject: "sys-dev",
              scope: "wiki.read",
              tokenUrl: "https://login.example.com/oauth2/token",
              transitKey: "troupe-dev",
              keyVersion: 2,
              algorithm: "RS256",
            },
          ],
          github: { permissions: { contents: "write", pull_requests: "write", checks: "read" } },
          configBundleChannel: "stable",
          orgMount: true,
          repositoryOverridesBundle: false,
          personalTools: "allow",
          sandboxHints: { tmpfs: "1Gi" },
          sessionsPerPod: 4,
        },
      },
      {
        name: "ux",
        size_class: "standard",
        replicas: 1,
        sessions_per_pod: 4,
        channel: "stable",
        image: "registry.example.com/troupe/worker:0.17.0-beta",
        provisioner: "kubernetes",
        missing_guarantees: [],
        unenforced: false,
        // ux-1 was retired by a scale-down a month ago: gone until the plane forgets it.
        pods: [pod("troupe-w-ux-0", 0, { active_sessions: 2 }), pod("troupe-w-ux-1", 1, { gone: true, healthy: false, draining: true, last_seen_at: "2026-09-14T10:02:00Z" })],
        warm_workers: 1,
        conditions: [
          { type: "Ready", status: "True", reason: "Reconciled", message: "14 resources reconciled" },
          {
            type: "PlaneCAMissing",
            status: "True",
            reason: "NotWritten",
            message: "the namespace has no troupe-plane-ca yet: the operator has read no CA from /etc/troupe/plane-control-ca/ca.crt",
          },
        ],
        spec: {
          egress: { fqdns: ["mcp.example.com"] },
          configBundleChannel: "stable",
          personalTools: "forbid",
          agents: { deny: ["build", "implementer"] },
          // A sensitive session here is refused every jira tool and publishing (troupe #1567's check shows it).
          sensitive: { markedBy: ["mcp(jira.get_issue)"], deny: ["mcp(jira)", "publish"], sharing: "allowed" },
        },
      },
      {
        name: "heavy",
        size_class: "heavy",
        replicas: 2,
        sessions_per_pod: 2,
        channel: "canary",
        image: "registry.example.com/troupe/worker:0.17.0-beta",
        provisioner: "kubernetes",
        missing_guarantees: [],
        unenforced: false,
        pods: [pod("troupe-w-heavy-0", 0, { capacity: 2, bundle_hash: "sha256:c4a7e9d2" })],
        max_sessions: 4,
        spec: { configBundleChannel: "canary" },
      },
      {
        name: "build-box",
        size_class: "standard",
        replicas: 1,
        sessions_per_pod: 2,
        channel: "stable",
        image: null,
        provisioner: "ssh",
        missing_guarantees: ["sandbox", "egress_by_hostname"],
        unenforced: true,
        pods: [pod("build-box-0", 0, { healthy: false, last_seen_at: null, capacity: 2 })],
      },
    ],
    sessions: [
      session("s-7f3a9c21", "alice@example.com", "core", "dev", {
        title: "Release notes for 0.17",
        last_active_at: "2026-10-13T08:52:00Z",
        last_seq: 212,
        // On a pod, its last turn on the channel's current toolkit (troupe #1562); the others'
        // records are what an access check reads.
        pod: "troupe-w-dev-0",
        toolkit: { version: 2, hash: "sha256:5d1c0b7e", at: "2026-10-13T08:52:00Z", standing: "current" },
        // Offered a rerun at a publish, which its owner put off (troupe #1355).
        proposals: [{ id: "proposal-1", key: "artifact:art-weekly", at: "2026-10-12T09:14:00Z", mode: "direct", by: "rule", answer: "later", answered_at: "2026-10-12T09:20:00Z" }],
      }),
      session("s-7f3a9c22", "dan@example.com", "core", "dev", {
        title: "Flaky test in the gadgets build",
        state: "dormant",
        pinned: true,
        pinned_by: "dan@example.com",
        last_active_at: "2026-10-12T17:10:00Z",
        // Asleep since before stable v2 was published: its last turn ran on v1.
        toolkit: { version: 1, hash: "sha256:9b2f41aa", at: "2026-10-12T17:10:00Z", standing: "behind" },
        // Asked for by its owner through the agent, and not answered yet.
        proposals: [{ id: "proposal-1", key: "artifact:art-deals", at: "2026-10-12T16:58:00Z", mode: "direct", by: "request", answer: null, answered_at: null }],
      }),
      session("s-7f3a9c23", "erin@example.com", "core", "ux", {
        title: "Onboarding flow, second pass",
        last_active_at: "2026-10-13T08:40:00Z",
        workspace_bytes: 64_000_000,
        pod: "troupe-w-ux-0",
        toolkit: { version: 2, hash: "sha256:5d1c0b7e", at: "2026-10-13T08:40:00Z", standing: "current" },
        // Pushed its branch and opened no pull request yet.
        repository: { owner: "example-org", name: "gadgets", ref: "main" },
        github: { branch: "troupe/session-s-7f3a9c23", commit: "9e8d7c6b5a4f3e2d1c0b9a8f7e6d5c4b3a2f1e0d", pushes: 1 },
        // And a second one its owner attached since, pushed to on its own branch (troupe #1207).
        repositories: [
          { owner: "example-org", name: "gadgets", ref: "main", path: ".", github: { branch: "troupe/session-s-7f3a9c23", commit: "9e8d7c6b5a4f3e2d1c0b9a8f7e6d5c4b3a2f1e0d", pushes: 1 } },
          {
            owner: "example-org",
            name: "docs",
            ref: null,
            path: "example-org/docs",
            github: { branch: "troupe/session-s-7f3a9c23", commit: "0b9a8f7e6d5c4b3a2f1e0d9e8d7c6b5a4f3e2d1c", pushes: 1 },
          },
        ],
      }),
      session("s-7f3a9c24", "svc:core/nightly", "core", "dev", {
        title: "nightly-deps: issue 7",
        toolkit: { version: 2, hash: "sha256:5d1c0b7e", at: "2026-10-13T03:02:00Z", standing: "current" },
        origin: "trigger",
        visibility: "team",
        last_active_at: "2026-10-13T03:05:00Z",
        repository: { owner: "example-org", name: "widgets", ref: null },
        github: {
          branch: "troupe/issue-7-fix-login",
          commit: "4f1c2a9e0b7d6c5a4f3e2d1c0b9a8f7e6d5c4b3a",
          pushes: 3,
          pull_request: { number: 7, url: "https://github.example.com/example-org/widgets/pull/7" },
          stopped: { at: "2026-10-13T03:40:00Z", reason: "3 red CI rounds" },
        },
      }),
      session("s-7f3a9c25", "dan@example.com", "core", "dev", {
        title: "Flaky test, the other approach",
        toolkit: { version: 1, hash: "sha256:9b2f41aa", at: "2026-10-11T14:58:00Z", standing: "behind" },
        state: "dormant",
        parent: "s-7f3a9c22",
        last_active_at: "2026-10-11T15:00:00Z",
      }),
      session("s-7f3a9c26", "erin@example.com", "core", "dev", { state: "read_only", agent: "pr-reviewer", failed_reason: "agent_not_here", last_active_at: "2026-10-09T11:20:00Z", object_bytes: 9_800_000 }),
      session("s-7f3a9c27", "alice@example.com", "core", "ux", { state: "dormant", visibility: "private", last_active_at: "2026-10-10T09:45:00Z" }),
      session("s-4b81d003", "bob@example.com", "design", "ux", {
        title: "Settings page, dark mode",
        toolkit: { version: 2, hash: "sha256:5d1c0b7e", at: "2026-10-13T08:28:00Z", standing: "current" },
        last_active_at: "2026-10-13T08:30:00Z",
        last_seq: 97,
      }),
      // Sensitive since a jira read marked it (ux's markedBy rule): refused what ux's deny rule names.
      session("s-4b81d004", "fay@example.com", "design", "ux", {
        title: "Customer interview notes",
        toolkit: { version: 2, hash: "sha256:5d1c0b7e", at: "2026-10-12T13:58:00Z", standing: "current" },
        sensitive: { at: "2026-10-12T13:40:00Z", by: "mcp.jira.get_issue", how: "call" },
        state: "dormant",
        last_active_at: "2026-10-12T14:00:00Z",
      }),
      session("s-4b81d005", "bob@example.com", "design", "ux", {
        title: "Icon set review",
        toolkit: { version: 1, hash: "sha256:9b2f41aa", at: "2026-10-08T09:55:00Z", standing: "behind" },
        state: "dormant",
        last_active_at: "2026-10-08T10:00:00Z",
      }),
    ],
  });
  // Two versions of stable, the second current and on every pod; one of canary, which
  // the heavy profile follows.
  const reviewer = { name: "pr-reviewer", definition: "---\nmode: primary\ndescription: Reviews a pull request against the checklist.\n---\nYou review pull requests.", skills: ["review-checklist"] };
  const checklist = { name: "review-checklist", description: "How we review.", files: { "SKILL.md": "---\nname: review-checklist\n---\nRead the diff twice.", "checklist.md": "- tests\n- docs" } };
  const jira = { name: "jira", url: "https://mcp.example.com/jira", credential_ref: "JIRA_TOKEN", permission: "ask", tools: ["search_issues", "get_issue"] };
  admin.bundles.set("stable", [
    {
      channel: "stable",
      version: 1,
      hash: "sha256:9b2f41aa",
      content: { schema: 1, agents: [reviewer], skills: [checklist], mcp_servers: [jira] },
      published_at: "2026-10-02T10:00:00Z",
      published_by: "alice@example.com",
      retired_at: null,
    },
    {
      channel: "stable",
      version: 2,
      hash: "sha256:5d1c0b7e",
      content: {
        schema: 1,
        agents: [reviewer, { name: "docs-writer", definition: "---\nmode: subagent\ndescription: Writes the docs a change needs.\n---\nYou write docs." }],
        skills: [checklist],
        mcp_servers: [jira, { name: "wiki", url: "https://wiki.example.com/mcp", credential_mode: "client_credentials", permission: "auto" }],
      },
      published_at: "2026-10-09T14:20:00Z",
      published_by: "alice@example.com",
      retired_at: null,
    },
  ]);
  admin.bundles.set("canary", [
    {
      channel: "canary",
      version: 1,
      hash: "sha256:c4a7e9d2",
      content: {
        schema: 1,
        agents: [reviewer],
        // A skill with no description, open to every agent: the toolkit page marks the gap.
        skills: [checklist, { name: "release-notes", agents: "all", files: { "SKILL.md": "---\nname: release-notes\n---\nWrite the notes from the merged pull requests." } }],
        mcp_servers: [
          { name: "tracker", url: "http://tracker.tools.svc:8080/mcp", credential_ref: "TRACKER_TOKEN" },
          { name: "calendar", url: "https://calendar.example.com/mcp", credential_mode: "person" },
        ],
      },
      published_at: "2026-10-11T08:00:00Z",
      published_by: "alice@example.com",
      retired_at: null,
    },
  ]);
  // Core may use the reviewer on dev: a version without it takes that away from core.
  admin.entitlements.push({ team: "core", profile: "dev", kind: "agent", name: "pr-reviewer", mode: "allow" });
  const nightly = {
    principal: "svc:core/nightly",
    profile: "dev",
    agent: "pr-reviewer",
    source: { kind: "schedule", cron: "0 3 * * 1-5", tz: "UTC" },
    prompt_template: "Update the dependencies of {{trigger.name}} and open a pull request.",
    terms: { max_turns: 80, approvals: "deny" },
    visibility: "team",
    review: "required",
    notify: ["dan@example.com"],
    notify_url: null,
    concurrency: 1,
  };
  admin.triggerRows.push(
    {
      id: "trg-core-nightly-deps",
      team: "core",
      name: "nightly-deps",
      enabled: true,
      ...nightly,
      last_fired_at: "2026-10-13T03:00:00Z",
      created_by: "dan@example.com",
      updated_at: "2026-10-05T12:00:00Z",
      revisions: [],
    },
    {
      id: "trg-design-weekly-digest",
      team: "design",
      name: "weekly-digest",
      principal: "svc:design/digest",
      profile: "ux",
      agent: null,
      enabled: false,
      source: { kind: "webhook", provider: "github" },
      prompt_template: "Summarise what changed in {{event.repository}} this week.",
      terms: null,
      visibility: "team",
      review: "none",
      notify: [],
      notify_url: "https://hooks.example.com/troupe",
      concurrency: 2,
      last_fired_at: null,
      created_by: "bob@example.com",
      updated_at: "2026-10-08T09:00:00Z",
      revisions: [],
    },
  );
  for (const row of admin.triggerRows) admin.revise(row, row.created_by, row.updated_at);
  // What core's and design's triggers have done: a run that opened a draft pull request and
  // went round CI twice, one that failed and nobody has read, one the cap skipped, and
  // design's waiting on a person.
  const run = (fields: Partial<FakeRun> & { id: string; team: string; trigger: string; fired_at: string }): FakeRun => ({
    trigger_id: `trg-${fields.team}-${fields.trigger}`,
    idempotency_key: `k-${fields.id}`,
    session_id: `s-${fields.id}`,
    fired_by: "system:scheduler",
    source: "schedule",
    revision: 1,
    revision_hash: "9f2c41aa",
    event: {},
    state: "done",
    status: "done",
    done_reason: "finished",
    failed_reason: null,
    pending_approvals: 0,
    pending_questions: 0,
    cost_micros: 1_250_000,
    repository: null,
    issue: null,
    github: null,
    reviewed_by: null,
    reviewed_at: null,
    ...fields,
  });
  admin.runRows.push(
    run({
      id: "run-fix-7",
      team: "core",
      trigger: "nightly-deps",
      fired_at: "2026-10-15T03:00:00Z",
      fired_by: "github:triager",
      source: "webhook",
      cost_micros: 3_400_000,
      outcome: "done",
      ended_at: "2026-10-15T03:52:00Z",
      problems: 1,
      actions: [
        { server: "tracker", tool: "comment", ok: 2, failed: 1, refused: 0, stopped: 0 },
        { server: null, tool: "shell", ok: 6, failed: 0, refused: 0, stopped: 0 },
        { server: null, tool: "web_fetch", ok: 0, failed: 0, refused: 1, stopped: 0 },
      ],
      repository: "example-org/widgets",
      issue: { number: 7, url: "https://github.example.com/example-org/widgets/issues/7", title: "Widgets wobble" },
      github: {
        base: "a".repeat(40),
        branch: "troupe/issue-7",
        commit: "2".repeat(40),
        pushes: 2,
        pushed_at: "2026-10-15T03:40:00Z",
        pull_request: { number: 21, url: "https://github.example.com/example-org/widgets/pull/21" },
        rounds: [
          { commit: "1".repeat(40), state: "red", failing: ["test (ubuntu)"], at: "2026-10-15T03:20:00Z" },
          { commit: "2".repeat(40), state: "green", failing: [], at: "2026-10-15T03:50:00Z" },
        ],
      },
    }),
    run({ id: "run-nightly-14", team: "core", trigger: "nightly-deps", fired_at: "2026-10-14T03:00:00Z", state: "failed", status: "interrupted", done_reason: null, failed_reason: "the turn hit its wall clock", cost_micros: 900_000 }),
    run({
      id: "run-nightly-13",
      team: "core",
      trigger: "nightly-deps",
      fired_at: "2026-10-13T03:00:00Z",
      session_id: null,
      state: "skipped",
      status: null,
      done_reason: null,
      cost_micros: null,
      reason: "nightly-deps allows 1 run at once (concurrency), and one is going",
      reviewed_by: "dan@example.com",
      reviewed_at: "2026-10-13T09:00:00Z",
    }),
    run({
      id: "run-nightly-12",
      team: "core",
      trigger: "nightly-deps",
      fired_at: "2026-10-11T03:00:00Z",
      state: "failed",
      status: "idle",
      done_reason: null,
      cost_micros: 0,
      outcome: "failed",
      reason: "its prompt was never run: its session went to sleep before a turn started",
      reviewed_by: "dan@example.com",
      reviewed_at: "2026-10-11T09:00:00Z",
    }),
    run({ id: "run-digest-1", team: "design", trigger: "weekly-digest", fired_at: "2026-10-12T08:00:00Z", source: "webhook", state: "waiting", status: "waiting", done_reason: null, pending_approvals: 1, cost_micros: 200_000 }),
  );
  admin.stored.set("client_model_default", "glm-5.2");
  admin.stored.set("client_enforced", { approvals: "wait", max_turns: 200 });
  admin.stored.set("default_erase_after_days", 180);
  admin.policies["tui"] = { recommended: "0.16.0-beta", minimum: "0.14.0-beta", blocked: ["0.15.0-beta"], updated_by: "alice@example.com", updated_at: "2026-10-11T09:30:00Z" };
  // Which version each person's clients last ran: one current, one behind, one blocked and
  // one below the minimum in the terminal; one daemon, current.
  const seen = (subject: string, display_name: string, component: string, version: string, since: string, platform: string | null = null): SeenClient => ({
    subject,
    display_name,
    component,
    version,
    platform,
    since,
    seen_at: "2026-10-13T08:55:00Z",
  });
  admin.seen.push(
    seen("alice@example.com", "Alice", "tui", "0.16.0-beta", "2026-10-11T10:00:00Z", "macos/aarch64"),
    seen("erin@example.com", "Erin", "tui", "0.14.2-beta", "2026-10-02T14:00:00Z", "linux/x86_64"),
    seen("dan@example.com", "Dan", "tui", "0.15.0-beta", "2026-10-09T09:00:00Z"),
    seen("fay@example.com", "Fay", "tui", "0.13.0-beta", "2026-09-30T16:20:00Z", "windows/x86_64"),
    seen("bob@example.com", "Bob", "daemon", "0.16.0-beta", "2026-10-12T11:00:00Z"),
  );
  // The GitHub App, set and installed on one organisation, which GitHub knows by the same key.
  Object.assign(admin.github, {
    app_id: 4242,
    api_url: null,
    installations: [{ owner: "example-org", installation_id: 77001 }],
    key: { type: "rsa-2048", fingerprint: "SHA256:qZk3cX9mVb2fT0aLr8Hn1yWp4sEo6uJd7gKi5", version: 1 },
    updated_by: "alice@example.com",
    updated_at: "2026-10-12T10:00:00Z",
  });
  admin.github.webhook_secret_version = 1;
  admin.deliveries.push(
    { id: "7a1e0c00-1", event: "issues", action: "opened", received_at: "2026-10-13T02:58:00Z", outcome: { fired: [{ trigger: "nightly-deps", run: "r-0c11a7", session_id: null }] } },
    { id: "7a1e0c00-2", event: "pull_request_review", action: "submitted", received_at: "2026-10-13T09:12:00Z", outcome: { resumed: "s-7f3a9c24" } },
    { id: "7a1e0c00-3", event: "push", action: null, received_at: "2026-10-13T09:30:00Z", outcome: { ignored: "push is not an event this plane acts on" } },
  );
  admin.githubKnows = { app_id: 4242, slug: "troupe-example", fingerprint: "SHA256:qZk3cX9mVb2fT0aLr8Hn1yWp4sEo6uJd7gKi5", installations: [{ owner: "example-org", installation_id: 77001 }] };
  // The build box is a machine of somebody's, registered and enrolled; a second never was.
  admin.hostRows.push(
    { name: "build-box-0", profile: "build-box", address: "10.20.0.14", enabled: true, registered_at: "2026-10-03T09:00:00Z", last_enrolled_at: "2026-10-13T06:00:00Z" },
    { name: "build-box-1", profile: "build-box", address: null, enabled: true, registered_at: "2026-10-12T16:00:00Z", last_enrolled_at: null },
  );
  // Dan arrived by sign-in and SCIM under two keys with one email: the provider's two
  // values for him differ.
  admin.peopleAlike.push({
    by: "email",
    people: [
      { id: "u-dan-1", subject: "dan@example.com", external_id: null, user_name: null, email: "dan@example.com", display_name: "Dan", origin: "sign-in" },
      { id: "u-dan-2", subject: "6f1e2d3c-4b5a-4968-8776-1a2b3c4d5e6f", external_id: "6f1e2d3c-4b5a-4968-8776-1a2b3c4d5e6f", user_name: "dan@example.com", email: "dan@example.com", display_name: "Dan", origin: "scim" },
    ],
    likely: "a sign-in keyed one on the sub claim and SCIM the other on its externalId (else its userName), and the two values differ: make them the same at the provider",
  });
  // A person-mode server on dev: each person connects their own credential to it.
  admin.personServers.push({ name: "calendar", slot: "calendar", profiles: ["dev"] });
  admin.connected.add("dan@example.com|calendar");
  Object.assign(admin.scimState, { token_set: true, rotated_at: "2026-10-04T08:00:00Z", rotated_by: "alice@example.com", last_seen_at: new Date(Date.now() - 3_600_000).toISOString(), last_seen_op: "PATCH /Groups/grp-core" });
  // What the plane would have recorded getting here: some history for the Audit screen.
  admin.audit.push(
    { actor: "alice@example.com", action: "team.enable", subject_kind: "team", subject_id: "core", detail: { group: "grp-core" }, occurred_at: "2026-10-01T09:00:00Z" },
    { actor: "alice@example.com", action: "team.grant", subject_kind: "team", subject_id: "core", detail: { profile: "dev" }, occurred_at: "2026-10-01T09:02:00Z" },
    { actor: "alice@example.com", action: "team.enable", subject_kind: "team", subject_id: "design", detail: { group: "grp-design" }, occurred_at: "2026-10-02T10:15:00Z" },
    { actor: "alice@example.com", action: "team.admin.add", subject_kind: "team", subject_id: "design", detail: { subject: "bob@example.com" }, occurred_at: "2026-10-02T10:16:00Z" },
    { actor: "dan@example.com", action: "team.update", subject_kind: "team", subject_id: "core", detail: { idle_timeout_seconds: { from: 1800, to: 1200 } }, occurred_at: "2026-10-07T13:41:00Z" },
    { actor: "alice@example.com", action: "setting.put", subject_kind: "setting", subject_id: "client_model_default", detail: { client_model_default: { from: null, to: "glm-5.2" } }, occurred_at: "2026-10-10T08:05:00Z" },
    { actor: "alice@example.com", action: "clients.put", subject_kind: "clients", subject_id: "tui", detail: { minimum: { from: null, to: "0.14.0-beta" } }, occurred_at: "2026-10-11T09:30:00Z" },
  );
  // The organisation's memory, two versions in, as a plane in use has it.
  admin.memory.set("organisation", [
    { version: 1, text: "We deploy on Tuesdays.", changed_by: "alice@example.com", changed_at: "2026-10-12T09:00:00Z" },
    { version: 2, text: "We deploy on Tuesdays.\nThe on-call rota is in the wiki.", changed_by: "alice@example.com", changed_at: "2026-10-14T11:20:00Z" },
  ]);
  // Two running sessions read it: one on a pod whose last turn was before version 2, and one
  // on a person's machine that has it.
  admin.memoryReaders.set("organisation", [
    { session_id: "s-7f3a9c21", where: "pod", owner: "alice@example.com", profile: "dev", team: "core", version: 1, turn_at: "2026-10-14T11:05:00Z" },
    { session_id: "laptop-9b1d", where: "machine", owner: "erin@example.com", profile: null, team: null, version: 2, turn_at: "2026-10-14T11:40:00Z" },
  ]);
  admin.memoryStanding.set("s-7f3a9c21", "behind");
  admin.memoryStanding.set("s-7f3a9c23", "current");
  // Two entries agents proposed and nobody has decided yet: one for core, from a pod's
  // session, and one for the whole organisation, from a person's machine.
  admin.propose({ id: "p-core-1", scope: "team", team: "core", topic: "Releases", entry: "Releases go out on Tuesdays after the freeze lifts.", by: "erin@example.com", session_id: "s-7f3a9c21", agent: "build", at: "2026-10-14T12:02:00Z" });
  admin.propose({ id: "p-org-1", scope: "organisation", team: null, topic: "Tone", entry: "Write commit messages in the present tense.", by: "dan@example.com", session_id: "laptop-9b1d", agent: "root", where: "machine", at: "2026-10-14T12:30:00Z" });
  // Two webhook notification channels (troupe #1346): core's in Teams, and the organisation's
  // in Rocket.Chat, whose URL stopped answering, so it is gone until it is given a new one.
  admin.channels.seed({ name: "core-teams", team: "core", preset: "teams", url: "https://example.webhook.office.com/workflows/core" });
  admin.channels.seed({
    name: "everyone-chat",
    preset: "rocketchat",
    url: "https://chat.example.com/hooks/abc/gone",
    state: "gone",
    gone_reason: "chat.example.com answered 410",
    gone_at: "2026-10-14T09:00:00Z",
  });
  return admin;
}
