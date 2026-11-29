// Keeping one session's socket alive.
//
// A pod token is good for at most fifteen minutes and a session outlives it, so two
// things have to happen without the person noticing. Before `exp`, the pod says
// `auth.expiring` and the client mints a fresh token at the plane and hands it over on
// the socket that is already open — a turn in progress is not interrupted, because
// nothing is reconnected. And if the socket goes anyway, the view reopens it and
// resubscribes *from its own cursor*, which the server answers with no gap and no
// duplicate at the boundary.
//
// Neither token is written down. The pod token lives in this object and dies with it.
//
// A session is not tied to its pod: a drain, a replaced pod or another client's activation
// leaves it somewhere else (PROTOCOL.md §6, "A session that moves"). Every reconnection
// asks the plane again, so a socket that goes follows the session by itself; a pod that is
// still up and answers `not_found` for the session is followed with `retrying`.
//
// The first open asks in the mode it was given. A reconnection asks in `read` mode,
// because a socket that went is not the person asking for anything: a session that a
// drain left asleep stays asleep until a command wakes it, and the command that the pod
// refuses for it is what `retrying` follows in `activate` mode.
//
// A session woken on a profile with no room waits for a place as a new one does: the
// plane answers `pending` with `retry_after_ms` and no endpoint, and the attachment says
// `waiting` and asks again with `token.mint` until the session is placed. Once the plane
// has given it a pod, the answer is still `pending` until that pod has made the session
// (`step: pod_starting`), and the attachment says `starting` meanwhile: a pod's endpoint is
// asked for only once the pod can serve it.

import type { AuthSession } from "./auth.js";
import { TroupeConnection, TroupeRpcError } from "./connection.js";
import { normalizeEndpoint } from "./plane.js";
import type { Attachment } from "./plane.js";
import { openRemote } from "./remote.js";
import { SessionView } from "./session.js";
import type { SessionViewHooks } from "./session.js";
import type { EventEnvelope, ToolInvoke } from "./types.js";
import { errorText } from "./words.js";

/**
 * How a session on the plane is opened and its pod token renewed, for `SessionAttachment.open`.
 * A pod session is opened with `session.open` in the mode the attachment asks and renewed
 * with `token.mint`. A laptop's session the plane relays is opened with `remote.open`, and
 * renewed by opening it again, since the relay mints no token of its own.
 */
export function planeOpener(auth: AuthSession, sessionId: string, relayed = false): Pick<AttachOptions, "open" | "mint"> {
  if (relayed) {
    const open = (): Promise<Attachment> => openRemote((method, params) => auth.rpc(method, params), auth.planeUrl, sessionId);
    return { open, mint: open };
  }
  return {
    open: (mode) => auth.withToken((plane, token) => plane.openSession(token, sessionId, mode)),
    mint: () => auth.withToken((plane, token) => plane.mintToken(token, sessionId)),
  };
}

export interface AttachOptions {
  sessionId: string;
  /** Ask the plane for an endpoint and a pod token. `session.open` with the mode wanted. */
  open: (mode: "read" | "activate") => Promise<Attachment>;
  /** Ask the plane for a fresh pod token for the same connection. `token.mint`. */
  mint: () => Promise<Attachment>;
  mode?: "read" | "activate";
  hooks?: SessionViewHooks;
  /** Called on every state change, for a status line. */
  onStatus?: (status: AttachStatus, detail?: string) => void;
  WebSocketImpl?: typeof WebSocket | undefined;
  /** Backoff between reconnection attempts, in milliseconds. */
  backoffMs?: number[];
  clientInfo?: { name: string; version: string };
  /**
   * Serve `tool.invoke` for the tools this client registers with the session (PROTOCOL.md
   * §8). Given, the client says at `initialize` that it hosts tools.
   */
  onToolInvoke?: (invoke: ToolInvoke) => Promise<unknown>;
  /**
   * A socket is up and subscribed: the first, or one opened again. A client's tools go
   * with the socket that registered them, so this is where they are offered again.
   */
  onLive?: (conn: TroupeConnection) => void;
  /**
   * Whether whoever opened this still wants it, asked while the session waits for a place:
   * false, and the wait ends with an error rather than asking the plane again.
   */
  alive?: () => boolean;
  /** Open from the session's latest checkpoint where the pod keeps them (`SessionView.fromCheckpoint`). */
  fromCheckpoint?: boolean;
}

export type AttachStatus = "connecting" | "waiting" | "starting" | "live" | "refreshing" | "reconnecting" | "closed" | "failed";

/** The least time between two asks while a session waits for a place. */
const WAIT_FLOOR_MS = 250;

const DEFAULT_BACKOFF = [250, 500, 1_000, 2_000, 5_000, 10_000];

/**
 * Whether a pod refused a command because it does not hold the session: `not_found`
 * naming the session, which a pod answers before it runs anything.
 */
export function notHere(e: unknown): boolean {
  return e instanceof TroupeRpcError && e.code === -32005 && e.data?.["kind"] === "session";
}

/**
 * One live session: a connection, a view, and the policy that keeps them.
 *
 * `attachment.view` is stable across reconnections — it owns the cursor, which is the
 * thing that must survive — while `attachment.conn` is replaced each time the socket is.
 */
export class SessionAttachment {
  view: SessionView;
  conn: TroupeConnection | null = null;
  attachment: Attachment | null = null;
  status: AttachStatus = "connecting";

  private readonly opts: Required<Pick<AttachOptions, "mode" | "backoffMs">> & AttachOptions;
  private stopped = false;
  private reconnecting: Promise<void> | null = null;

  private constructor(opts: AttachOptions) {
    this.opts = { mode: opts.mode ?? "read", backoffMs: opts.backoffMs ?? DEFAULT_BACKOFF, ...opts };
    this.view = new SessionView(opts.sessionId, this.opts.hooks ?? {});
    this.view.fromCheckpoint = opts.fromCheckpoint === true;
  }

  static async open(opts: AttachOptions): Promise<SessionAttachment> {
    const a = new SessionAttachment(opts);
    await a.connect(a.opts.mode);
    return a;
  }

  get sessionId(): string {
    return this.opts.sessionId;
  }

  /** Route an envelope. Exposed because a connection may carry more than one session. */
  handle(envelope: EventEnvelope): boolean {
    return this.view.handle(envelope);
  }

  /**
   * Run a command, and when the pod says it does not hold the session, reopen through the
   * plane in `activate` mode and run it once more: the commands that come through here
   * are the activating ones. The pod ran nothing, so a command that reuses its
   * `command_id` is not run twice; a second refusal is the answer.
   */
  async retrying<T>(command: () => Promise<T>): Promise<T> {
    try {
      return await command();
    } catch (e) {
      if (!notHere(e) || this.stopped) throw e;
      await this.follow("the session moved on the platform");
      if (this.status !== "live") throw e;
      return command();
    }
  }

  /** Leave the socket that is up and reopen through the plane, activating the session. */
  private async follow(reason: string): Promise<void> {
    const old = this.conn;
    const reopened = this.reconnecting ?? this.reconnect(reason, "activate");
    old?.close();
    await reopened;
  }

  async close(): Promise<void> {
    this.stopped = true;
    try {
      await this.view.unsubscribe();
    } catch {
      /* the socket is going anyway */
    }
    this.conn?.close();
    this.set("closed");
  }

  private set(status: AttachStatus, detail?: string): void {
    this.status = status;
    this.opts.onStatus?.(status, detail);
  }

  private async connect(mode: "read" | "activate"): Promise<void> {
    this.set("connecting");
    const attachment = await this.placed(await this.opts.open(mode));
    if (!attachment.token) throw new Error(`the plane minted no token for ${this.sessionId}`);
    this.attachment = attachment;

    // Only the socket in use reconnects when it closes: one left behind on purpose, for
    // a pod that no longer holds the session, closes after its successor is up.
    const conn: TroupeConnection = await TroupeConnection.open(
      {
        url: normalizeEndpoint(attachment.endpoint),
        token: attachment.token,
        clientInfo: this.opts.clientInfo ?? { name: "troupe-gui", version: "0.1.0" },
        WebSocketImpl: this.opts.WebSocketImpl,
        ...(this.opts.onToolInvoke ? { capabilities: { tools: true } } : {}),
      },
      {
        onEvent: (env) => void this.view.handle(env),
        // The cursor is the client's, so resubscribing from it is the whole answer.
        onResyncRequired: () => void this.view.resubscribe().catch(() => this.reconnect("resync failed")),
        onAuthExpiring: () => void this.refresh(),
        onClose: (reason) => {
          if (this.conn === conn) void this.reconnect(reason);
        },
        ...(this.opts.onToolInvoke ? { onToolInvoke: this.opts.onToolInvoke } : {}),
      },
    );

    this.conn = conn;
    this.view.bind(conn);
    await this.view.subscribe();
    this.set("live");
    this.opts.onLive?.(conn);
  }

  /**
   * The plane's answer once the session's pod has it. While it waits for a place (`pending`),
   * `waiting` with the plane's reason, or `starting` once its pod is making it, and
   * `token.mint` again as `retry_after_ms` says.
   */
  private async placed(answer: Attachment): Promise<Attachment> {
    while (answer.state === "pending") {
      this.set(answer.step === "pod_starting" ? "starting" : "waiting", typeof answer["reason"] === "string" ? answer["reason"] : undefined);
      await new Promise((r) => setTimeout(r, Math.max(WAIT_FLOOR_MS, answer.retry_after_ms ?? 2_000)));
      if (this.stopped || this.opts.alive?.() === false) throw new Error(`stopped waiting for a place for ${this.sessionId}`);
      answer = await this.opts.mint();
    }
    return answer;
  }

  /** Mint a new pod token and hand it over without reconnecting. */
  private async refresh(): Promise<void> {
    if (this.stopped || !this.conn) return;
    this.set("refreshing");
    try {
      const fresh = await this.opts.mint();
      if (!fresh.token) throw new Error("the plane minted no token");
      await this.conn.refreshAuth(fresh.token);
      this.attachment = fresh;
      this.set("live");
    } catch (e) {
      // Not fatal on its own: the socket is still open until `exp`, and the close that
      // follows is what triggers the reconnect. Say so rather than tearing it down now.
      this.set("live", `could not refresh the token: ${errorText(e)}`);
    }
  }

  private async reconnect(reason: string, mode: "read" | "activate" = "read"): Promise<void> {
    if (this.stopped || this.reconnecting) return;
    this.reconnecting = (async () => {
      this.conn = null;
      this.view.unbind();
      for (const [i, wait] of this.opts.backoffMs.entries()) {
        if (this.stopped) return;
        this.set("reconnecting", `${reason}; attempt ${i + 1}`);
        await new Promise((r) => setTimeout(r, wait));
        try {
          await this.connect(mode);
          return;
        } catch (e) {
          reason = errorText(e);
        }
      }
      this.set("failed", reason);
    })().finally(() => {
      this.reconnecting = null;
    });
    return this.reconnecting;
  }
}
