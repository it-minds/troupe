// A fake worker pod: the protocol as a session speaks it, over a real WebSocket.
//
// It is not a simulation of the agent — it is a simulation of the *server*, which is
// what a client is written against. It keeps a hash-chained log, replays from a cursor
// with no gap and no duplicate, enforces the token's expiry, warns before it, refreshes
// on the open socket, stores blobs for anything past 16 KiB, and resolves an approval
// exactly once no matter how many clients answer it.
//
// The "agent" is a script chosen by the prompt's prefix, so a test can ask for the
// behaviour it needs — an approval, a large tool result, a silent turn — without any
// model anywhere.

import { createHash } from "node:crypto";
import { createServer, type Server } from "node:http";
import type { AddressInfo } from "node:net";
import { WebSocketServer, type WebSocket } from "ws";
import { FakeAgents } from "./agents.js";
import { COMMANDS, expandDefined } from "./commands.js";
import { EFFORT_MODEL, effortView, setFakeEffort, type FakeEffortModel } from "./effort.js";
import { COMPACT_SUMMARY, SessionLog, type LoggedEvent } from "./log.js";
import { FakeScratch } from "./scratch.js";

export const BLOB_THRESHOLD = 16 * 1024;

export interface PodToken {
  sub: string;
  name?: string;
  session_id?: string;
  role: "owner" | "collaborator" | "viewer";
  scopes: string[];
  aud: string;
  /** Unix seconds. */
  exp: number;
  /**
   * A laptop's session through the plane's relay (troupe #58), which the fake plays with
   * this worker: its `initialize` says `relayed`, and `relayed_allow_session` as a daemon
   * since troupe #932 does.
   */
  relayed?: boolean;
}

export function encodeToken(t: PodToken): string {
  return Buffer.from(JSON.stringify(t)).toString("base64url");
}

function decodeToken(s: string): PodToken | null {
  try {
    return JSON.parse(Buffer.from(s, "base64url").toString()) as PodToken;
  } catch {
    return null;
  }
}

interface Session {
  id: string;
  log: SessionLog;
  workspace: string;
  profile: string;
  agent: string;
  status: string;
  /** call_id → whether it has been answered, and by whom. First answer wins. */
  approvals: Map<string, { tool: string; args: unknown; resolvedBy: string | null; decision: string | null }>;
  blobs: Map<string, Buffer>;
  files: Map<string, string>;
  /** When each file last changed, ISO 8601 in UTC, as `fs.list` says it. */
  modified: Map<string, string>;
  /** What the session's `show` calls wrote (issue #472). */
  scratch: FakeScratch;
  pendingApprovalCount: number;
  costMicros: number;
  /** The `ask_user` calls waiting for an answer. */
  questions: Set<string>;
  /** How many proposals the harness made in it (troupe #1208). */
  proposals: number;
  /** Why the laptop this session stands in for is away, while it is (troupe #932). */
  paused?: string;
  /** How the root ended, once a `spend:` turn ran its budget out: input is dropped after it. */
  done?: string;
}

interface Client {
  ws: WebSocket;
  token: PodToken;
  /** subscription_id → what it is on and how much of it to send. */
  subs: Map<string, { sessionId: string; level: "detail" | "summary"; off: () => void }>;
  expiryTimers: NodeJS.Timeout[];
  /** Consent challenges issued to this socket: nonce → the tool names it covers, sorted. */
  challenges: Map<string, string>;
  /** Requests this pod sent the client (`tool.invoke`), waiting on its answer. */
  waiting: Map<string, { resolve: (v: unknown) => void; reject: (e: Error) => void }>;
}

/** A tool a client registered with a session (PROTOCOL.md §8), and the socket that serves it. */
export interface RegisteredTool {
  sessionId: string;
  name: string;
  description: string;
  schema: unknown;
  client: Client;
}

/**
 * `sendAuthExpiring` is what the fifth done item turns off: with the warning suppressed
 * the client never gets to refresh, the token runs out, the socket closes, and the view
 * has to come back from its own cursor.
 */
export interface WorkerOptions {
  workerId?: string;
  sendAuthExpiring?: boolean;
  /** How long before `exp` the warning goes out, in milliseconds. */
  expiringLeadMs?: number;
  /** Milliseconds between streamed deltas. */
  deltaDelayMs?: number;
}

export class FakeWorker {
  /** The model a session's effort is asked of: its ceiling and what it takes. */
  effortModel: FakeEffortModel = { ...EFFORT_MODEL };
  readonly sessions = new Map<string, Session>();
  /** The parts of a question asked as several, by call id: what a required answer is checked against. */
  private readonly batches = new Map<string, Array<{ id: string; required: boolean }>>();
  readonly server: Server;
  readonly wss: WebSocketServer;
  readonly workerId: string;
  /** Every method call the worker has answered, for the "never on load" assertions. */
  readonly calls: Array<{ method: string; params: Record<string, unknown> }> = [];
  /** Every frame a client sent, as it arrived: what a pod holds of anything a client said. */
  readonly frames: string[] = [];
  /** Client-hosted tools by session and prefixed name, as `tools.register` left them. */
  readonly tools = new Map<string, RegisteredTool>();
  /** The worker profile, when it forbids a person's own tools on its pods (troupe Decision 862). */
  personalToolsForbiddenBy: string | null = null;
  /** Methods a test has this pod refuse, and the error it answers each with: what a laptop's rule or a relay says no with. */
  readonly refusing = new Map<string, { code: number; message: string; data?: unknown }>();
  /**
   * A tool's views, by id, as `view.open` answers them (troupe #1350); a `view.call` runs the
   * stub's `greet` and is written as the gateway writes it.
   */
  readonly views = new Map<string, Record<string, unknown>>();
  /** The agents a session here could run: the built-ins, and a bundle's a test adds (troupe Decision 841). */
  readonly agents = new FakeAgents("/home/troupe/.config/troupe", true);
  /** Whether a relayed connection is told the laptop takes `allow_session` from there; false is a daemon from before troupe #932. */
  relayedAllowSession = true;
  /** The window `context_status` says after each call (troupe #920); null for a model whose window is not known. */
  contextWindow: number | null = 200_000;
  /**
   * Where `fs.upload` with `artifact` fetches an artifact's files from, as a pod asks the
   * plane over its control link for the person who asked (troupe #920): the fake plane sets
   * it; null answers `unavailable`, as a pod with no link does.
   */
  artifactSource: ((subject: string, id: string, version?: number) => { id: string; title: string; version: number; files: Array<{ path: string; text: string }> } | null) | null = null;

  private readonly clients = new Set<Client>();
  private readonly opts: Required<WorkerOptions>;
  private port = 0;
  private subCounter = 0;

  private constructor(opts: WorkerOptions) {
    this.opts = {
      workerId: opts.workerId ?? "w-0",
      sendAuthExpiring: opts.sendAuthExpiring ?? true,
      expiringLeadMs: opts.expiringLeadMs ?? 120_000,
      deltaDelayMs: opts.deltaDelayMs ?? 1,
    };
    this.workerId = this.opts.workerId;
    this.server = createServer();
    this.wss = new WebSocketServer({ server: this.server, path: "/v1/socket" });
    this.wss.on("connection", (ws) => this.onConnection(ws));
  }

  static async start(opts: WorkerOptions = {}): Promise<FakeWorker> {
    const w = new FakeWorker(opts);
    await new Promise<void>((r) => w.server.listen(0, "127.0.0.1", r));
    w.port = (w.server.address() as AddressInfo).port;
    return w;
  }

  get endpoint(): string {
    return `ws://127.0.0.1:${this.port}/v1/socket`;
  }

  async stop(): Promise<void> {
    for (const c of this.clients) {
      for (const t of c.expiryTimers) clearTimeout(t);
      c.ws.terminate();
    }
    await new Promise<void>((r) => this.wss.close(() => r()));
    // Ends what a page left open, a request its unmount cut off, which a close waits for.
    const closed = new Promise<void>((r) => this.server.close(() => r()));
    this.server.closeAllConnections();
    await closed;
  }

  /** How many sockets are attached right now. */
  get connectionCount(): number {
    return this.clients.size;
  }

  /**
   * A session placed here, as `session.activate` places one: `agent` is the one the plane
   * sends (it resolves the profile's default itself), and `prompt`, on a first activation
   * only, is the session's first turn, said by `owner` and answered like any other.
   */
  createSession(id: string, params: { workspace?: string; profile?: string; agent?: string; title?: string; prompt?: string; owner?: string; ownerName?: string } = {}): Session {
    const session: Session = {
      id,
      log: new SessionLog(),
      workspace: params.workspace ?? "/workspace",
      profile: params.profile ?? "dev",
      agent: params.agent ?? "build",
      status: "idle",
      approvals: new Map(),
      blobs: new Map(),
      files: new Map([
        ["README.md", "# a workspace\n"],
        ["lib/a.ex", "defmodule A do\nend\n"],
      ]),
      modified: new Map([
        ["README.md", new Date(Date.now() - 3 * 3600_000).toISOString()],
        ["lib/a.ex", new Date(Date.now() - 2 * 86_400_000).toISOString()],
      ]),
      scratch: new FakeScratch(),
      pendingApprovalCount: 0,
      costMicros: 0,
      questions: new Set(),
      proposals: 0,
    };
    this.sessions.set(id, session);
    // `profile` here is the agent the root runs, as a pod writes it (`Troupe.Session`
    // takes the plane's `agent`, or the default); the plane's profile is the pod's.
    session.log.append("session_created", {
      workspace: session.workspace,
      profile: session.agent,
      visibility: "team",
      bundle_version: "3",
      kind: "team",
      origin: { kind: "user" },
    });
    session.log.append("agent_started", { profile: session.profile, mode: session.agent, bundle_version: "3" });
    const prompt = params.prompt?.trim();
    if (prompt) void this.turn(session, prompt, `c-first-${id}`, { sub: params.owner ?? "user", ...(params.ownerName ? { name: params.ownerName } : {}) });
    return session;
  }

  // -- the socket -------------------------------------------------------------

  private onConnection(ws: WebSocket): void {
    let client: Client | null = null;

    ws.on("message", (raw) => {
      this.frames.push(String(raw));
      let msg: { id?: number | string; method?: string; params?: Record<string, unknown>; result?: unknown; error?: { message?: string; data?: unknown } };
      try {
        msg = JSON.parse(String(raw));
      } catch {
        return;
      }
      // An answer to something this pod asked the client: `tool.invoke`.
      if (!msg.method && client && msg.id !== undefined) {
        const waiter = client.waiting.get(String(msg.id));
        client.waiting.delete(String(msg.id));
        if (msg.error) waiter?.reject(new Error(`${msg.error.message ?? "error"} ${JSON.stringify(msg.error.data ?? {})}`));
        else waiter?.resolve(msg.result);
        return;
      }
      if (!msg.method) return;
      const params = msg.params ?? {};
      this.calls.push({ method: msg.method, params });
      const refusal = this.refusing.get(msg.method);
      if (refusal && client) return reply(ws, msg.id, null, refusal);

      if (msg.method === "initialize") {
        const auth = params["auth"] as { token?: string } | undefined;
        const token = auth?.token ? decodeToken(auth.token) : null;
        if (!token) return reply(ws, msg.id, null, { code: -32003, message: "unauthenticated" });
        if (token.aud !== this.workerId) {
          return reply(ws, msg.id, null, { code: -32003, message: "unauthenticated", data: { reason: "wrong_audience" } });
        }
        if (token.exp * 1000 <= Date.now()) {
          return reply(ws, msg.id, null, { code: -32003, message: "unauthenticated", data: { reason: "expired" } });
        }
        client = { ws, token, subs: new Map(), expiryTimers: [], challenges: new Map(), waiting: new Map() };
        this.clients.add(client);
        this.armExpiry(client);
        return reply(ws, msg.id, {
          protocol_version: "1",
          server_info: { name: "fake-worker", version: "0.0.1", instance_id: this.workerId },
          // A pod fetches an artifact into a session from the plane, and writes no lasting
          // rule from an approval: its rules are its worker profile's (troupe #920). Standing
          // in for a laptop through the relay, it says what a laptop's daemon says there
          // (troupe #932), which reaches no file of the laptop's.
          capabilities: token.relayed
            ? { blobs: true, tools: true, remote: true, relayed: true, relayed_allow_session: this.relayedAllowSession, checkpoints: true }
            : { blobs: true, tools: true, fs_upload_artifact: true, checkpoints: true, fs_upload_expected_hash: true, fs_upload_bytes: true },
          principal: { subject: token.sub, display_name: token.name, kind: "user" },
          scopes: token.scopes,
          limits: { max_message_bytes: 1_048_576 },
          auth: { expires_at: token.exp },
        });
      }

      if (!client) return reply(ws, msg.id, null, { code: -32001, message: "not_initialized" });
      if (client.token.exp * 1000 <= Date.now()) {
        reply(ws, msg.id, null, { code: -32003, message: "unauthenticated", data: { reason: "expired" } });
        ws.close(4401, "expired");
        return;
      }
      void this.command(client, msg.id, msg.method, params);
    });

    ws.on("close", () => {
      if (!client) return;
      for (const t of client.expiryTimers) clearTimeout(t);
      for (const s of client.subs.values()) s.off();
      // A registrant that disconnects takes its tools with it, and the session says whose
      // they were, as the gateway logs it.
      const gone = new Map<string, string[]>();
      for (const [key, tool] of this.tools) {
        if (tool.client !== client) continue;
        this.tools.delete(key);
        gone.set(tool.sessionId, [...(gone.get(tool.sessionId) ?? []), tool.name]);
      }
      for (const [sessionId, tools] of gone) {
        this.sessions.get(sessionId)?.log.append(
          "tools_unregistered",
          { tools: tools.sort(), connection: "a socket", reason: "disconnected", actor: client.token.sub },
          { kind: "user", subject: client.token.sub },
        );
      }
      for (const w of client.waiting.values()) w.reject(new Error("the client left"));
      this.clients.delete(client);
    });
  }

  /**
   * The laptop this session stands in for went, as the plane says it on a relayed view
   * (troupe #932): every subscriber is sent `offer_paused`, and what is sent meanwhile is
   * refused in the plane's words.
   */
  pauseRelay(sessionId: string, reason: "stopped" | "offline" = "offline"): void {
    const session = this.sessions.get(sessionId);
    if (!session) throw new Error(`no session ${sessionId}`);
    session.paused = reason;
    this.ephemeral(session, "offer_paused", { reason, since: new Date().toISOString() }, []);
  }

  /**
   * The laptop is back: every subscriber is sent `offer_resumed`, then `relay.closed` and
   * the socket closes, as the plane ends a paused view for its client to open again.
   */
  resumeRelay(sessionId: string): void {
    const session = this.sessions.get(sessionId);
    if (!session) throw new Error(`no session ${sessionId}`);
    delete session.paused;
    this.ephemeral(session, "offer_resumed", {}, []);
    for (const client of this.clients) {
      if (![...client.subs.values()].some((s) => s.sessionId === sessionId)) continue;
      notify(client.ws, "relay.closed", { reason: "the laptop is back" });
      client.ws.close(1000, "the laptop is back");
    }
  }

  /**
   * The agent calls a client-hosted tool: a `tool.invoke` to the socket that registered
   * it, answered with whatever the client answers. Rejects when nobody hosts it.
   */
  invokeTool(sessionId: string, name: string, args: Record<string, unknown>, callId = `call-${Math.random().toString(36).slice(2)}`): Promise<unknown> {
    const tool = this.tools.get(`${sessionId}/${name}`);
    if (!tool) return Promise.reject(new Error(`nobody hosts ${name} in ${sessionId}`));
    const id = `srv-${++this.subCounter}`;
    return new Promise((resolve, reject) => {
      tool.client.waiting.set(id, { resolve, reject });
      tool.client.ws.send(JSON.stringify({ jsonrpc: "2.0", id, method: "tool.invoke", params: { call_id: callId, name, arguments: args } }));
    });
  }

  /** Warn before `exp`, and close on it. Both are what a real pod does. */
  private armExpiry(client: Client): void {
    for (const t of client.expiryTimers) clearTimeout(t);
    client.expiryTimers = [];
    const msLeft = client.token.exp * 1000 - Date.now();
    if (this.opts.sendAuthExpiring) {
      const warnIn = Math.max(0, msLeft - this.opts.expiringLeadMs);
      client.expiryTimers.push(
        setTimeout(() => notify(client.ws, "auth.expiring", { expires_at: client.token.exp }), warnIn),
      );
    }
    client.expiryTimers.push(
      setTimeout(() => {
        // Nothing is streamed on a token that has run out.
        if (client.ws.readyState === client.ws.OPEN) client.ws.close(4401, "expired");
      }, Math.max(0, msLeft)),
    );
  }

  private async command(client: Client, id: unknown, method: string, params: Record<string, unknown>): Promise<void> {
    const ws = client.ws;
    const sessionId = String(params["session_id"] ?? "");
    const session = this.sessions.get(sessionId);

    // A laptop that is away takes nothing, as the plane refuses for it.
    if (session?.paused && method !== "auth.refresh") {
      return reply(ws, id, null, { code: -32010, message: "unavailable", data: { paused: session.paused, reason: "The laptop is away: nothing sent now reaches it. Send it again once the laptop is back." } });
    }

    switch (method) {
      case "auth.refresh": {
        const auth = params["auth"] as { token?: string } | undefined;
        const token = auth?.token ? decodeToken(auth.token) : null;
        if (!token || token.aud !== this.workerId) {
          return reply(ws, id, null, { code: -32003, message: "unauthenticated", data: { reason: "wrong_audience" } });
        }
        client.token = token;
        this.armExpiry(client);
        return reply(ws, id, {
          principal: { subject: token.sub, kind: "user" },
          scopes: token.scopes,
          auth: { expires_at: token.exp },
        });
      }

      case "subscribe": {
        const topic = String(params["topic"] ?? "");
        const target = topic.startsWith("session:") ? this.sessions.get(topic.slice("session:".length)) : undefined;
        if (!target) return reply(ws, id, null, { code: -32005, message: "not_found" });
        const level = (params["level"] as "detail" | "summary") ?? "detail";
        const subId = `sub-${++this.subCounter}`;
        // `from: "checkpoint"`: the latest checkpoint, and the replay after its `through`.
        const start = params["from"] === undefined ? null : target.log.start(params);
        if (start && "refused" in start) return reply(ws, id, null, { code: -32602, message: "invalid_params", data: { reason: start.refused } });
        const from = start ? start.from : typeof params["from_seq"] === "number" ? (params["from_seq"] as number) : target.log.headSeq;

        // Replay first, then live, with the boundary closed: events appended while the
        // replay is being written are queued and flushed after it, so the client sees
        // exactly one event per seq.
        let replaying = true;
        const queued: LoggedEvent[] = [];
        const off = target.log.listen((e) => {
          if (replaying) queued.push(e);
          else this.deliver(client, subId, target.id, level, e);
        });
        client.subs.set(subId, { sessionId: target.id, level, off });
        reply(ws, id, { subscription_id: subId, head_seq: target.log.headSeq, ...(start ? { checkpoint: start.checkpoint, from_seq: start.from } : {}) });
        for (const e of target.log.from(from)) this.deliver(client, subId, target.id, level, e);
        replaying = false;
        for (const e of queued) if (e.seq > from) this.deliver(client, subId, target.id, level, e);
        return;
      }

      // A page of history before `before`, oldest first (the `checkpoints` capability).
      case "session.events": {
        const target = this.sessions.get(String(params["session_id"] ?? ""));
        if (!target) return reply(ws, id, null, { code: -32005, message: "not_found" });
        const before = params["before"];
        const limit = params["limit"] ?? 500;
        if (typeof before !== "number" || before < 1 || typeof limit !== "number" || limit < 1 || limit > 500) {
          return reply(ws, id, null, { code: -32602, message: "invalid_params" });
        }
        return reply(ws, id, target.log.page(before, limit));
      }

      case "unsubscribe": {
        const subId = String(params["subscription_id"] ?? "");
        client.subs.get(subId)?.off();
        client.subs.delete(subId);
        return reply(ws, id, { unsubscribed: subId });
      }

      case "session.get": {
        if (!session) return reply(ws, id, null, { code: -32005, message: "not_found" });
        return reply(ws, id, {
          id: session.id,
          workspace: session.workspace,
          profile: session.profile,
          state: "active",
          status: session.status,
          head_seq: session.log.headSeq,
          pending_approvals: session.pendingApprovalCount,
          cost_micros: session.costMicros,
        });
      }

      case "input.send": {
        // What a pod says about a session it does not hold, as the gateway spells it.
        if (!session) return reply(ws, id, null, { code: -32005, message: "not_found", data: { kind: "session", id: sessionId } });
        if (!client.token.scopes.includes("control")) {
          return reply(ws, id, null, { code: -32004, message: "forbidden", data: { required_scope: "control" } });
        }
        reply(ws, id, { accepted: true });
        await this.turn(session, String(params["text"] ?? ""), String(params["command_id"] ?? ""), client.token);
        return;
      }

      case "approval.respond": {
        if (!session) return reply(ws, id, null, { code: -32005, message: "not_found" });
        const callId = String(params["call_id"] ?? "");
        const approval = session.approvals.get(callId);
        if (!approval) return reply(ws, id, null, { code: -32005, message: "not_found" });
        if (params["decision"] === "allow_always") {
          return reply(ws, id, null, {
            code: -32004,
            message: "forbidden",
            data: { field: "decision", reason: "rules on the platform are the worker profile's, which an administrator sets; allow it once or for this session" },
          });
        }
        if (approval.resolvedBy) {
          // First response wins. The later one is told who resolved it and changes
          // nothing — no second decision, and no second continuation of the turn.
          session.log.append("approval_resolved", { call_id: callId, resolved_by: approval.resolvedBy });
          return reply(ws, id, { resolved_by: approval.resolvedBy });
        }
        approval.resolvedBy = client.token.sub;
        approval.decision = String(params["decision"] ?? "deny");
        session.pendingApprovalCount = Math.max(0, session.pendingApprovalCount - 1);
        session.log.append(
          "approval_decided",
          { call_id: callId, tool: approval.tool, decision: approval.decision, actor: client.token.sub },
          actorOf(client.token),
        );
        reply(ws, id, { decision: approval.decision });
        await this.afterApproval(session, callId, approval.decision, approval.tool, approval.args);
        return;
      }

      // The agent's `ask_user`, answered: first answer wins, and the turn goes on with it.
      case "question.answer": {
        if (!session) return reply(ws, id, null, { code: -32005, message: "not_found" });
        if (!client.token.scopes.includes("control")) {
          return reply(ws, id, null, { code: -32004, message: "forbidden", data: { required_scope: "control" } });
        }
        const callId = String(params["call_id"] ?? "");
        if (!session.questions.has(callId)) return reply(ws, id, null, { code: -32005, message: "not_found" });
        const answers = params["answers"] as Record<string, string> | undefined;
        const missing = answers ? (this.batches.get(callId) ?? []).filter((q) => q.required && !answers[q.id]?.trim()).map((q) => q.id) : [];
        if (missing.length > 0) {
          return reply(ws, id, null, { code: -32602, message: "invalid_params", data: { reason: `these still need an answer: ${missing.join(", ")}` } });
        }
        session.questions.delete(callId);
        const answer = answers ? Object.entries(answers).map(([key, value]) => `${key}: ${value}`).join("\n") : String(params["text"] ?? "");
        session.log.append("question_answered", { call_id: callId, text: answer, ...(answers ? { answers } : {}) }, actorOf(client.token));
        reply(ws, id, { accepted: true });
        this.respond(session, `You answered: ${answer}`);
        this.setStatus(session, "idle");
        return;
      }

      // The owner's no to what the harness proposed (troupe #1208): later or never, once.
      case "session.proposal.answer": {
        if (!session) return reply(ws, id, null, { code: -32005, message: "not_found" });
        if (!client.token.scopes.includes("control")) return reply(ws, id, null, { code: -32004, message: "forbidden", data: { required_scope: "control" } });
        if (client.token.role !== "owner") return reply(ws, id, null, { code: -32004, message: "forbidden", data: { required_scope: "admin", reason: "only the session's owner answers what the harness proposes" } });
        const proposal = String(params["id"] ?? "");
        const decision = params["decision"];
        if (decision !== "later" && decision !== "never") return reply(ws, id, null, { code: -32602, message: "invalid_params", data: { reason: decision === "accepted" ? "a yes is the plane's: session.proposal.accept makes what it drafted" : "the answer is later or never" } });
        const answered = session.log.events.find((e) => e.type === "proposal_answered" && e.data["id"] === proposal);
        if (answered) return reply(ws, id, null, { code: -32602, message: "invalid_params", data: { reason: `the proposal ${proposal} was already answered: ${String(answered.data["decision"])}` } });
        if (!session.log.events.some((e) => e.type === "proposal_made" && e.data["id"] === proposal)) {
          return reply(ws, id, null, { code: -32602, message: "invalid_params", data: { reason: `there is no proposal ${proposal} in this session` } });
        }
        session.log.append("proposal_answered", { id: proposal, decision }, actorOf(client.token));
        return reply(ws, id, { accepted: true, id: proposal, decision });
      }

      case "session.effort.get":
        if (!session) return reply(ws, id, null, { code: -32005, message: "not_found" });
        return reply(ws, id, effortView(session, this.effortModel));

      case "session.effort.set": {
        if (!session) return reply(ws, id, null, { code: -32005, message: "not_found" });
        const refused = setFakeEffort(session, params, this.effortModel, client.token.sub);
        return refused ? reply(ws, id, null, refused) : reply(ws, id, { accepted: true });
      }

      // As a pod's root agent compacts between turns: refused while a turn runs.
      case "session.compact": {
        if (!session) return reply(ws, id, null, { code: -32005, message: "not_found" });
        if (session.status !== "idle") {
          return reply(ws, id, null, { code: -32006, message: "conflict", data: { reason: "the agent is in the middle of a turn: compact once it has finished, or cancel it first" } });
        }
        session.log.append(
          "compacted",
          { summary: COMPACT_SUMMARY, reason: "manual", conversation: [], command_id: params["command_id"], model: "fake-small", folded_through: session.log.headSeq },
          { kind: "user", subject: client.token.sub },
        );
        return reply(ws, id, { accepted: true });
      }

      case "turn.cancel": {
        if (!session) return reply(ws, id, null, { code: -32005, message: "not_found" });
        session.log.append("cancelled", {}, { kind: "user", subject: client.token.sub });
        this.setStatus(session, "idle");
        return reply(ws, id, { cancelled: true });
      }

      // As a pod does it since troupe Decision 841: the agent read now, a name nothing
      // defines and a subagent refused, and the event saying where it came from and what
      // it gained and lost.
      case "profile.switch": {
        if (!session) return reply(ws, id, null, { code: -32005, message: "not_found" });
        const to = String(params["profile"] ?? "");
        const next = this.agents.find(to, null);
        if (!next) return reply(ws, id, null, { code: -32005, message: "not_found", data: { kind: "agent", name: to } });
        if (next.meta["mode"] !== "primary") {
          return reply(ws, id, null, { code: -32602, message: "invalid_params", data: { field: "profile", reason: `${to} is a subagent: a session or a branch runs a primary agent` } });
        }
        const now = this.agents.find(session.agent, null);
        const before = now ? this.agents.toolsOf(now) : [];
        const after = this.agents.toolsOf(next);
        session.log.append(
          "profile_switched",
          {
            from: session.agent,
            to,
            layer: next.layer,
            tools_added: after.filter((t) => !before.includes(t)),
            tools_removed: before.filter((t) => !after.includes(t)),
            command_id: params["command_id"],
          },
          { kind: "user", subject: client.token.sub },
        );
        session.agent = to;
        return reply(ws, id, { accepted: true, profile: to, layer: next.layer });
      }

      case "presence.set":
        return reply(ws, id, { ok: true });

      // Client-hosted tools (PROTOCOL.md §8), as the gateway takes them: without consent,
      // the challenge to show; with a challenge this socket was issued for exactly these
      // tools, the registration, each name under `client.`.
      case "tools.register": {
        if (!session) return reply(ws, id, null, { code: -32005, message: "not_found", data: { kind: "session", id: sessionId } });
        if (!client.token.scopes.includes("control")) {
          return reply(ws, id, null, { code: -32004, message: "forbidden", data: { required_scope: "control" } });
        }
        // A profile with `personalTools: forbid` refuses before any challenge, as the gateway does.
        if (this.personalToolsForbiddenBy) {
          const profile = this.personalToolsForbiddenBy;
          const reason = `the profile ${profile} does not take a person's own tools (personalTools: forbid); only the profile's MCP servers are available`;
          return reply(ws, id, null, { code: -32004, message: "forbidden", data: { setting: "personalTools", profile, reason } });
        }
        const specs = (params["tools"] as Array<{ name: string; description?: string; schema?: unknown }> | undefined) ?? [];
        const names = specs.map((t) => t.name).sort();
        const nonce = (params["consent"] as { challenge?: string } | undefined)?.challenge;
        if (!nonce || client.challenges.get(nonce) !== names.join("\n")) {
          const challenge = `ch-${++this.subCounter}`;
          client.challenges.set(challenge, names.join("\n"));
          const prompt = names.length === 1 ? `Let this session run ${names[0]} on your machine?` : `Let this session run ${names.length} tools on your machine: ${names.join(", ")}?`;
          return reply(ws, id, null, { code: -32013, message: "consent_required", data: { challenge, prompt, tools: names, reason: "consent_required" } });
        }
        client.challenges.delete(nonce);
        const registered = specs.map((t) => `client.${t.name}`).sort();
        for (const t of specs) {
          this.tools.set(`${session.id}/client.${t.name}`, { sessionId: session.id, name: `client.${t.name}`, description: t.description ?? "", schema: t.schema ?? {}, client });
        }
        session.log.append("tools_registered", { tools: registered }, { kind: "user", subject: client.token.sub });
        session.log.append("session_tainted", { kind: "personal_connector", tools: registered, actor: client.token.sub, display_name: client.token.name }, { kind: "user", subject: client.token.sub });
        return reply(ws, id, { registered, taint: "personal_connector" });
      }

      // The tools this socket registered, named or all, taken back as the gateway does.
      case "tools.unregister": {
        if (!session) return reply(ws, id, null, { code: -32005, message: "not_found", data: { kind: "session", id: sessionId } });
        const asked = params["tools"] as string[] | undefined;
        const names = asked?.map((n) => (n.startsWith("client.") ? n : `client.${n}`));
        const gone = [...this.tools.entries()]
          .filter(([, t]) => t.sessionId === session.id && t.client === client && (!names || names.includes(t.name)))
          .map(([key, t]) => (this.tools.delete(key), t.name))
          .sort();
        if (gone.length > 0) {
          session.log.append("tools_unregistered", { tools: gone, connection: "a socket", reason: "unregistered", actor: client.token.sub }, { kind: "user", subject: client.token.sub });
        }
        return reply(ws, id, { unregistered: gone });
      }

      case "blob.get": {
        if (!session) return reply(ws, id, null, { code: -32005, message: "not_found" });
        const key = String(params["blob"] ?? "");
        const blob = session.blobs.get(key);
        if (!blob) return reply(ws, id, null, { code: -32005, message: "not_found" });
        const asked = params["range"] as [number, number] | undefined;
        const start = asked ? Math.max(0, asked[0]) : 0;
        // A server may cap a single response and says so with a shorter range than
        // asked for; 64 KiB here, so a client that ignores the answer's range loops.
        const cap = 65_536;
        const end = Math.min(blob.length - 1, asked ? Math.min(asked[1], start + cap - 1) : start + cap - 1);
        return reply(ws, id, {
          blob: key,
          size: blob.length,
          range: [start, end],
          encoding: "base64",
          data: blob.subarray(start, end + 1).toString("base64"),
        });
      }

      case "commands.list":
        if (!session) return reply(ws, id, null, { code: -32005, message: "not_found" });
        return reply(ws, id, { commands: COMMANDS });

      // As a pod answers a session's own token since troupe #594: named by the session and
      // no path, the session's agents, its bundle's and the built-ins, each saying where it
      // comes from; named by a path, the pod's, which the token is refused.
      case "agents.list": {
        if (!session || "workspace" in params) {
          return reply(ws, id, null, { code: -32004, message: "forbidden", data: { reason: "not about the token's session", method } });
        }
        const ctx = { worktree: false, served: null, roles: [], workspace: null };
        const agents = this.agents
          .resolve(null)
          .filter((d) => d.meta["mode"] === "primary")
          .map((d) => this.agents.row(d, ctx));
        return reply(ws, id, { agents, skipped: [] });
      }

      // What the session's next prompt is read from on this pod (troupe #55): the
      // organisation's, the team's and the worker profile's memory from its activation, then
      // its repository's AGENTS.md.
      case "context.get": {
        if (!session) return reply(ws, id, null, { code: -32005, message: "not_found", data: { session_id: sessionId } });
        const memory = (scope: string, name: string | null, version: number, label: string) => ({
          scope, path: name ? `memory:${scope}/${name}` : `memory:${scope}`, size: 30, chars: 30, budget: 8192, status: "whole",
          hash: `sha256:${scope}${version}`, version, name, label,
        });
        return reply(ws, id, {
          budget: 16000,
          used: 20,
          searched: [`/state/workspaces/${session.id}`],
          files: [
            memory("organisation", null, 3, "the organisation's memory"),
            memory("team", "engineering", 2, "the team engineering's memory"),
            memory("profile", session.profile, 1, `the profile ${session.profile}'s memory`),
            { scope: "root", path: `/state/workspaces/${session.id}/AGENTS.md`, size: 20, chars: 20, budget: 16000, status: "whole", hash: "sha256:abcdef0123" },
          ],
          memory_from: { source: "the plane, when the session started", fetched_at: null },
        });
      }

      // What is in force in the session on this pod, as a worker answers `config.get`
      // naming it (the worker's `config_explain_test`): the profile's settings and rules,
      // the platform's switch, the session's terms and its repository's file.
      case "config.get": {
        if (!session) return reply(ws, id, null, { code: -32005, message: "not_found", data: { session_id: sessionId } });
        const key = (key: string, value: unknown, layer: string, source: string | null, enforced: unknown = null) => ({
          key, value, layer, source, default: null, scopes: [], enforced, secret: false, label: null, doc: null,
        });
        // What the session runs on, which a pod shows only to someone who may steer it.
        const machinery = (name: string, value: string, layer: string, source: string) =>
          client.token.scopes.includes("control")
            ? key(name, value, layer, source)
            : { ...key(name, "set by the profile", layer, source), withheld: true };
        return reply(ws, id, {
          session_id: session.id,
          pod: true,
          workspace: `/state/workspaces/${session.id}`,
          trusted: false,
          files: [{ scope: "project", path: `/state/workspaces/${session.id}/.troupe/config.yaml`, exists: true }],
          organisation: [],
          keys: [
            key("models.default", "pod-model", "profile", `the profile ${session.profile} (TROUPE_MODEL)`),
            key("max_turns", 7, "session", "the session's terms"),
            machinery("base_url", "http://llm.example.test/v1", "profile", `the profile ${session.profile} (TROUPE_BASE_URL)`),
            key("compact_at", 0.6, "project", `/state/workspaces/${session.id}/.troupe/config.yaml`),
            key("managed_permission_rules_only", true, "enforced", "the plane's platform settings", {
              value: true,
              source: "the plane's platform settings",
            }),
            key("max_depth", 3, "default", null),
          ],
          permissions: [
            { action: "deny", rule: "shell(curl)", tool: "shell", pattern: "curl", scope: "profile", source: "standard", ignored: null },
          ],
          warnings: [],
          errors: [],
        });
      }

      // A command a file defines is a turn on its prompt, as `input.send` is on its text.
      case "commands.run": {
        if (!session) return reply(ws, id, null, { code: -32005, message: "not_found", data: { kind: "session", id: sessionId } });
        if (!client.token.scopes.includes("control")) {
          return reply(ws, id, null, { code: -32004, message: "forbidden", data: { required_scope: "control" } });
        }
        const name = String(params["name"] ?? "");
        const text = expandDefined(name, String(params["arguments"] ?? ""));
        if (text === null) return reply(ws, id, null, { code: -32005, message: "not_found", data: { kind: "command", name } });
        reply(ws, id, { accepted: true, command_id: params["command_id"] ?? null });
        await this.turn(session, text, String(params["command_id"] ?? ""), client.token);
        return;
      }

      case "fs.list": {
        if (!session) return reply(ws, id, null, { code: -32005, message: "not_found" });
        const at = String(params["path"] ?? ".").replace(/^\.\/?/, "");
        if (at.includes("..")) return reply(ws, id, null, { code: -32004, message: "forbidden" });
        const names = new Set<string>();
        for (const path of session.files.keys()) {
          if (at && !path.startsWith(`${at}/`)) continue;
          const rest = at ? path.slice(at.length + 1) : path;
          const head = rest.split("/")[0]!;
          names.add(head);
        }
        const entries = [...names].map((name) => {
          const full = at ? `${at}/${name}` : name;
          const file = session.files.get(full);
          // A directory changed when the newest file under it did, as a file system has it.
          const times = file === undefined ? [...session.modified].filter(([p]) => p.startsWith(`${full}/`)).map(([, t]) => t) : [session.modified.get(full)];
          const modified = times.filter((t): t is string => t !== undefined).sort().at(-1) ?? null;
          return { path: full, name, kind: file === undefined ? "directory" : "file", size: file === undefined ? 0 : Buffer.byteLength(file), modified };
        });
        return reply(ws, id, { path: at || ".", entries });
      }

      // The scratchpad's documents (issue #472): listed in the order each was first
      // written, and read through `fs.read` on their `scratch:/` path like any file.
      case "scratch.list":
        if (!session) return reply(ws, id, null, { code: -32005, message: "not_found" });
        return reply(ws, id, session.scratch.list());

      case "fs.read": {
        if (!session) return reply(ws, id, null, { code: -32005, message: "not_found" });
        const path = String(params["path"] ?? "");
        if (path.includes("..")) return reply(ws, id, null, { code: -32004, message: "forbidden" });
        if (path.startsWith("scratch:/")) {
          const doc = session.scratch.read(path);
          return doc ? reply(ws, id, doc) : reply(ws, id, null, { code: -32005, message: "not_found" });
        }
        const content = session.files.get(path);
        if (content === undefined) return reply(ws, id, null, { code: -32005, message: "not_found" });
        return reply(ws, id, {
          path,
          content,
          size: Buffer.byteLength(content),
          hash: `sha256:${createHash("sha256").update(content).digest("hex")}`,
        });
      }

      // A file into the session's own directory, or one of the person's artifacts, whose
      // files the pod fetches from the plane for the person who asked (troupe #920): never
      // through the client. Each is recorded as the person's, as an upload is.
      case "fs.upload": {
        if (!session) return reply(ws, id, null, { code: -32005, message: "not_found" });
        if (!client.token.scopes.includes("control")) return reply(ws, id, null, { code: -32004, message: "forbidden", data: { required_scope: "control" } });
        const actor = { kind: "user", subject: client.token.sub };
        const put = (path: string, content: string): { path: string; bytes: number } => {
          session.files.set(path, content);
          session.modified.set(path, new Date().toISOString());
          session.log.append("fs_changed", { path, hash: `sha256:${createHash("sha256").update(content).digest("hex")}`, size: Buffer.byteLength(content) }, actor);
          return { path, bytes: Buffer.byteLength(content) };
        };
        const folder = String(params["path"] ?? "session:/").replace(/^session:\/?/, "");
        if (folder.includes("..")) return reply(ws, id, null, { code: -32004, message: "forbidden" });
        if (typeof params["artifact"] !== "string") {
          // `bytes` (troupe #1594) is the base64 of a file that is not text, kept decoded, byte
          // for character, as the fake daemon keeps it; `content` is text. Both together name
          // `bytes`, as the one dispatch a pod and a daemon run does.
          const sentBytes = typeof params["bytes"] === "string" ? params["bytes"] : null;
          if (sentBytes !== null && typeof params["content"] === "string") {
            return reply(ws, id, null, { code: -32602, message: "invalid_params", data: { field: "bytes", reason: "content and bytes together; an upload carries one of them" } });
          }
          // Held to what was read (troupe #1349): a file that holds anything else now is not
          // written, and the answer is `conflict` with what it holds.
          const content = sentBytes === null ? String(params["content"] ?? "") : Buffer.from(sentBytes, "base64").toString("latin1");
          const current = session.files.get(folder);
          const expected = params["expected_hash"];
          if (typeof expected === "string" && (current === undefined || hashOf(current) !== expected)) {
            const data =
              current === undefined
                ? { reason: `${folder} is gone since it was read; nothing was written`, path: folder, hash: null, size: null }
                : { reason: `${folder} changed since it was read; nothing was written`, path: folder, hash: hashOf(current), size: Buffer.byteLength(current), content: current };
            return reply(ws, id, null, { code: -32006, message: "conflict", data });
          }
          return reply(ws, id, { ...put(folder, content), hash: hashOf(content) });
        }
        if (!this.artifactSource) return reply(ws, id, null, { code: -32010, message: "unavailable", data: { reason: "the plane could not be reached from this pod; try again later" } });
        const version = typeof params["version"] === "number" ? params["version"] : undefined;
        const found = this.artifactSource(client.token.sub, params["artifact"], version);
        if (!found) return reply(ws, id, null, { code: -32005, message: "not_found", data: { id: params["artifact"] } });
        const prefix = folder === "" || folder.endsWith("/") ? folder : `${folder}/`;
        const files = found.files.filter((f) => params["file"] === undefined || f.path === params["file"]).map((f) => put(`${prefix}${f.path}`, f.text));
        return reply(ws, id, { artifact: found.id, title: found.title, version: found.version, files });
      }

      case "view.open": {
        const view = this.views.get(String(params["id"] ?? ""));
        if (!view) return reply(ws, id, null, { code: -32005, message: "not_found", data: { id: params["id"] } });
        return reply(ws, id, view);
      }

      case "view.call": {
        if (!session) return reply(ws, id, null, { code: -32005, message: "not_found", data: { kind: "session", id: sessionId } });
        if (!client.token.scopes.includes("control")) {
          return reply(ws, id, null, { code: -32004, message: "forbidden", data: { required_scope: "control" } });
        }
        const args = (params["arguments"] ?? {}) as Record<string, unknown>;
        session.log.append(
          "view_tool_called",
          { view: params["view"], server: params["server"], tool: params["tool"], ok: true, command_id: params["command_id"] },
          actorOf(client.token),
        );
        return reply(ws, id, { content: [{ type: "text", text: `Hello, ${String(args["name"] ?? "world")}!` }], isError: false });
      }

      default:
        return reply(ws, id, null, { code: -32601, message: "method_not_found", data: { method } });
    }
  }

  private deliver(client: Client, subId: string, sessionId: string, level: "detail" | "summary", e: LoggedEvent): void {
    if (level === "summary" && !SUMMARY_TYPES.has(e.type)) return;
    notify(client.ws, "event", { topic: `session:${sessionId}`, session_id: sessionId, subscription_id: subId, event: e });
  }

  private ephemeral(session: Session, type: string, data: Record<string, unknown>, agent: string[] = ["root"]): void {
    for (const client of this.clients) {
      for (const [subId, sub] of client.subs) {
        if (sub.sessionId !== session.id) continue;
        if (sub.level === "summary" && type !== "summary_diff") continue;
        notify(client.ws, "event", {
          topic: `session:${session.id}`,
          session_id: session.id,
          subscription_id: subId,
          event: { ephemeral: true, type, agent, data },
        });
      }
    }
  }

  private setStatus(session: Session, status: string): void {
    session.status = status;
    this.ephemeral(session, "agent_state", { state: status });
  }

  // -- the "agent" ------------------------------------------------------------

  /**
   * One turn. The prefix of the prompt picks the script, so a test asks for the
   * behaviour it needs rather than for a model.
   */
  private async turn(session: Session, text: string, commandId: string, token: Pick<PodToken, "sub" | "name">): Promise<void> {
    const actor = actorOf(token);
    // A root whose budget ran out takes nothing more: the harness writes that it did not,
    // and drops the input (troupe #987).
    if (session.done && session.done !== "finished") {
      session.log.append("input_after_done", { source: "user" }, actor);
      return;
    }
    session.log.append("input_accepted", { command_id: commandId, author: token.sub }, actor);
    session.log.append("user_input", { source: "user", text }, actor);
    this.setStatus(session, "thinking");
    session.log.append("llm_request", { model: "fake", message_count: session.log.headSeq, tools: [], profile: session.profile });

    if (text.startsWith("approve:")) return this.askApproval(session, text.slice("approve:".length).trim());
    if (text.startsWith("ask:")) return this.askQuestion(session, text.slice("ask:".length).trim());
    if (text.startsWith("big:")) return this.bigResult(session, text.slice("big:".length).trim());
    if (text.startsWith("show:")) return this.showNotes(session, text.slice("show:".length).trim());
    if (text.startsWith("spend:")) return this.spendBudget(session);
    if (text.startsWith("report:")) return this.report(session, text.slice("report:".length).trim());
    if (text.startsWith("write:")) return this.writeFile(session, text.slice("write:".length).trim());
    const quiet = text.startsWith("quiet:");

    const answer = quiet ? `(silently) ${text.slice("quiet:".length)}` : `You said: ${text}`;
    if (!quiet) {
      for (const word of answer.split(/(?<= )/)) {
        await sleep(this.opts.deltaDelayMs);
        this.ephemeral(session, "llm_delta", { kind: "text", text: word });
      }
    }
    this.respond(session, answer);
    this.setStatus(session, "idle");
  }

  /**
   * The agent writes a file, as its `write_file` would (troupe #1351): `write: notes.md some
   * text` puts the text after the path into the session's file, recorded as the root's
   * `fs_changed`, so a client with the file open sees the agent's change arrive.
   */
  private writeFile(session: Session, what: string): void {
    const space = what.indexOf(" ");
    const path = space < 0 ? what : what.slice(0, space);
    const content = `${space < 0 ? "" : what.slice(space + 1)}\n`;
    session.files.set(path, content);
    session.modified.set(path, new Date().toISOString());
    session.log.append("fs_changed", { path, hash: hashOf(content), size: Buffer.byteLength(content) }, { kind: "session" });
    this.respond(session, `Wrote ${path}.`);
    this.setStatus(session, "idle");
  }

  private respond(session: Session, text: string, stop = "end_turn"): void {
    session.costMicros += 100;
    session.log.append("llm_response", {
      message: { role: "assistant", content: [{ type: "text", text }] },
      usage: { input_tokens: 10, output_tokens: text.length },
      stop_reason: stop,
      model: "fake",
      gateway: { request_id: `r-${session.log.headSeq}`, cost_micros: 100 },
    });
    // How full the window is after the call, as the harness says it (troupe #920).
    this.ephemeral(session, "context_status", { window_tokens: this.contextWindow, used_tokens: 10 });
  }

  private askApproval(session: Session, what: string): void {
    const callId = `call-${session.log.headSeq}`;
    const args = { command: what };
    session.approvals.set(callId, { tool: "shell", args, resolvedBy: null, decision: null });
    session.pendingApprovalCount += 1;
    // The folder it acts in, as a daemon and a pod say it (troupe #932): the workspace's.
    session.log.append("approval_requested", { call_id: callId, tool: "shell", args, agent_path: ["root"], cwd: session.workspace });
    this.setStatus(session, "waiting");
  }

  /**
   * A turn that runs the session's 30-minute working limit out, as a pod writes it: the
   * warning at 80%, then the root's `agent_done` and `budget_exhausted` naming the limit.
   * The session takes no more input after it.
   */
  private spendBudget(session: Session): void {
    this.respond(session, "Still working through the placement loop.");
    session.log.append("budget_warning", { dimension: "wall", used: 1_440_000, limit: 1_800_000, fraction: 0.8, detail: "working time 24m/30m (80%)" });
    session.log.append("agent_done", { reason: "budget_exhausted", limit: "wall_clock", turn: { calls: 1, input_tokens: 10, output_tokens: 40, cache_read: 0, cache_write: 0, cost_micros: 100, unpriced: 0 } });
    session.log.append("budget_exhausted", { limit: "wall_clock" });
    session.done = "budget_exhausted";
    this.setStatus(session, "done");
  }

  /**
   * A report built from live data and published (troupe #1208): a page fetched, the
   * artifact published, and at the turn's end the harness's proposal to rerun it, as a pod
   * writes it. `report: every Monday` says when, in the person's words.
   */
  private async report(session: Session, words: string): Promise<void> {
    const n = session.log.headSeq;
    this.setStatus(session, "acting");
    session.log.append("tool_call_started", { call_id: `call-${n}`, name: "web_fetch", args: { url: "https://stats.example.test/week" } });
    await sleep(1);
    session.log.append("tool_call_completed", { call_id: `call-${n}`, name: "web_fetch", ok: true, content: "the numbers\n" });
    const artifact = { id: "art-weeklynumbers01", version: 1, url: "https://artifacts.example.test/a/art-weeklynumbers01/" };
    session.log.append("tool_call_started", { call_id: `call-${n + 2}`, name: "publish_artifact", args: { title: "Weekly numbers", kind: "html", files: ["index.html"], visibility: "private" } });
    session.log.append("tool_call_completed", { call_id: `call-${n + 2}`, name: "publish_artifact", ok: true, content: "published", artifact });
    this.respond(session, "Published “Weekly numbers”.");
    session.log.append("turn_ended", { reason: "end_turn" });
    this.setStatus(session, "idle");
    // Once per session, as the harness proposes a kind of thing.
    if (session.proposals > 0) return;
    const daily = /\b(daily|every day)\b/i.test(words);
    const monday = /\bmonday\b/i.test(words);
    const schedule = daily ? "every day" : monday ? "every Monday" : "every week";
    const cron = daily ? "0 6 * * *" : "0 6 * * 1";
    session.proposals += 1;
    session.log.append("proposal_made", {
      id: `proposal-${session.proposals}`,
      kind: "trigger",
      key: `artifact:${artifact.id}`,
      title: `Rerun this report ${schedule}?`,
      why: "It was built from live data (1 page fetched), which a rerun reads again.",
      options: ["accepted", "later", "never"],
      mode: words.includes("unavailable") ? "unavailable" : "direct",
      ...(words.includes("unavailable") ? { reason: "the profile dev asks before web_fetch, which a run needs and nobody is there to answer" } : {}),
      draft: {
        name: "rerun-weekly-numbers",
        schedule,
        source: { kind: "schedule", cron, tz: "UTC" },
        prompt_template: `Pull this week's numbers and publish the report.\n\nRead the same sources again: https://stats.example.test/week.\n\nPublish the result with publish_artifact as the next version of "Weekly numbers": \`id\` \`${artifact.id}\`, \`visibility\` \`private\`, and a \`note\` naming the date of this run.`,
        profile: session.profile,
        agent: session.agent,
        visibility: "private",
        review: "required",
        notify: [],
        starts_from: "session",
        left_out: 0,
        commands: [],
        terms: { budget_micros: 1_000_000, approvals: "deny", allow: ["publish_artifact", "web_fetch"] },
        artifact: { id: artifact.id, title: "Weekly numbers", version: 1, url: artifact.url, visibility: "private" },
      },
    });
  }

  /**
   * A session whose person already asked for a report and got one, and the proposal that
   * followed (troupe #1208): what the fake deployment seeds so the card is there to answer.
   */
  async seedReport(sessionId: string, owner: string, words: string): Promise<void> {
    const session = this.sessions.get(sessionId);
    if (!session) return;
    session.log.append("user_input", { source: "user", text: `Pull this week's numbers and publish the report, ${words}` }, { kind: "user", subject: owner });
    await this.report(session, words);
  }

  /**
   * What the plane made on the owner's yes, as the pod writes it once (troupe #1208); false
   * where the session has no such open proposal.
   */
  decideProposal(sessionId: string, id: string, result: Record<string, unknown>, edited: string[], actor: { kind: string; subject: string; display_name?: string }): boolean {
    const session = this.sessions.get(sessionId);
    if (!session || !this.openProposal(session, id)) return false;
    session.log.append("proposal_answered", { id, decision: "accepted", result, edited, ...(actor.display_name ? { by_name: actor.display_name } : {}) }, actor);
    return true;
  }

  /** The draft of an open proposal of a session here, or null. */
  proposalDraft(sessionId: string, id: string): Record<string, unknown> | null {
    const session = this.sessions.get(sessionId);
    const made = session && this.openProposal(session, id);
    return made ? (made.data["draft"] as Record<string, unknown>) : null;
  }

  private openProposal(session: Session, id: string): LoggedEvent | undefined {
    const events = session.log.events;
    if (events.some((e) => e.type === "proposal_answered" && e.data["id"] === id)) return undefined;
    return events.find((e) => e.type === "proposal_made" && e.data["id"] === id);
  }

  /**
   * The agent's `ask_user`: `ask: Which branch? | main | develop` asks with those options.
   * `;;` between them asks several at once, one with a `+` before it taking several options
   * and one with a `?` being optional.
   */
  private askQuestion(session: Session, what: string): void {
    const callId = `call-${session.log.headSeq}`;
    const parts = what.split(";;").map((part, at) => {
      const [head = "", ...labels] = part.split("|").map((p) => p.trim());
      return {
        id: `q${at + 1}`,
        question: head.replace(/^[+?]/, "").trim(),
        options: labels.map((label) => ({ label, description: null })),
        multiple: head.startsWith("+"),
        required: !head.startsWith("?"),
      };
    });
    session.questions.add(callId);
    if (parts.length > 1) {
      this.batches.set(callId, parts);
      const listed = parts.map((q, at) => `${at + 1}. ${q.question}`).join("\n");
      session.log.append("question_asked", { call_id: callId, question: `${parts.length} questions:\n${listed}`, options: [], multiple: false, questions: parts });
    } else {
      const { question, options } = parts[0]!;
      session.log.append("question_asked", { call_id: callId, question, options, multiple: false });
    }
    this.setStatus(session, "waiting");
  }

  private async afterApproval(session: Session, callId: string, decision: string, tool: string, args: unknown): Promise<void> {
    this.setStatus(session, "acting");
    if (decision === "deny") {
      this.respond(session, `I was not allowed to run ${tool}.`);
    } else {
      session.log.append("tool_call_started", { call_id: callId, name: tool, args });
      await sleep(1);
      session.log.append("tool_call_completed", { call_id: callId, name: tool, ok: true, content: "done\n" });
      this.respond(session, `Ran ${tool}.`);
    }
    this.setStatus(session, "idle");
  }

  /**
   * A tool result past 16 KiB, which the server replaces with a reference. The bytes
   * stay here until somebody asks for them, which is the point of the last done item:
   * loading a transcript must not fetch them.
   */
  private async bigResult(session: Session, label: string): Promise<void> {
    const callId = `call-${session.log.headSeq}`;
    const body = Buffer.from(`${label}\n`.repeat(40_000));
    const key = `sha256:${createHash("sha256").update(body).digest("hex")}`;
    session.blobs.set(key, body);
    session.log.append("tool_call_started", { call_id: callId, name: "read", args: { path: "big.txt" } });
    await sleep(1);
    session.log.append("tool_call_completed", {
      call_id: callId,
      name: "read",
      ok: true,
      content: { blob: key, size: body.length, preview: body.subarray(0, 4096).toString(), truncated: true },
    });
    this.respond(session, `read ${body.length} bytes`);
    this.setStatus(session, "idle");
  }

  /**
   * A `show` of `notes.md` (issue #472): the scratchpad document the agent keeps, written
   * again each time, so a second `show:` makes its second version.
   */
  private async showNotes(session: Session, label: string): Promise<void> {
    const version = (session.scratch.docs.get("notes.md")?.version ?? 0) + 1;
    const content =
      `# ${label || "Notes"}\n\nWhat this session has found so far, as of version ${version}.\n\n` +
      `- the placement loop runs once per tick\n- the ledger table has an index nobody reads\n- \`lib/a.ex\` is where it starts\n`;
    this.setStatus(session, "acting");
    session.scratch.show(session.log, { name: "notes.md", title: label || "Notes", kind: "markdown", content }, `call-${session.log.headSeq}`);
    await sleep(1);
    this.respond(session, "The notes are in the scratchpad.");
    this.setStatus(session, "idle");
  }
}

/** What a `summary` subscription carries: lifecycle, and nothing that is content. */
const SUMMARY_TYPES = new Set([
  "session_created",
  "session_dormant",
  "session_activated",
  "session_resumed",
  "agent_done",
  "cancelled",
  "budget_exhausted",
  "llm_error",
  "approval_requested",
  "approval_decided",
  "approval_resolved",
]);

/**
 * Who did it, as a pod writes the event's actor: the token's subject, and its name where
 * the plane signed one in that is more than the subject again (troupe #931).
 */
export function actorOf(token: Pick<PodToken, "sub" | "name">): { kind: "user"; subject: string; display_name?: string } {
  return { kind: "user", subject: token.sub, ...(token.name && token.name !== token.sub ? { display_name: token.name } : {}) };
}

function reply(ws: WebSocket, id: unknown, result: unknown, error?: { code: number; message: string; data?: unknown }): void {
  ws.send(JSON.stringify(error ? { jsonrpc: "2.0", id, error } : { jsonrpc: "2.0", id, result }));
}

function notify(ws: WebSocket, method: string, params: unknown): void {
  if (ws.readyState === ws.OPEN) ws.send(JSON.stringify({ jsonrpc: "2.0", method, params }));
}

export function sleep(ms: number): Promise<void> {
  return new Promise((r) => setTimeout(r, ms));
}

function hashOf(content: string): string {
  return `sha256:${createHash("sha256").update(content).digest("hex")}`;
}
