// Troupe protocol v1 — the shapes a client sees. Mirrors PROTOCOL.md; additive-only
// within the major version, so every object type here is open (`[k: string]: unknown`).

export type JsonRpcId = number | string;

export interface JsonRpcRequest {
  jsonrpc: "2.0";
  id: JsonRpcId;
  method: string;
  params?: unknown;
}

export interface JsonRpcNotification {
  jsonrpc: "2.0";
  method: string;
  params?: unknown;
}

export interface JsonRpcError {
  code: number;
  message: string;
  data?: Record<string, unknown>;
}

export interface JsonRpcResponse {
  jsonrpc: "2.0";
  id: JsonRpcId;
  result?: unknown;
  error?: JsonRpcError;
}

export type JsonRpcMessage = JsonRpcRequest | JsonRpcNotification | JsonRpcResponse;

/** Error `message` tokens from PROTOCOL.md §10. */
export const ErrorCodes = {
  parse_error: -32700,
  invalid_request: -32600,
  method_not_found: -32601,
  invalid_params: -32602,
  internal_error: -32603,
  not_initialized: -32001,
  unsupported_version: -32002,
  unauthenticated: -32003,
  forbidden: -32004,
  not_found: -32005,
  conflict: -32006,
  stale_version: -32007,
  capacity: -32008,
  resync_required: -32009,
  unavailable: -32010,
  rate_limited: -32011,
  payload_too_large: -32012,
  consent_required: -32013,
  budget_exhausted: -32014,
  managed_by_gitops: -32015,
  update_required: -32016,
} as const;

export type Scope = "observe" | "control" | "admin";

export interface Principal {
  subject: string;
  display_name?: string;
  kind: string;
  [k: string]: unknown;
}

export interface InitializeResult {
  protocol_version: string;
  server_info: { name: string; version: string; instance_id: string; [k: string]: unknown };
  capabilities: Record<string, unknown>;
  principal: Principal;
  scopes: Scope[];
  limits?: { max_message_bytes?: number; outbound_queue?: number; [k: string]: unknown };
  auth?: { expires_at?: number; [k: string]: unknown };
  [k: string]: unknown;
}

export interface Actor {
  subject?: string;
  kind: string;
  [k: string]: unknown;
}

/** A persisted, hash-chained event (PROTOCOL.md §4, "Durable events"). */
export interface DurableEvent {
  seq: number;
  prev_hash: string | null;
  ts: string;
  actor: Actor;
  agent: string[];
  type: string;
  v: number;
  data: Record<string, unknown>;
  ephemeral?: false;
  [k: string]: unknown;
}

/** Never persisted, may be dropped under load. */
export interface EphemeralEvent {
  ephemeral: true;
  type: string;
  agent: string[];
  data: Record<string, unknown>;
  [k: string]: unknown;
}

export type TroupeEvent = DurableEvent | EphemeralEvent;

export function isDurable(e: TroupeEvent): e is DurableEvent {
  return typeof (e as DurableEvent).seq === "number";
}

export interface EventEnvelope {
  topic: string;
  session_id?: string;
  event: TroupeEvent;
  [k: string]: unknown;
}

export interface LlmDeltaData {
  kind: "text" | "thinking" | "tool_use" | string;
  text?: string;
  fragment?: string;
  id?: string;
  name?: string;
  [k: string]: unknown;
}

/**
 * What happened in a session while nobody was reading it (PROTOCOL.md §6, `session.list`):
 * the root agent's turns that ended, and the approvals and questions it raised, counted
 * from when the last subscriber left; `since` is the first of them, `null` with nothing to
 * say. Empty while a client is subscribed, and cleared by the next subscription — never
 * by a listing. A daemon from before it says nothing, so every reader of it is optional.
 */
export interface Unseen {
  turns: number;
  approvals: number;
  questions: number;
  since: string | null;
  [k: string]: unknown;
}

export interface SubscribeResult {
  subscription_id: string;
  head_seq: number;
  [k: string]: unknown;
}

export interface SessionCreateResult {
  session_id: string;
  workspace: string;
  worktree?: string | null;
  branch?: string | null;
  [k: string]: unknown;
}

export interface ResyncRequired {
  subscription_id: string;
  topic: string;
  last_seq: number;
}

export interface AuthExpiring {
  expires_at: number;
}

/**
 * `config.changed`: a settings file the daemon writes has changed, whoever changed it
 * (troupe #57). `keys` names what changed in it; a client reads `config.get` again for
 * the values. `org` is the copy of the organisation's document, and `versions` the
 * plane's version policy, which the daemon asks the plane for again while signed in
 * (#657); `path` is then the plane's URL.
 */
export interface ConfigChanged {
  scope: "user" | "project" | "local" | "org" | "versions";
  path: string;
  keys: string[];
  workspace?: string;
}

/**
 * A server → client request the client must answer (client-hosted tools, §8). `name` is
 * the tool as the model called it, `client.` prefix and all.
 */
export interface ToolInvoke {
  call_id: string;
  session_id?: string;
  name: string;
  arguments: Record<string, unknown>;
  [k: string]: unknown;
}

export interface BlobResponse {
  blob: string;
  size: number;
  /** Inclusive, where a server says it: the bytes asked for, stopping at the blob's end. */
  range?: [number, number];
  encoding: "base64" | string;
  data: string;
  [k: string]: unknown;
}

export interface FsEntry {
  path: string;
  name: string;
  kind: "file" | "directory" | "other" | string;
  size: number;
  /** When it last changed, ISO 8601 in UTC; null where the mount cannot say, absent from an older server. */
  modified?: string | null;
  [k: string]: unknown;
}

export interface FsListing {
  path: string;
  entries: FsEntry[];
  [k: string]: unknown;
}

export interface FsFile {
  path: string;
  content: string;
  size: number;
  /** `sha256:…`, the same hash `fs_changed` carries. */
  hash: string;
  [k: string]: unknown;
}

/**
 * One document in a session's scratchpad (issue #472): what an agent's `show` wrote under
 * `name`, at its latest version. `scratch.list` lists them in the order each name was
 * first written, and `scratch_updated` carries one each time it is written; the text is
 * read with `fs.read` on `path` (`scratch:/<name>`), which answers the same `hash`.
 */
export interface ScratchDocument {
  /** Lowercase ASCII letters, digits, `.`, `-` and `_`: `plan.md`. */
  name: string;
  path: string;
  kind: "markdown" | "mermaid" | "json" | "csv" | "text" | string;
  title: string;
  /** Bytes. */
  size: number;
  /** `sha256:…`. */
  hash: string;
  /** 1 for the first write of the name in the session, 2 for the second, … */
  version: number;
  /** When the latest version was written: `scratch.list`'s, or the event's `ts` in a fold. */
  updated_at: string;
  /** The `show` call that wrote the latest version, where its event named one. */
  call_id?: string;
  /**
   * `scratch.list` only: set on a document whose words could not be brought back after a
   * sleep, which `fs.read` answers `not_found`. Absent on one that is fine, and in a fold.
   */
  lost?: true;
  [k: string]: unknown;
}

export interface ScratchList {
  documents: ScratchDocument[];
  [k: string]: unknown;
}

/** One argument of a slash command, for completion and the usage line. */
export interface CommandArg {
  name: string;
  required: boolean;
  kind: "window" | "file" | "text" | string;
  [k: string]: unknown;
}

/**
 * One slash command as `commands.list` lists it: the one table behind every client's
 * palette (PROTOCOL.md §6). `availability` is what the command needs, for the client to
 * judge and say rather than hide the row. `source` `user` or `project` is a command a
 * markdown file defines, which `commands.run` runs; its `body` is the prompt it sends, as
 * the file has it (troupe Decision 814), absent from every other row and from a daemon
 * older than it. `summary` and `detail` are words true in any client; `summaries` and
 * `details`, where a row has them, hold a client's own (`tui`, `desktop`), which that
 * client shows instead. `availability` `tui` is the terminal client's alone, and another
 * client leaves the row out; `availabilities`, on such a row, holds a client's own
 * requirement (`/merge`'s `{ tui: "local" }`), which that client judges instead.
 */
export interface CommandEntry {
  name: string;
  aliases: string[];
  section: "session" | "navigate" | "workspace" | "setup" | "agents" | "custom" | "quit" | string;
  summary: string;
  usage: string;
  args: CommandArg[];
  availability: "always" | "window" | "local" | "plane" | "tui" | string;
  source: "builtin" | "agent" | "user" | "project" | string;
  detail: string;
  example: string | null;
  body?: string;
  summaries?: Record<string, string>;
  details?: Record<string, string>;
  /** A client's own usage where it takes other arguments (`/hq`'s `{ desktop: "/hq" }`). */
  usages?: Record<string, string>;
  /** A client's own example, `null` for none, beside its own usage. */
  examples?: Record<string, string | null>;
  availabilities?: Record<string, string>;
  [k: string]: unknown;
}

export interface CommandsList {
  /** Grouped by section, in the order a palette shows them. */
  commands: CommandEntry[];
  [k: string]: unknown;
}

export interface GoalResult {
  goal: string | null;
  set_by: string | null;
  set_at: string | null;
  [k: string]: unknown;
}

/**
 * What `session.effort.get` answers: the session's own reasoning effort and temperature,
 * what the next call sends, and what the model and the ceiling allow. A session nothing
 * runs says only its choice, with `model` and `takes` null.
 */
export interface SessionEffort {
  model: string | null;
  effort: {
    chosen: string | null;
    value: string | null;
    /** `session`, `model`, or null where the model's own default applies. */
    source: string | null;
    takes: boolean | null;
    limit: string | null;
    limit_source: string | null;
    choices: string[];
  };
  temperature: { chosen: number | null; value: number | null; takes: boolean | null; why?: string };
  [k: string]: unknown;
}

export interface LoopStarted {
  accepted: boolean;
  loop_id: string;
  max_iterations: number;
  [k: string]: unknown;
}

/** The session's latest loop, as `session.loop.get` reads it from the log. */
export interface LoopInfo {
  loop_id: string;
  state: "running" | "stopped" | string;
  iteration: number;
  max_iterations: number | null;
  failures?: number;
  reason: string | null;
  detail?: string | null;
  summary?: string | null;
  goal?: string | null;
  started_by?: string | null;
  started_at?: string | null;
  [k: string]: unknown;
}
