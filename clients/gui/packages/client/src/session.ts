import type { AgentDefinition, AgentRow, AgentSkippedFile, ProfileSwitch } from "./agents.js";
import { TroupeRpcError } from "./connection.js";
import type { TroupeConnection } from "./connection.js";
import type { SessionConfig } from "./config.js";
import type { InstructionsContext } from "./instructions.js";
import type { GateAnswer } from "./transcript.js";
import type { ViewCallAsk, ViewCallResult, ViewOpened } from "./views.js";
import type {
  BlobResponse,
  CommandsList,
  DurableEvent,
  FsFile,
  FsListing,
  EventEnvelope,
  GoalResult,
  SessionEffort,
  LlmDeltaData,
  LoopInfo,
  LoopStarted,
  ScratchDocument,
  ScratchList,
  SessionCreateResult,
  SubscribeResult,
  TroupeEvent,
} from "./types.js";
import { ErrorCodes, isDurable } from "./types.js";
import { CHECKPOINTS, EARLIER_PAGE, isCheckpoint } from "./opening.js";

/**
 * An answer to an approval. `allow_always` writes a lasting per-tool rule for the person;
 * a client offers it only where the server named `ALLOW_ALWAYS` among its capabilities at
 * `initialize` (troupe #920).
 */
export type ApprovalDecision = "allow" | "deny" | "allow_session" | "allow_always";

/** The capability a server names at `initialize` when `approval.respond` takes `allow_always`. */
export const ALLOW_ALWAYS = "approval_allow_always";

/**
 * The capability a laptop's daemon names at `initialize` over the plane's relay when it
 * takes `allow_session` from there (troupe #932); one from before answers a call once.
 */
export const RELAYED_ALLOW_SESSION = "relayed_allow_session";

/**
 * The capability a server names at `initialize` when `fs.upload` takes `artifact` in place of
 * bytes: it fetches the artifact's files from the plane into the session's workspace itself,
 * a pod over its control link and a daemon with its sign-in (troupe #920).
 */
export const UPLOAD_ARTIFACT = "fs_upload_artifact";

/**
 * The capability a server names at `initialize` when `fs.upload` takes `expected_hash`, the
 * hash of the file as the client read it, and refuses an upload over a file that holds
 * anything else with `conflict`, and takes `idempotency_key` (troupe #1349).
 */
export const UPLOAD_EXPECTED_HASH = "fs_upload_expected_hash";

/**
 * The capability a server names at `initialize` when `fs.upload` takes `bytes`, the base64 of
 * any file, in place of `content`, its text (troupe #1594). A server from before it has no
 * spelling for a file that is not UTF-8.
 */
export const UPLOAD_BYTES = "fs_upload_bytes";

/** What an upload carries: the file's text, or the base64 of its bytes where it is not text. */
export type UploadBody = { content: string } | { bytes: string };

/** What `fs.upload` of a file answers; `hash` from a server that names `UPLOAD_EXPECTED_HASH`. */
export interface FsUploaded {
  path: string;
  bytes: number;
  hash?: string;
}

/**
 * An `fs.upload` refused because the file changed since it was read (`conflict`): the file as
 * it is now, its `content` only where it is text of at most a mebibyte, and `hash` and `size`
 * null where it is gone. An upload that means to replace it sends that `hash` again.
 */
export interface FsConflict {
  reason: string;
  path: string;
  hash: string | null;
  size: number | null;
  content?: string;
}

/** The conflict an `fs.upload` was refused with, or null for any other failure. */
export function uploadConflict(e: unknown): FsConflict | null {
  if (!(e instanceof TroupeRpcError) || e.method !== "fs.upload" || e.code !== ErrorCodes.conflict || !e.data) return null;
  const d = e.data;
  if (typeof d["path"] !== "string") return null;
  return {
    reason: typeof d["reason"] === "string" ? d["reason"] : e.message,
    path: d["path"],
    hash: typeof d["hash"] === "string" ? d["hash"] : null,
    size: typeof d["size"] === "number" ? d["size"] : null,
    ...(typeof d["content"] === "string" ? { content: d["content"] } : {}),
  };
}

// `session:/notes.md` and `notes.md` are one file of the session.
function fileKey(path: string): string {
  if (path.startsWith("session:/")) return fileKey(path.slice("session:/".length));
  if (path.startsWith("./")) return fileKey(path.slice(2));
  return path;
}

/** What `fs.upload` with `artifact` answers: the version it put, and where each file landed. */
export interface ArtifactAttached {
  artifact: string;
  title?: string;
  version?: number;
  files: Array<{ path: string; bytes: number }>;
}

export interface SessionViewHooks {
  /** Every event for this session, durable or ephemeral, in arrival order. */
  onEvent?: (e: TroupeEvent) => void;
  /** Streaming text from the model. Expect to lose some under load. */
  onDelta?: (d: LlmDeltaData, agent: string[]) => void;
  onApprovalRequested?: (data: DurableEvent["data"]) => void;
  /** The agent's `ask_user`, or the harness's budget question (`call_id` `budget-<n>`). */
  onQuestionAsked?: (data: DurableEvent["data"]) => void;
}

/**
 * A client-side view of one session: subscribes, tracks the last processed `seq`
 * (for resubscribing after a disconnect or `resync_required`), and turns "send a
 * prompt, wait for the turn to finish" into a promise.
 *
 * The connection may be to a local daemon or a worker pod; the session speaks the
 * same protocol on both.
 */
export class SessionView {
  readonly sessionId: string;
  /**
   * The cursor. It belongs to the view rather than to the socket, which is what makes
   * a reconnection invisible: the new subscription starts from the last seq this view
   * actually processed, and the server answers with no gap and no duplicate.
   */
  lastSeq = 0;
  headSeq = 0;
  /**
   * Open from the session's latest checkpoint where the server keeps them (troupe #1182):
   * the first subscription, from 0, asks `from: "checkpoint"` instead, and `checkpoint` is
   * what it answered, null for a session that never compacted. A resubscription goes on
   * from the cursor as before.
   */
  fromCheckpoint = false;
  checkpoint: DurableEvent | null = null;
  subscriptionId: string | null = null;
  /** The `presence:<id>` subscription, once `followPresence` asked for it. */
  presenceId: string | null = null;
  private presence = false;
  private presenceAsking = false;
  /** Moves on with every socket and every unsubscription, so a late answer knows it is late. */
  private generation = 0;

  private connection: TroupeConnection | null = null;
  /**
   * What this view last read or wrote of each of the session's files, path to hash: `fs.read`'s
   * answers and its own uploads'. An upload of the same path carries it as `expected_hash`.
   */
  private readonly readHashes = new Map<string, string>();
  private readonly hooks: SessionViewHooks;
  private readonly waiters: Array<(e: TroupeEvent) => boolean> = [];
  private readonly listeners = new Set<(e: TroupeEvent) => void>();

  /**
   * `new SessionView(sessionId, hooks)` leaves the view unbound, for a caller that will
   * replace the socket under it (see `SessionAttachment`). Passing a connection first
   * binds it in one step, which is what a script with one socket wants.
   */
  constructor(connOrId: TroupeConnection | string, sessionIdOrHooks?: string | SessionViewHooks, hooks: SessionViewHooks = {}) {
    if (typeof connOrId === "string") {
      this.sessionId = connOrId;
      this.hooks = (sessionIdOrHooks as SessionViewHooks) ?? {};
    } else {
      this.connection = connOrId;
      this.sessionId = sessionIdOrHooks as string;
      this.hooks = hooks;
    }
  }

  /** The socket this view is speaking over. */
  get conn(): TroupeConnection {
    if (!this.connection) throw new Error(`session ${this.sessionId} is not attached to a connection`);
    return this.connection;
  }

  /** Point the view at a (new) socket. The cursor is untouched. */
  bind(conn: TroupeConnection): void {
    this.connection = conn;
    this.subscriptionId = null; // subscriptions belong to the socket that made them
    this.presenceId = null;
    this.generation += 1;
  }

  unbind(): void {
    this.connection = null;
    this.subscriptionId = null;
    this.presenceId = null;
    this.generation += 1;
  }

  get topic(): string {
    return `session:${this.sessionId}`;
  }

  /** Route an envelope here if it is ours. Returns true if consumed. */
  handle(envelope: EventEnvelope): boolean {
    if (envelope.topic !== this.topic && envelope.session_id !== this.sessionId) return false;
    const e = envelope.event;
    if (isDurable(e)) {
      if (e.seq <= this.lastSeq) return true; // duplicate after a resubscribe
      this.lastSeq = e.seq;
      if (e.type === "approval_requested") this.hooks.onApprovalRequested?.(e.data);
      if (e.type === "question_asked") this.hooks.onQuestionAsked?.(e.data);
    } else if (e.type === "llm_delta") {
      this.hooks.onDelta?.(e.data as LlmDeltaData, e.agent);
    }
    this.hooks.onEvent?.(e);
    for (const l of this.listeners) l(e);
    for (let i = this.waiters.length - 1; i >= 0; i--) {
      if (this.waiters[i]!(e)) this.waiters.splice(i, 1);
    }
    return true;
  }

  /**
   * Subscribe. `fromSeq` defaults to the last seq processed, so the same call is both
   * the first subscribe (0 replays everything) and the one made after a disconnect or a
   * `resync_required` — the server promises exactly one event per seq at the boundary,
   * so resuming from the cursor leaves no gap and no duplicate.
   */
  async subscribe(fromSeq: number = this.lastSeq, level: "detail" | "summary" = "detail"): Promise<SubscribeResult> {
    const atCheckpoint = fromSeq === 0 && this.fromCheckpoint && this.capabilities[CHECKPOINTS] === true;
    const r = await this.conn.call<SubscribeResult>("subscribe", {
      command_id: this.conn.nextCommandId(),
      topic: this.topic,
      level,
      ...(atCheckpoint ? { from: "checkpoint" } : { from_seq: fromSeq }),
    });
    this.subscriptionId = r.subscription_id;
    this.headSeq = r.head_seq;
    if (atCheckpoint) this.checkpoint = isCheckpoint(r.checkpoint) ? r.checkpoint : null;
    // A new socket holds no presence yet; one that still has it is not asked twice.
    if (this.presence) await this.subscribePresence();
    return r;
  }

  /**
   * Hear who is in the session as they come and go: its `presence:<id>` topic, a
   * subscription of its own, made now and again with every resubscription. A server that
   * does not carry presence, or refuses it, leaves the view as it was.
   */
  async followPresence(): Promise<void> {
    if (this.presence) return;
    this.presence = true;
    if (this.subscriptionId && this.connection) await this.subscribePresence();
  }

  private async subscribePresence(): Promise<void> {
    if (this.presenceId || this.presenceAsking) return;
    this.presenceAsking = true;
    const conn = this.conn;
    const asked = this.generation;
    try {
      const r = await conn.call<SubscribeResult>("subscribe", { command_id: conn.nextCommandId(), topic: `presence:${this.sessionId}` });
      // Let go of meanwhile, or moved to another socket: a subscription nobody will undo
      // would count as somebody reading the session for as long as the socket lasts.
      if (this.generation !== asked) void conn.call("unsubscribe", { subscription_id: r.subscription_id }).catch(() => undefined);
      else this.presenceId = r.subscription_id;
    } catch {
      // A server that carries no presence; the view goes on without it.
    } finally {
      this.presenceAsking = false;
    }
  }

  /**
   * Watch the same stream the view is folding, without taking the hook off whoever
   * owns it — a file pane and a transcript are looking at one subscription. Returns the
   * function that stops watching.
   */
  listen(fn: (e: TroupeEvent) => void): () => void {
    this.listeners.add(fn);
    return () => void this.listeners.delete(fn);
  }

  /**
   * `session.events`: up to `limit` durable events before the seq `before`, oldest first,
   * and whether there are earlier ones. How a transcript opened from a checkpoint pages
   * back; a read that wakes nothing.
   */
  async events(before: number, limit = EARLIER_PAGE): Promise<{ events: DurableEvent[]; more: boolean }> {
    const r = await this.conn.call<{ events?: DurableEvent[]; more?: boolean }>("session.events", { session_id: this.sessionId, before, limit });
    return { events: Array.isArray(r.events) ? r.events : [], more: r.more === true };
  }

  /** Re-subscribe from the cursor. What `resync_required` and a reconnect both want. */
  async resubscribe(level: "detail" | "summary" = "detail"): Promise<SubscribeResult> {
    this.subscriptionId = null;
    return this.subscribe(this.lastSeq, level);
  }

  async unsubscribe(): Promise<void> {
    if (!this.subscriptionId || !this.connection) return;
    this.generation += 1;
    const presence = this.presenceId;
    this.presenceId = null;
    if (presence) await this.conn.call("unsubscribe", { subscription_id: presence }).catch(() => undefined);
    await this.conn.call("unsubscribe", { subscription_id: this.subscriptionId });
    this.subscriptionId = null;
  }

  /**
   * Resolve with the first event matching `pred`, or reject after `timeoutMs`.
   * Registered synchronously, so call it *before* the command that causes the event.
   */
  waitFor(
    pred: (e: TroupeEvent) => boolean,
    timeoutMs = 30_000,
    label = "event",
    /** Stop waiting, without waiting out the timeout. See `prompt`. */
    signal?: AbortSignal,
  ): Promise<TroupeEvent> {
    return new Promise((resolve, reject) => {
      const stop = () => {
        clearTimeout(timer);
        signal?.removeEventListener("abort", onAbort);
      };
      // Only for the two paths that end the wait without `handle` knowing about it.
      // When the predicate matches, `handle` removes the waiter by index — removing it
      // here as well would shift the array underneath it and drop somebody else's.
      const forget = () => {
        const i = this.waiters.indexOf(waiter);
        if (i >= 0) this.waiters.splice(i, 1);
      };
      const timer = setTimeout(() => {
        stop();
        forget();
        reject(new Error(`timed out after ${timeoutMs}ms waiting for ${label} on ${this.sessionId}`));
      }, timeoutMs);
      const onAbort = () => {
        stop();
        forget();
        reject(new Error(`no longer waiting for ${label} on ${this.sessionId}`));
      };
      const waiter = (e: TroupeEvent) => {
        if (!pred(e)) return false;
        stop();
        resolve(e);
        return true;
      };
      if (signal?.aborted) {
        clearTimeout(timer);
        reject(new Error(`no longer waiting for ${label} on ${this.sessionId}`));
        return;
      }
      signal?.addEventListener("abort", onAbort, { once: true });
      this.waiters.push(waiter);
    });
  }

  /** `input.send`. The response is an acknowledgement; effects arrive as events. */
  async send(text: string, commandId: string = this.conn.nextCommandId()): Promise<{ commandId: string }> {
    await this.conn.call("input.send", { command_id: commandId, session_id: this.sessionId, text });
    return { commandId };
  }

  /**
   * `approval.respond`. First response wins; a later one is answered with a resolution.
   * A delegation's answer may carry the agent it goes to instead and the parts of the
   * brief the person edited; a new artifact's publication carries `visibility`, `teams` and
   * `owner`, who reads it and whose it is; either may carry a word back with a denial. Each is a key beside
   * `decision`. A wrong one is refused with why, and the request waits on.
   */
  async respondApproval(callId: string, decision: ApprovalDecision, answer: GateAnswer = {}): Promise<void> {
    await this.conn.call("approval.respond", {
      command_id: this.conn.nextCommandId(),
      session_id: this.sessionId,
      call_id: callId,
      decision,
      ...answer,
    });
  }

  /**
   * `question.answer`, for the agent's `ask_user` and the harness's budget question
   * alike. Options are answered with their labels, joined with a comma when several were
   * chosen; free text is always allowed. Several questions asked at once take a record by
   * id instead, and a required one left out is refused. First complete answer wins.
   */
  async answerQuestion(callId: string, answer: string | Record<string, string>): Promise<void> {
    await this.conn.call("question.answer", {
      command_id: this.conn.nextCommandId(),
      session_id: this.sessionId,
      call_id: callId,
      ...(typeof answer === "string" ? { text: answer } : { text: "", answers: answer }),
    });
  }

  /**
   * `session.proposal.answer`: the owner's no to what the harness proposed (troupe #1208),
   * `later` (not again in this session) or `never` (not for this again). A yes is the
   * plane's (`PlaneClient.acceptProposal`). First answer wins; anybody but the owner is
   * refused.
   */
  async answerProposal(id: string, decision: "later" | "never"): Promise<void> {
    await this.conn.call("session.proposal.answer", {
      command_id: this.conn.nextCommandId(),
      session_id: this.sessionId,
      id,
      decision,
    });
  }

  /** `turn.cancel`. Valid from any state. */
  async cancel(): Promise<void> {
    await this.conn.call("turn.cancel", { command_id: this.conn.nextCommandId(), session_id: this.sessionId });
  }

  /**
   * `profile.switch`: the agent this session, or this branch, runs from its next turn,
   * read from its file now (troupe Decision 841). The conversation stays; the event is
   * `profile_switched`. A name nothing defines is `not_found`, a subagent's is refused.
   */
  async switchProfile(profile: string): Promise<ProfileSwitch> {
    return this.conn.call<ProfileSwitch>("profile.switch", {
      command_id: this.conn.nextCommandId(),
      session_id: this.sessionId,
      profile,
    });
  }

  /**
   * One agent whole as this session would run it (`agents.get` with the session named):
   * on a pod its bundle's, read-only there, saying where it is changed.
   */
  agent(name: string): Promise<AgentDefinition> {
    return this.conn.call<AgentDefinition>("agents.get", { name, session_id: this.sessionId });
  }

  /**
   * Every primary agent this session can pick (`agents.list` with the session named and no
   * path, troupe #594): on this computer the workspace's, read from their files as a switch
   * reads them; on a pod its bundle's, the built-ins and its working copy's. Each row says
   * where it comes from, what it stands in for and whether it may be changed here: the one
   * list a picker reads.
   */
  agents(): Promise<{ agents: AgentRow[]; skipped?: AgentSkippedFile[] }> {
    return this.conn.call("agents.list", { session_id: this.sessionId });
  }

  async editTodo(action: "add" | "cancel" | "complete", params: { id?: string; content?: string }): Promise<void> {
    await this.conn.call("todo.edit", {
      command_id: this.conn.nextCommandId(),
      session_id: this.sessionId,
      action,
      ...params,
    });
  }

  /**
   * `view.call`: a tool call a view asked for, which the person approved where it is shown.
   * It runs as the session's other calls do, under its rules, and is answered here with its
   * text; the model never reads it.
   */
  async viewCall(call: ViewCallAsk): Promise<ViewCallResult> {
    const r = await this.conn.call<{ content?: Array<{ type?: string; text?: string }>; isError?: boolean }>("view.call", {
      command_id: this.conn.nextCommandId(),
      session_id: this.sessionId,
      view: call.view,
      server: call.server,
      tool: call.tool,
      arguments: call.arguments,
    });
    const text = (r.content ?? []).map((c) => c.text ?? "").join("\n");
    return { text, isError: r.isError === true };
  }

  /** `view.open`: where to frame one of this session's views, as the person who asks. */
  openView(id: string): Promise<ViewOpened> {
    return this.conn.call<ViewOpened>("view.open", { id });
  }

  /**
   * `editor.open`: where the plane's artifacts host serves the code editor the Files view
   * frames (troupe #1351). The page holds nothing of anybody's; what it shows comes over the
   * bridge from this client.
   */
  async openEditor(): Promise<string> {
    return (await this.conn.call<{ url: string }>("editor.open", {})).url;
  }

  /** Whether a save from this client is held to what it read (`fs.upload`'s `expected_hash`). */
  get uploadsChecked(): boolean {
    return this.capabilities[UPLOAD_EXPECTED_HASH] === true;
  }

  /** Say who is looking. Costs a seat and nothing else. */
  async setPresence(state: "viewing" | "typing" | "away"): Promise<void> {
    await this.conn.call("presence.set", { session_id: this.sessionId, state });
  }

  /**
   * `commands.list`: every slash command the session offers, built-ins and agents, as
   * the harness lists them — what a palette is drawn from. Wakes nothing.
   */
  commands(): Promise<CommandsList> {
    return this.conn.call<CommandsList>("commands.list", { session_id: this.sessionId });
  }

  /**
   * `config.get` naming the session: what is in force in it, each key and rule with where
   * it came from. A pod answers it over the session's own connection, with its worker
   * profile's settings and rules, the platform's, the session's terms and its repository's.
   * Wakes nothing; a session not running where it is asked is `not_found`.
   */
  config(): Promise<SessionConfig> {
    return this.conn.call<SessionConfig>("config.get", { session_id: this.sessionId });
  }

  /**
   * `context.get`: every layer the session's next prompt is read from, in order — the
   * organisation's, a team's and a worker profile's memory, each with its version, then the
   * person's own instruction file, the repository's files and its brief (troupe #55). A
   * pod answers it with its session's own memory. Wakes nothing.
   */
  context(): Promise<InstructionsContext> {
    return this.conn.call<InstructionsContext>("context.get", { session_id: this.sessionId });
  }

  /**
   * `commands.run`: a command a markdown file defines (`source` `user` or `project`). The
   * harness sends the file's prompt as the session's input, with `args` for `$ARGUMENTS`;
   * the answer is the acknowledgement and the input's own events, carrying `commandId`,
   * are the effect. A workspace's command may ask first (troupe Decision 814): `question`
   * is then the `call_id` of the `question_asked` it asked, with the prompt as its preview.
   */
  async runCommand(name: string, args = "", commandId: string = this.conn.nextCommandId()): Promise<{ commandId: string; question?: string }> {
    const ran = await this.conn.call<{ question?: string | null }>("commands.run", { command_id: commandId, session_id: this.sessionId, name, arguments: args });
    return typeof ran?.question === "string" ? { commandId, question: ran.question } : { commandId };
  }

  /** `session.goal.get`. Read from the log; wakes nothing. */
  getGoal(): Promise<GoalResult> {
    return this.conn.call<GoalResult>("session.goal.get", { session_id: this.sessionId });
  }

  /** `session.goal.set`. Activating, like a profile switch; the effect is `goal_set`. */
  async setGoal(text: string): Promise<void> {
    await this.conn.call("session.goal.set", { command_id: this.conn.nextCommandId(), session_id: this.sessionId, text });
  }

  async clearGoal(): Promise<void> {
    await this.conn.call("session.goal.clear", { command_id: this.conn.nextCommandId(), session_id: this.sessionId });
  }

  /** `session.effort.get`: the session's reasoning effort and temperature; wakes nothing. */
  getEffort(): Promise<SessionEffort> {
    return this.conn.call<SessionEffort>("session.effort.get", { session_id: this.sessionId });
  }

  /**
   * `session.effort.set`, from the next turn: `null` drops a choice and an absent one is
   * left as it is. Activating; the effect is `session_effort_changed`. Refused `conflict`,
   * its `reason` a sentence, where the model or the ceiling will not take it.
   */
  async setEffort(change: { effort?: string | null; temperature?: number | null }): Promise<void> {
    await this.conn.call("session.effort.set", { command_id: this.conn.nextCommandId(), session_id: this.sessionId, ...change });
  }

  /**
   * `session.compact`: compact the conversation now, between turns. Activating; the effect
   * is `compacted` with `reason: "manual"`. Refused `conflict`, its `reason` a sentence,
   * while a turn runs or while there is too little to compact.
   */
  async compact(): Promise<void> {
    await this.conn.call("session.compact", { command_id: this.conn.nextCommandId(), session_id: this.sessionId });
  }

  /**
   * `session.repair`: wake a session whose agent cannot start from its log, past each event
   * its replay cannot read; the `seq` of each one skipped, which the log keeps and says it
   * skipped (`log_repaired`). Offered where a wake failed with `data.repairable`.
   */
  async repair(): Promise<number[]> {
    const woken = await this.conn.call<{ skipped?: number[] }>("session.repair", { command_id: this.conn.nextCommandId(), session_id: this.sessionId });
    return Array.isArray(woken?.skipped) ? woken.skipped : [];
  }

  /** `session.loop.start`: up to `maxIterations` turns towards the goal, or the session's own cap. */
  startLoop(maxIterations?: number): Promise<LoopStarted> {
    const params: Record<string, unknown> = { command_id: this.conn.nextCommandId(), session_id: this.sessionId };
    if (maxIterations !== undefined) params["max_iterations"] = maxIterations;
    return this.conn.call<LoopStarted>("session.loop.start", params);
  }

  async stopLoop(): Promise<void> {
    await this.conn.call("session.loop.stop", { command_id: this.conn.nextCommandId(), session_id: this.sessionId });
  }

  /** `session.loop.get`: the latest loop, read from the log; wakes nothing. */
  async getLoop(): Promise<LoopInfo | null> {
    return (await this.conn.call<{ loop: LoopInfo | null }>("session.loop.get", { session_id: this.sessionId })).loop;
  }

  /** `fs.list`, resolved through the session's mounts. `path` defaults to the root. */
  fsList(path = "."): Promise<FsListing> {
    return this.conn.call<FsListing>("fs.list", { session_id: this.sessionId, path });
  }

  async fsRead(path: string): Promise<FsFile> {
    const file = await this.conn.call<FsFile>("fs.read", { session_id: this.sessionId, path });
    if (typeof file.hash === "string") this.readHashes.set(fileKey(file.path), file.hash);
    return file;
  }

  /**
   * `fs.upload`: a file into the session's workspace, at `session:/<name>` as the terminal
   * client's `/upload` puts it: the checkout of a session on a daemon, the session's own
   * directory on a pod. `body` is its text as `content`, or the base64 of its bytes as
   * `bytes`, which only a server naming `UPLOAD_BYTES` reads. Needs `control`. Where the
   * server names `UPLOAD_EXPECTED_HASH`, it carries the hash of what this view last read or
   * wrote of the file, so one over somebody else's change since is refused with `conflict`
   * (`isConflict`). `over` is the hash a person chose to write over after such a refusal,
   * having seen what the file holds at it (`null` where it was gone); it stands in for the
   * one read.
   */
  async fsUpload(path: string, body: UploadBody, opts: { over?: string | null } = {}): Promise<FsUploaded> {
    const params: Record<string, unknown> = { command_id: this.conn.nextCommandId(), session_id: this.sessionId, path, ...body };
    const known = !this.uploadsChecked ? undefined : opts.over !== undefined ? opts.over : this.readHashes.get(fileKey(path));
    if (typeof known === "string") params["expected_hash"] = known;
    const written = await this.conn.call<FsUploaded>("fs.upload", params);
    if (typeof written.hash === "string") this.readHashes.set(fileKey(written.path), written.hash);
    return written;
  }

  /**
   * `fs.upload` with `artifact`: the server puts one of the person's artifacts into the
   * workspace under `folder` (`session:/` where none is given), fetching its files from the
   * plane itself, so they never pass through this client. Only where the server named
   * `UPLOAD_ARTIFACT` at `initialize`.
   */
  fsUploadArtifact(artifact: string, opts: { version?: number; file?: string; folder?: string } = {}): Promise<ArtifactAttached> {
    return this.conn.call<ArtifactAttached>("fs.upload", {
      command_id: this.conn.nextCommandId(),
      session_id: this.sessionId,
      artifact,
      ...(opts.version === undefined ? {} : { version: opts.version }),
      ...(opts.file === undefined ? {} : { file: opts.file }),
      ...(opts.folder === undefined ? {} : { path: opts.folder }),
    });
  }

  /** What the server this view speaks to said it can do at `initialize`; nothing while unbound. */
  get capabilities(): Record<string, unknown> {
    return (this.connection?.hello.capabilities ?? {}) as Record<string, unknown>;
  }

  /** The largest message the server takes, as it said at `initialize`; undefined where it said none. */
  get maxMessageBytes(): number | undefined {
    const max = this.connection?.hello.limits?.max_message_bytes;
    return typeof max === "number" && max > 0 ? max : undefined;
  }

  /**
   * `scratch.list`: the documents the session's agents put in its scratchpad with `show`
   * (issue #472), each at its latest version, in the order each name was first written.
   * The events say the same as they arrive (`scratch_updated`, folded into
   * `TranscriptState.scratch`); this is for a reader that has not folded them.
   */
  async scratchList(): Promise<ScratchDocument[]> {
    return (await this.conn.call<ScratchList>("scratch.list", { session_id: this.sessionId })).documents;
  }

  /** One scratchpad document's text, read as any file is: `fs.read` on its `scratch:/` path. */
  scratchRead(doc: Pick<ScratchDocument, "path">): Promise<FsFile> {
    return this.fsRead(doc.path);
  }

  /**
   * `blob.get`. `range` is inclusive and optional; the answer is the bytes in it, stopping
   * at the blob's end, and `size` is the whole blob's, so a caller reading a large blob
   * counts the bytes it decoded and asks for the next range until it has `size`.
   */
  blobGet(blob: string, range?: [number, number]): Promise<BlobResponse> {
    const params: Record<string, unknown> = { session_id: this.sessionId, blob };
    if (range) params["range"] = range;
    return this.conn.call<BlobResponse>("blob.get", params);
  }

  /** The bytes of a blob, following the server's caps until it is whole. */
  async blobBytes(blob: string, limit = 4 * 1024 * 1024): Promise<Uint8Array> {
    const chunks: Uint8Array[] = [];
    let at = 0;
    let size = Infinity;
    while (at < Math.min(size, limit)) {
      const end = Math.min(at + 262_143, limit - 1);
      const r = await this.blobGet(blob, [at, end]);
      size = r.size;
      const bytes = decodeBase64(r.data);
      if (bytes.length === 0) break;
      chunks.push(bytes);
      at = (r.range?.[1] ?? at + bytes.length - 1) + 1;
    }
    const total = chunks.reduce((n, c) => n + c.length, 0);
    const out = new Uint8Array(total);
    let o = 0;
    for (const c of chunks) {
      out.set(c, o);
      o += c.length;
    }
    return out;
  }

  /** A blob as text, which is what a tool result that grew past 16 KiB always is. */
  async blobText(blob: string, limit?: number): Promise<string> {
    return new TextDecoder().decode(await this.blobBytes(blob, limit));
  }

  /**
   * Send a prompt and wait for the turn to end. Returns timings for each milestone.
   *
   * A turn ends in one of two ways. Durably: `agent_done`, `cancelled`,
   * `budget_exhausted` or `llm_error`, or `input_after_done` when there was none, the
   * agent having stopped and the input dropped. Or quietly: a text-only answer leaves the agent
   * `idle` with no durable marker, announced only by an ephemeral `agent_state` — which
   * may be dropped under load, so after an `llm_response` that ends the turn we also
   * poll `session.get` until its status is no longer busy.
   */
  async prompt(text: string, timeoutMs = 60_000): Promise<TurnResult> {
    const commandId = this.conn.nextCommandId();
    // Every waiter below is torn down when the turn ends. Without this, a turn that
    // produced no `llm_delta` — a dropped ephemeral, a tool-only turn, or a model that
    // simply answered fast — would hold this method open for that waiter's own timeout
    // long after the turn was over. The bench calls `prompt`, so the cost lands there.
    const giveUp = new AbortController();
    const t0 = performance.now();
    const marks: TurnResult["marks"] = {};
    let responseText = "";
    let acceptedSeen = false;
    let endTurnSeen = false;

    const accepted = this.waitFor(
      (e) => isDurable(e) && e.type === "input_accepted" && e.data["command_id"] === commandId,
      timeoutMs,
      "input_accepted",
      giveUp.signal,
    ).then(() => {
      acceptedSeen = true;
      marks.accepted = performance.now() - t0;
    });

    const deltaSeen = this.waitFor((e) => !isDurable(e) && e.type === "llm_delta", timeoutMs, "llm_delta", giveUp.signal)
      .then(() => {
        marks.firstDelta = performance.now() - t0;
      })
      .catch(() => undefined); // deltas are best-effort by contract

    const responded = this.waitFor((e) => isDurable(e) && e.type === "llm_response", timeoutMs, "llm_response", giveUp.signal)
      .then((e) => {
        marks.response = performance.now() - t0;
        const data = (e as DurableEvent).data;
        const msg = data["message"] as { content?: Array<{ type?: string; text?: string }> } | undefined;
        for (const block of msg?.content ?? []) if (typeof block.text === "string") responseText += block.text;
        if (data["stop_reason"] === "end_turn") endTurnSeen = true;
      })
      .catch(() => undefined);

    const isRoot = (e: TroupeEvent) => e.agent.length === 1;
    const terminal = this.waitFor(
      (e) =>
        (isDurable(e) && ["agent_done", "cancelled", "budget_exhausted", "llm_error", "input_after_done"].includes(e.type) && isRoot(e)) ||
        (!isDurable(e) && e.type === "agent_state" && isRoot(e) && acceptedSeen && ["idle", "done"].includes(String(e.data["state"]))),
      timeoutMs,
      "end of turn",
      giveUp.signal,
    );

    await this.send(text, commandId);
    marks.acked = performance.now() - t0;

    // The fallback: once the model has answered with end_turn, ask the server whether
    // the agent is still busy. Cheap, and immune to a dropped ephemeral.
    let wakePoller: (() => void) | null = null;
    const endTurn = new Promise<void>((r) => {
      wakePoller = r;
    });
    void responded.then(() => {
      if (endTurnSeen) wakePoller?.();
    });
    const polled = (async (): Promise<TroupeEvent> => {
      await endTurn;
      const deadline = t0 + timeoutMs;
      // Give the live `agent_state` a moment to arrive, then ask; a `session.get` round
      // trip is cheap, so this costs a few milliseconds when the ephemeral was dropped.
      let waitMs = 5;
      // `giveUp` stops this too. When the turn ends durably, `terminal` wins the race
      // and this loop is left running over a connection nobody is waiting on any more:
      // its next `session.get` rejects when that socket eventually closes, into a
      // promise with no handler, which Node reports as an uncaught error in whatever
      // happens to be running at the time.
      while (performance.now() < deadline && !giveUp.signal.aborted) {
        await new Promise((r) => setTimeout(r, waitMs));
        waitMs = Math.min(waitMs * 2, 100);
        if (giveUp.signal.aborted) break;
        let s: { status?: string; state?: string };
        try {
          s = await this.conn.call<{ status?: string; state?: string }>("session.get", { session_id: this.sessionId });
        } catch {
          break; // the socket went, or the session did; `terminal` owns the outcome
        }
        if (s.status && !["thinking", "acting", "compacting", "busy"].includes(s.status)) {
          return { ephemeral: true, type: "agent_state", agent: ["root"], data: { state: s.status, polled: true } };
        }
      }
      return new Promise<never>(() => undefined); // let `terminal` own the timeout
    })();

    const end = await Promise.race([terminal, polled]);
    marks.done = performance.now() - t0;
    // Handlers attached before the abort, or the rejections it causes are unhandled for
    // a tick and Node reports them as an uncaught error.
    const settled = Promise.allSettled([accepted, deltaSeen, responded]);
    giveUp.abort();
    await settled;

    const endType = isDurable(end) ? end.type : `agent_state:${String(end.data["state"])}`;
    return { commandId, endType, reason: String(end.data["reason"] ?? end.data["done_reason"] ?? ""), text: responseText, marks };
  }
}

/** Whether a turn result means the agent finished its turn normally. */
export function turnCompleted(t: TurnResult): boolean {
  return t.endType === "agent_done" || t.endType.startsWith("agent_state:");
}

export interface TurnResult {
  commandId: string;
  endType: string;
  reason: string;
  text: string;
  /** Milliseconds from just before `input.send` was written. */
  marks: { acked?: number; accepted?: number; firstDelta?: number; response?: number; done?: number };
}

/**
 * Create a session *on the connection's own server* (a local daemon, or a worker
 * reached with an admin-scope token). Against a plane-fronted deployment prefer
 * `PlaneClient.createSession`, which places the session and returns the endpoint.
 */
export async function createLocalSession(
  conn: TroupeConnection,
  params: { workspace: string; profile?: string; prompt?: string; worktree?: "auto" | "never" | "always"; config?: Record<string, unknown> },
): Promise<SessionCreateResult> {
  return conn.call<SessionCreateResult>("session.create", { command_id: conn.nextCommandId(), ...params });
}

/** Base64 without assuming `atob` or `Buffer` is the one that exists. */
function decodeBase64(data: string): Uint8Array {
  const g = globalThis as { atob?: (s: string) => string; Buffer?: { from(s: string, enc: string): Uint8Array } };
  if (g.atob) {
    const bin = g.atob(data);
    const out = new Uint8Array(bin.length);
    for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
    return out;
  }
  if (g.Buffer) return new Uint8Array(g.Buffer.from(data, "base64"));
  throw new Error("no base64 decoder available");
}
