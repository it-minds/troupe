// The daemon on this computer: one socket, however many sessions.
//
// A worker pod is one session per socket, because the plane mints a token whose audience
// is that pod and that session. A daemon is the opposite: it is *this* person's machine,
// one token admits everything on it, and every session it holds is reachable over the
// connection that is already open. So this is a multiplexer — one `TroupeConnection`, a
// `SessionView` per open session, and an envelope handed to whichever view owns it.
//
// Nothing else about the protocol changes. `subscribe` replays the same way, a command
// is acknowledged rather than performed the same way, and the fold that turns events
// into a transcript is the same function. A second implementation of any of that for
// the local case is how the local case and the remote case start disagreeing.

import type { LocalSchedule, LocalSchedulePut, LocalScheduleRunNow, LocalSchedules } from "./schedules.js";
import { TroupeConnection, TroupeRpcError } from "./connection.js";
import { SessionView } from "./session.js";
import type { CallOptions, ConnectOptions, ConnectionHooks } from "./connection.js";
import type { Artifact, ArtifactAccess, ArtifactAccessChange, ArtifactAccessWaiting, ArtifactBlocked, ArtifactComment, ArtifactDetail, ArtifactFilter, ArtifactKind, ArtifactList, ArtifactNewLink, ArtifactOwner, ArtifactPersonShare, ArtifactShareRole, ArtifactState, ArtifactStateSaved, ArtifactText, ArtifactThread, ArtifactThumbnail, ArtifactTicket, ArtifactTransferTo, ArtifactUpload } from "./artifacts.js";
import { savedState, stateOf } from "./artifacts.js";
import type { AgentBroken, AgentCheck, AgentDefinition, AgentDeleted, AgentRow, AgentScope, AgentSkippedFile, AgentsChanged, AgentWritten } from "./agents.js";
import type { ConfigScope, ConfigSetParams, ModelConfig, ModelDiscovery, ModelsParams } from "./config.js";
import { remoteOffer, syncState } from "./fleet.js";
import type { FleetRow, FleetSource } from "./fleet.js";
import type { MemoryStatus, OwnMemory, OwnMemoryHistory, OwnMemorySaved } from "./instructions.js";
import type { MemoryDocument, MemoryPreview, MemorySaved } from "./admin.js";
import { renderEntries } from "./entries.js";
import type { MemoryEntry, MemoryInEffect } from "./entries.js";
import type { Invitee, InviteRole, Person, SealedRead } from "./invites.js";
import { knowsLifespans, lifespanOf } from "./lifespan.js";
import type { Lifespan } from "./lifespan.js";
import { knowsSensitive, sensitiveOf } from "./sensitive.js";
import type { MemoryBrief } from "./memory.js";
import type { OwnPlane } from "./own.js";
import type { OnboardApplied, OnboardPlan } from "./onboard.js";
import type { ProfileView } from "./profile.js";
import type { SetupAnswer, SetupFlow, SetupStepName } from "./setup.js";
import type { ConfigChanged, EventEnvelope, Principal, SessionCreateResult, ToolInvoke, TroupeEvent } from "./types.js";
import { ErrorCodes } from "./types.js";
import { errorText } from "./words.js";

/** `watch.get`: whether a workspace is watched, how, and by which session (troupe Decision 844). */
export interface WatchState {
  enabled: boolean;
  /** `native`, `poll`, or `off` when nothing watches. */
  backend: string;
  session_id: string | null;
}

/** What `daemon.json` says about the WebSocket the daemon serves for graphical clients. */
export interface DaemonEndpoint {
  transport: "ws";
  port: number;
  token: string;
}

/** Who this daemon says its user is. `linked` false means the operating system's. */
export interface DaemonIdentity {
  linked: boolean;
  subject?: string;
  display_name?: string | null;
  plane_url?: string | null;
  linked_at?: string | null;
  /** The plane's refusal of this daemon's version, as a sentence saying what to run. */
  update_required?: string;
  /**
   * The key the linked plane signs with, as this machine pinned it (#657), and the one it
   * offers instead where it has changed, which nothing it signs is taken by until accepted.
   * Absent from a daemon from before it, and for a plane that signs nothing.
   */
  plane_key?: PinnedPlaneKey;
}

/** A plane's signing key as this machine pinned it. */
export interface PinnedPlaneKey {
  plane_url: string;
  algorithm: string;
  public_key: string;
  fingerprint: string;
  pinned_at?: string;
  offered?: { algorithm: string; public_key: string; fingerprint: string; seen_at?: string };
}

/** What `daemon.stop` answers: stopping now, or why not (`embedded`, `at_work`, with which). */
export interface DaemonStop {
  stopping: boolean;
  reason?: "embedded" | "at_work" | string;
  at_work?: Array<{ id: string; workspace: string | null }>;
}

/** One session as the daemon's own `session.list` reports it. */
export interface DaemonSessionRow {
  id: string;
  /** What started it, where something did: `{kind: "schedule", schedule}` for a schedule on this computer. */
  origin?: { kind?: string; [k: string]: unknown } | null;
  workspace: string;
  branch: string | null;
  profile: string | null;
  state: string;
  status: string | null;
  tokens?: number;
  cost?: number;
  created_at: string | null;
  last_active_at: string | null;
  pinned?: boolean;
  /** Hidden from the session list and kept whole; listed only when `filter.archived` asks. Absent from a daemon before it. */
  archived?: boolean;
  /** `local` or `private`; absent from a daemon before 0.8.4, which listed every session as local. */
  kind?: string;
  /** How a private session's sealing stands here (`SyncState`); null for a local one. */
  sync?: string | null;
  /** The other device that holds a private session, where `sync` is `elsewhere`. */
  device?: string | null;
  owner?: string;
  pending_approvals?: number;
  pending_questions?: number;
  /** What happened while nobody was reading it (`Unseen`); absent from a daemon before #119. */
  unseen?: FleetRow["unseen"];
  /** How the root's last turn failed (`agent_failed`, Decision 727); absent from a daemon before 0.7.1. */
  failed?: { reason: string; detail?: string | null } | null;
  /** How long it lasts (troupe #1209); absent from a daemon before lifespans, whose every session is normal. */
  lifespan?: string | null;
  /** When a throwaway session on this computer is erased if nothing keeps it; null for any other. */
  erases_at?: string | null;
  [k: string]: unknown;
}

/** What `session.claim` answers: the plane's row as it now stands, and how sealing stands here. */
export interface ClaimResult {
  session_id: string;
  device: string;
  epoch: number;
  sync: string;
  /**
   * Where this computer's own copy was kept when the plane's was restored over it (troupe
   * #1052); null where nothing had diverged. Absent from a daemon before it.
   */
  aside?: string | null;
}

export interface Worktree {
  path: string;
  branch: string | null;
  session_id: string | null;
  /**
   * Whether it has uncommitted or untracked files: null for a tree the daemon's listing had
   * no time left to look at, and absent from a listing asked without the trees' status.
   */
  dirty?: boolean | null;
  /** Whether the daemon read the tree's status (troupe #650); a daemon from before it read every one. */
  checked?: boolean;
}

export interface RecentWorkspace {
  path: string;
  last_used_at: string | null;
  sessions: number;
}

/**
 * Which file a server or a skill came from (troupe-remote Decision 700). `session` is one a
 * session still runs that no file names. A skill may also come from an `.agents/skills`
 * (troupe Decision 822): `user_agents` is `~/.agents/skills`, `agents` the repository's;
 * both are read where they are and never written.
 */
export type SourceLayer = "config" | "user" | "workspace" | "session" | "agents" | "user_agents";
/** Which layer a write goes to: the user's files, or a workspace's `.troupe/`. */
export type SourceScope = "user" | "workspace";

/** One MCP server as `mcp.list` reports it. `env` is the names of its variables; the values never leave the daemon. */
export interface LocalServer {
  name: string;
  layer: SourceLayer;
  source: string | null;
  /** From a file the layer links rather than its own: read from there each time. */
  linked?: boolean;
  transport?: "stdio" | "http";
  command?: string | null;
  args?: string[];
  url?: string | null;
  cd?: string | null;
  /** Its environment's variables and its headers, by name: the daemon never sends a value. */
  env?: string[];
  headers?: string[];
  /** Which of those the keychain keeps, and which want a value they do not have yet. */
  secrets?: string[];
  missing?: string[];
  permission?: "ask" | "auto";
  /** How long its tools are waited for at the start. */
  timeout_ms?: number | null;
  /** `files` for where your organisation keeps files, and which of its tools save one (all of them when absent). */
  stores?: "files" | null;
  files?: string[] | null;
  /** `outside_text` where its tools return text someone outside your session wrote, and which of them (all when absent). */
  returns?: "outside_text" | null;
  outside_text?: string[] | null;
  disabled?: boolean;
  /** Why the daemon will not start it: an unset `{env:VAR}`, or no transport. */
  refused?: string | null;
  /** For a workspace-level server: whether somebody has approved it there. */
  trust?: "trusted" | "pending" | null;
  /** A server that wants you signed in (troupe-remote Decision 741): what its entry says about the sign-in. */
  oauth?: { client_id?: string; scopes?: string[] | null; issuer?: string; redirect_uri?: string; resource?: false } | null;
  /** How your sign-in to it stands, never a token; null for a server that takes none. */
  auth?: ServerAuth | null;
  /** From the session named in the call, or from a check; null when nothing has run it. `sign_in` waits for yours. */
  state: string | null;
  tools: string[];
  /** Each tool as its server describes it, from a check or the session. */
  about?: ToolAbout[];
  error: string | null;
}

/**
 * Your sign-in to a server that wants you (troupe-remote Decision 741). `signing_in`
 * while a browser is out, `expired` when it ran out or was refused and you sign in
 * again; `account` is whose it is, when the provider said; `error` why the last
 * attempt failed; `step_up` a scope the server asked for that the sign-in does not
 * carry, which the next sign-in asks for.
 */
export interface ServerAuth {
  state: "signed_out" | "signing_in" | "signed_in" | "expired";
  account: string | null;
  error: string | null;
  step_up?: string | null;
}

/**
 * What signing out told the provider: `revoked`; `failed`,
 * with why, when it refused, did not answer or could not be reached; `unsupported` when it
 * offers no revocation; `none` when nothing was held. The sign-in is forgotten on this
 * computer whichever it is.
 */
export interface Revocation {
  state: "revoked" | "failed" | "unsupported" | "none";
  reason?: string | null;
}

/** What `mcp.sign_out` answers for one server. */
export interface SignedOut {
  server: string;
  auth: ServerAuth | null;
  revocation: Revocation;
}

/** A revocation in the words the terminal's `/mcp` page and `troupe logout` use. */
export function revocationText(revocation: Revocation | null | undefined): string {
  switch (revocation?.state) {
    case "revoked":
      return "the provider revoked the sign-in";
    case "failed":
      return `the provider was not told${revocation.reason ? ` (${revocation.reason})` : ""}, so the sign-in stays good there until it runs out`;
    case "unsupported":
      return "the provider offers no way to revoke it, so the sign-in stays good there until it runs out";
    default:
      return "nothing was held to revoke";
  }
}

/** What `mcp.sign_in` answers: the URL to open, where the browser comes back to, and when the daemon stops waiting. */
export interface SignInStarted {
  server: string;
  url: string;
  redirect_uri: string;
  expires_at: string;
}

/** One of your server's tools as `mcp.tools` lists it: what a session is given to call it by. */
export interface ServerTool {
  name: string;
  description: string;
  schema: Record<string, unknown>;
  /** Where your organisation keeps files, as the server's entry says (`stores: files`). */
  files?: boolean;
  /** `outside_text` where the server's entry says this tool returns text someone outside your session wrote (`returns: outside_text`). */
  returns?: "outside_text";
  /** What the server says of the tool for a person: its title, its own description, and whether it only reads. */
  title?: string | null;
  summary?: string | null;
  read_only?: boolean;
}

/** A tool as a check or a session describes it for a person, from what its server says. */
export interface ToolAbout {
  name: string;
  title: string | null;
  summary: string | null;
  /** The server's `readOnlyHint`: its word, not a guarantee. */
  read_only: boolean;
}

/** A directory of skills another tool keeps on this computer, as `skills.discover` finds it. */
export interface FoundSkills {
  app: string;
  /** Shown as a person writes it on this platform. */
  dir: string;
  /** The path to give `skills.add`. */
  from: string;
  /** The layer it would come into: yours, or the workspace's for one in the repository. */
  scope: SourceScope;
  /** `linked` where a layer reads it already, `copied` where it has every skill in it. */
  state: "available" | "linked" | "copied";
  skills: Array<{ name: string; description: string }>;
}

/**
 * What `mcp.tools` answers (troupe Decision 748): the server asked for its tools with your
 * sign-in, outside any session. `state` is `ready`, `sign_in` while it waits for yours, or
 * `error`, as a check says it.
 */
export interface ServerTools {
  server: string;
  state: string;
  error: string | null;
  tools: ServerTool[];
}

/** What `mcp.call` answers: the tool's answer as a session's model reads it, never a token. */
export interface ServerToolResult {
  server: string;
  tool: string;
  content: string;
}

/** One skill as `skills.list` reports it. */
export interface LocalSkill {
  name: string;
  description: string;
  layer: SourceLayer;
  source: string;
  dir: string;
  linked: boolean;
}

/**
 * A skill the layers hold and do not offer, as `skills.list`'s `skipped` says it (troupe
 * Decision 822): `skipped` when a nearer layer has its name, or its folder's name is not
 * one a skill may have; `outside` when it is outside its edge and was not read. `reason`
 * says which, in words. An `.agents/skills` linked out whole is one entry with no name.
 */
export interface SkippedSkill {
  name: string | null;
  layer: SourceLayer;
  source: string;
  dir: string;
  linked: boolean;
  status: "skipped" | "outside";
  reason: string;
}

/** What `mcp.add` and `skills.add` answer for a file or a directory brought in. */
export interface ImportResult {
  path: string;
  from: string;
  added: string[];
  skipped: Array<{ name: string; reason: string }>;
  warnings?: string[];
  linked: boolean;
}

export interface RemoveResult {
  path: string;
  removed: string[];
}

export interface ScopedParams {
  scope?: SourceScope;
  workspace?: string;
}

export interface CreateLocalParams {
  workspace: string;
  profile?: string;
  prompt?: string;
  /** `auto` branches when the workspace already has a live session. */
  worktree?: "auto" | "never" | "always";
  /** Only what a client may choose: `auto_approve`, `watch`, `profile`, `full_send`. */
  config?: Record<string, unknown>;
  /**
   * A private session: sealed under the person's own key to the plane the daemon is linked
   * at, with the plane token the signed-in client hands it (`linkIdentity`). A daemon that
   * cannot seal yet makes the session anyway, and says `syncing: false`.
   */
  private?: boolean;
  /** The session this one is a branch of, as the librarian is of the session that started it. */
  parent?: string;
  /** What the person calls it: trimmed, at most 200 bytes. Absent, it lists by its workspace. */
  title?: string;
  /** How long it lasts; absent is normal. Sent only to a daemon whose `initialize` says `lifespans`. */
  lifespan?: Lifespan;
}

export interface DaemonHooks {
  onClose?: (reason: string) => void;
  /**
   * A socket is open: the first, or one dialled again after the last one dropped, at the
   * endpoint it reached. Whatever said "not answering" when the socket closed hears here
   * that the daemon answers again.
   */
  onOpen?: (endpoint: DaemonEndpoint) => void;
  /**
   * Where the daemon says it is now, read before dialling again after a socket dropped or
   * a dial failed. A daemon that restarts publishes a new port and a new token — the
   * kernel picks the one and the other is random — so the pair this client was made with
   * names nothing once it has. Null, or a read that fails, keeps the pair it has. A desktop
   * shell reads `daemon.json`; a browser was told by hand, has nothing to read, and dials
   * where it was told.
   */
  locate?: () => Promise<DaemonEndpoint | null>;
  /** A tool the client is hosting. Registered per session through `tools.register`. */
  onToolInvoke?: (invoke: ToolInvoke) => Promise<unknown>;
  /**
   * Whether the app is in *Local only*, asked at every dial: said in `initialize`'s
   * `client_info.local_only`, so the daemon makes no plane call for the sessions this app
   * runs, from the first request on a socket. A change while connected is `setLocalOnly`.
   */
  localOnly?: () => boolean;
}

/** Somebody watching one session's events alongside its view's owner. */
type Listener = (e: TroupeEvent) => void;

/** `ws://127.0.0.1:<port>/v1/socket` — loopback, never a name that could resolve away. */
export function daemonUrl(endpoint: Pick<DaemonEndpoint, "port">): string {
  return `ws://127.0.0.1:${endpoint.port}/v1/socket`;
}

/**
 * One connection to the local daemon, with the sessions open on it.
 *
 * Views are registered rather than owning their own socket, and an envelope is offered
 * to each until one claims it. That is the same routing `SessionView.handle` does on a
 * worker socket; there is simply more than one candidate here.
 */
export class DaemonClient implements OwnPlane {
  private at: DaemonEndpoint;
  // Whether the next dial follows a socket that dropped or a dial that failed, and so
  // reads where the daemon is before it goes.
  private lost = false;
  private conn: TroupeConnection | null = null;
  private readonly views = new Map<string, SessionView>();
  // Sessions whose `open` is between dialling and subscribing. A second `open` for the
  // same session during that window joins the first rather than making a second view:
  // two views for one session would each claim the envelope first, and the one that
  // lost would never see an event — which is a transcript that silently stops.
  private readonly openingViews = new Map<string, Promise<SessionView>>();
  // How many callers hold each open session. A screen and a file pane, or one screen
  // mounted twice by a framework that does that, share one view — and the view goes
  // when the last of them lets go, not when the first does. Without this the first
  // `close` unsubscribed a view somebody else was still reading, and what they read
  // from then on was nothing.
  private readonly holders = new Map<string, number>();
  // The listeners handed to `open`, per session, each with how to stop it: null while its
  // view is still being made, and the listener waits to be attached before `subscribe`.
  private readonly listening = new Map<string, Map<Listener, (() => void) | null>>();
  // Who hears `config.changed`, across every socket this client dials.
  private readonly configListeners = new Set<(c: ConfigChanged) => void>();
  // Who hears `agents.changed`, the same way.
  private readonly agentListeners = new Set<(c: AgentsChanged) => void>();
  // Who hears `schedules.changed`, the same way.
  private readonly scheduleListeners = new Set<() => void>();
  private readonly hooks: DaemonHooks;
  private opening: Promise<TroupeConnection> | null = null;

  constructor(endpoint: DaemonEndpoint, hooks: DaemonHooks = {}) {
    this.at = endpoint;
    this.hooks = hooks;
  }

  /** Where the daemon is: where this client was told, or where `locate` last found it. */
  get endpoint(): DaemonEndpoint {
    return this.at;
  }

  get connected(): boolean {
    return this.conn !== null;
  }

  /**
   * What this daemon says it can do, from its own `initialize`.
   *
   * Asked rather than assumed, because a client and a daemon are updated separately and
   * a control for something the daemon has never heard of is worse than no control: it
   * looks like a setting that did not take. `private_sessions` is the one that matters
   * here — sealing a session under the person's own key is server work, and until a
   * daemon reports it the GUI does not offer it.
   */
  get capabilities(): Record<string, unknown> {
    return (this.conn?.hello.capabilities ?? {}) as Record<string, unknown>;
  }

  get supportsPrivateSessions(): boolean {
    return Boolean(this.capabilities["private_sessions"]);
  }

  /**
   * Who the daemon admitted this connection as, from its own `initialize`: the operating
   * system's user as `local:<name>`, or the linked account's subject. Null until the
   * socket is open.
   *
   * It is what "you" means on this computer. A person with no plane has no other name,
   * and a transcript that cannot tell their own words from somebody else's is the first
   * thing that looks wrong.
   */
  get principal(): Principal | null {
    return this.conn?.hello.principal ?? null;
  }

  /** The version the daemon gave at its own `initialize`; null until the socket is open. */
  get serverVersion(): string | null {
    const version = this.conn?.hello.server_info?.version;
    return typeof version === "string" && version.length > 0 ? version : null;
  }

  /** The open socket, dialling it if this is the first caller. Concurrent calls share one dial. */
  async connection(opts: Partial<ConnectOptions> = {}): Promise<TroupeConnection> {
    if (this.conn) return this.conn;
    if (this.opening) return this.opening;

    const hooks: ConnectionHooks = {
      onEvent: (envelope) => this.route(envelope),
      // `resync_required` names the topic, not the session — a subscription is the
      // thing that lost its place. `session:<id>` is how a session's topic is spelled.
      onResyncRequired: (r) => {
        const view = this.views.get(r.topic.replace(/^session:/, ""));
        void view?.resubscribe().catch(() => undefined);
      },
      onClose: (reason) => {
        this.conn = null;
        this.lost = true;
        for (const view of this.views.values()) view.unbind();
        this.hooks.onClose?.(reason);
      },
      onConfigChanged: (changed) => {
        for (const listener of this.configListeners) listener(changed);
      },
      onAgentsChanged: (changed) => {
        for (const listener of this.agentListeners) listener(changed);
      },
      onNotification: (method) => {
        if (method === "schedules.changed") for (const listener of this.scheduleListeners) listener();
      },
      ...(this.hooks.onToolInvoke ? { onToolInvoke: this.hooks.onToolInvoke } : {}),
    };

    this.opening = this.dial(hooks, opts)
      .then((conn) => {
        this.conn = conn;
        this.lost = false;
        // A view here was open when the last socket dropped, and its subscription went with
        // that socket. It carries on from its cursor, so the daemon replays what it missed
        // with no gap and no duplicate; one that fails waits for the next socket, and one
        // closed meanwhile is let go again.
        for (const view of this.views.values()) {
          view.bind(conn);
          void view
            .resubscribe()
            .then(() => (this.views.get(view.sessionId) === view ? undefined : view.unsubscribe()))
            .catch(() => undefined);
        }
        this.hooks.onOpen?.(this.at);
        return conn;
      })
      .finally(() => {
        this.opening = null;
      });

    return this.opening;
  }

  /**
   * Dial the daemon: where it was, or, after a socket that dropped or a dial that failed,
   * where it says it is now. A dial that fails leaves the next one to read again.
   */
  private async dial(hooks: ConnectionHooks, opts: Partial<ConnectOptions>): Promise<TroupeConnection> {
    if (this.lost && this.hooks.locate) {
      const found = await this.hooks.locate().catch(() => null);
      if (found) this.at = found;
    }
    try {
      return await TroupeConnection.open(
        {
          url: daemonUrl(this.at),
          token: this.at.token,
          clientInfo: { name: "troupe-gui", version: "1", ...(this.hooks.localOnly?.() ? { local_only: true } : {}) },
          // Tools only when something is actually hosting them: a client that says it can
          // serve `tool.invoke` and then answers `method_not_found` is worse than one that
          // never offered.
          capabilities: { blobs: true, ...(this.hooks.onToolInvoke ? { tools: true } : {}) },
          ...opts,
        },
        hooks,
      );
    } catch (e) {
      this.lost = true;
      throw e;
    }
  }

  private route(envelope: EventEnvelope): void {
    for (const view of this.views.values()) if (view.handle(envelope)) return;
  }

  /**
   * Open a session on this daemon, subscribing from the beginning.
   *
   * The view is registered before `subscribe` is sent, so an event that arrives while
   * the subscription is being acknowledged is folded rather than dropped. A second
   * caller joins the same view — its `hooks` are not installed, since the view already
   * has an owner — and each caller owes one `close`.
   *
   * `listener` watches alongside whoever owns the view, and is attached before anything
   * is sent: the replay can arrive in the same read as `subscribe`'s answer, before this
   * resolves, and a caller that listened only once it had the view would miss the whole
   * history. It is given back to `close`. A caller that joins a view already open hears
   * from then on.
   *
   * An open that fails, refused or cut off, fails for everybody who joined it, and leaves
   * nothing behind: no view for the next `open` to find unsubscribed, and no holder who
   * owes a `close`.
   *
   * `fromCheckpoint` opens it from its latest checkpoint where the daemon keeps them
   * (`SessionView.fromCheckpoint`); the first opener's word is the view's.
   */
  async open(
    sessionId: string,
    hooks: ConstructorParameters<typeof SessionView>[2] = {},
    listener?: Listener,
    opts: { fromCheckpoint?: boolean } = {},
  ): Promise<SessionView> {
    this.holders.set(sessionId, (this.holders.get(sessionId) ?? 0) + 1);
    const existing = this.views.get(sessionId);
    if (listener) this.listenersOf(sessionId).set(listener, existing ? existing.listen(listener) : null);
    // Joined while it is still subscribing, rather than handed a view that may never be.
    const pending = this.openingViews.get(sessionId);
    try {
      return await (pending ?? existing ?? this.subscribeView(sessionId, hooks, opts.fromCheckpoint === true));
    } catch (e) {
      await this.close(sessionId, listener);
      throw e;
    }
  }

  private subscribeView(sessionId: string, hooks: ConstructorParameters<typeof SessionView>[2], fromCheckpoint: boolean): Promise<SessionView> {
    const opening = (async () => {
      const conn = await this.connection();
      const view = new SessionView(conn, sessionId, hooks);
      view.fromCheckpoint = fromCheckpoint;
      // Everybody who asked while the socket was being dialled, before the first event.
      const listeners = this.listenersOf(sessionId);
      for (const [l, stop] of listeners) if (!stop) listeners.set(l, view.listen(l));
      this.views.set(sessionId, view);
      try {
        await view.subscribe(0);
      } catch (e) {
        if (this.views.get(sessionId) === view) this.views.delete(sessionId);
        throw e;
      }
      return view;
    })().finally(() => this.openingViews.delete(sessionId));

    this.openingViews.set(sessionId, opening);
    return opening;
  }

  private listenersOf(sessionId: string): Map<Listener, (() => void) | null> {
    const found = this.listening.get(sessionId);
    if (found) return found;
    const made = new Map<Listener, (() => void) | null>();
    this.listening.set(sessionId, made);
    return made;
  }

  /**
   * Let go of a session, and stop `listener` if `open` was given one. The view is
   * unsubscribed when the last holder does; the socket stays, because other sessions
   * are on it.
   */
  async close(sessionId: string, listener?: Listener): Promise<void> {
    if (listener) {
      this.listening.get(sessionId)?.get(listener)?.();
      this.listening.get(sessionId)?.delete(listener);
    }
    const left = (this.holders.get(sessionId) ?? 1) - 1;
    if (left > 0) {
      this.holders.set(sessionId, left);
      return;
    }
    this.holders.delete(sessionId);
    this.listening.delete(sessionId);
    const view = this.views.get(sessionId);
    if (!view) return;
    this.views.delete(sessionId);
    if (this.conn) await view.unsubscribe().catch(() => undefined);
  }

  /** How many callers currently hold a session open. For tests. */
  holdersOf(sessionId: string): number {
    return this.holders.get(sessionId) ?? 0;
  }

  /** Let the socket go. Called when the daemon is forgotten, not when a session closes. */
  disconnect(): void {
    this.views.clear();
    this.holders.clear();
    this.listening.clear();
    this.conn?.close();
    this.conn = null;
  }

  private async call<T>(method: string, params: Record<string, unknown> = {}, opts: CallOptions = {}): Promise<T> {
    const conn = await this.connection();
    return conn.call<T>(method, params, opts);
  }

  private async command<T>(method: string, params: Record<string, unknown> = {}, opts: CallOptions = {}): Promise<T> {
    const conn = await this.connection();
    return conn.call<T>(method, { command_id: conn.nextCommandId(), ...params }, opts);
  }

  identity(): Promise<DaemonIdentity> {
    return this.call<DaemonIdentity>("identity.get");
  }

  /**
   * Tell the daemon who is using it.
   *
   * Not authentication — the socket's token already admitted the caller. It is a label,
   * so that what happens here is recorded under a name that means something off this
   * machine, which is what a private session synced to a plane needs.
   *
   * `plane_token` is the one part that is not a label: the daemon signs nobody in, and
   * registers and seals a private session with the token it is handed here. It holds it
   * in memory and in no answer, so a client signed in hands it over again when its token
   * is renewed and when the daemon has restarted (issue #365).
   */
  linkIdentity(identity: { subject: string; display_name?: string; plane_url?: string; plane_token?: string }, opts: CallOptions = {}): Promise<DaemonIdentity> {
    return this.command<DaemonIdentity>("identity.link", { ...identity }, opts);
  }

  unlinkIdentity(): Promise<DaemonIdentity> {
    return this.command<DaemonIdentity>("identity.unlink");
  }

  /**
   * Take back the plane token handed over with `linkIdentity`, when the person signs out
   * here. The daemon lets go of it where it is that person's at that plane, and seals
   * nothing until a client links it with a token again; the label stays (issue #381).
   */
  signOutIdentity(params: { plane_url: string; subject?: string }): Promise<{ signed_out: boolean }> {
    return this.command("identity.sign_out", { ...params });
  }

  /**
   * Accept the key the linked plane now signs with in place of the one pinned, by the
   * fingerprint its person was shown (#657). Answers the key as now pinned.
   */
  acceptPlaneKey(params: { fingerprint: string; plane_url?: string }): Promise<{ plane_key?: PinnedPlaneKey }> {
    return this.command("identity.accept_plane_key", { ...params });
  }

  /**
   * Ask the daemon to stop between turns, so an update can replace its release (`daemon.stop`,
   * Decision 865): it stops when no session has a turn at work and otherwise names the ones
   * that do, to be asked again; one a terminal runs inside itself says so and stays. Every
   * client's connection ends when it stops.
   */
  stopBetweenTurns(): Promise<DaemonStop> {
    return this.call<DaemonStop>("daemon.stop");
  }

  listSessions(filter: Record<string, unknown> = {}): Promise<{ sessions: DaemonSessionRow[] }> {
    return this.call("session.list", { filter });
  }

  createSession(params: CreateLocalParams, opts: CallOptions = {}): Promise<SessionCreateResult> {
    return this.command<SessionCreateResult>("session.create", { ...params }, opts);
  }

  /**
   * Hide a session from the session list, keeping it whole; a running one is put to sleep
   * first. Activity does not bring it back; only `unarchiveSession` does.
   */
  archiveSession(sessionId: string): Promise<{ session_id: string; state?: string; archived: boolean }> {
    return this.command("session.archive", { session_id: sessionId });
  }

  /** Put an archived session back in the session list. */
  unarchiveSession(sessionId: string): Promise<{ session_id: string; archived: boolean }> {
    return this.command("session.unarchive", { session_id: sessionId });
  }

  eraseSession(sessionId: string): Promise<unknown> {
    return this.command("session.erase", { session_id: sessionId });
  }

  /**
   * Take a private session another device sealed last over on this computer (troupe
   * Decision 785): the daemon claims it at the plane and seals it from here. Refused with
   * `conflict` where the other device sealed events this computer's copy does not hold.
   */
  claimSession(sessionId: string, opts: { restore?: boolean } = {}): Promise<ClaimResult> {
    return this.command<ClaimResult>("session.claim", opts.restore ? { session_id: sessionId, restore: true } : { session_id: sessionId });
  }

  /**
   * Invite a person, by name or email, into a private session sealed on this computer
   * (troupe #765): the daemon puts the session's key in their own slot at the key manager
   * and tells the plane where. A pod session is invited at the plane (`PlaneClient.inviteToSession`).
   */
  inviteSession(sessionId: string, person: string, role: InviteRole): Promise<{ session_id: string; invite: Invitee }> {
    return this.command("session.invite", { session_id: sessionId, person, role });
  }

  /** Take an invitation into a private session back, and seal what follows under a key they never get. */
  uninviteSession(sessionId: string, person: string): Promise<{ session_id: string; subject: string; rekey_due: boolean }> {
    return this.command("session.uninvite", { session_id: sessionId, person });
  }

  /** Whom a private session is shared with by name, as the plane says. */
  sessionInvites(sessionId: string): Promise<{ session_id: string; invites: Invitee[] }> {
    return this.call("session.invites", { session_id: sessionId });
  }

  /**
   * A private session somebody invited this computer's person into, read from the plane's
   * sealed copy with the keys in their own slot: its events after `afterSeq`. Nothing of it
   * is kept on this computer.
   */
  readSealed(sessionId: string, afterSeq = 0): Promise<SealedRead> {
    return this.call<SealedRead>("session.read_sealed", { session_id: sessionId, after_seq: afterSeq });
  }

  /**
   * Offer a session to the plane this computer is signed in to, so its person, and the
   * people named in `share`, can steer it from another device (troupe #58).
   * Offering again replaces the share. A private session is refused. The answer is what
   * the session's row then says of it.
   */
  offerRemote(
    sessionId: string,
    share: Array<{ person: string; role: "observe" | "control" }> = [],
    consent?: "private",
  ): Promise<{ session_id: string; remote: unknown }> {
    return this.command("remote.offer", { session_id: sessionId, share, ...(consent ? { consent } : {}) });
  }

  /** Take an offer back: every view of the session from another device ends at once. */
  withdrawRemote(sessionId: string): Promise<{ session_id: string; remote: null }> {
    return this.command("remote.withdraw", { session_id: sessionId });
  }

  /** Name a session on this computer, or take its name off with an empty title (`session.title.set`). */
  setSessionTitle(sessionId: string, title: string): Promise<{ session_id: string; title: string | null }> {
    return this.command("session.title.set", { session_id: sessionId, title });
  }

  /** How long a session on this computer lasts (`session.lifespan.set`); the mark is a file beside its log, as a pin's is. */
  setSessionLifespan(sessionId: string, lifespan: Lifespan): Promise<{ session_id: string; lifespan: Lifespan; erases_at: string | null }> {
    return this.command("session.lifespan.set", { session_id: sessionId, lifespan });
  }

  /** Whether this daemon takes `lifespan` at `session.create` and `session.lifespan.set`, from its own `initialize`. */
  get supportsLifespans(): boolean {
    return knowsLifespans(this.capabilities);
  }

  /**
   * Mark a session on this computer sensitive by hand (`session.sensitive.set`, troupe
   * #1239): one-way, nothing clears it. The answer is the session's row, its mark on it.
   */
  setSessionSensitive(sessionId: string): Promise<DaemonSessionRow> {
    return this.command("session.sensitive.set", { session_id: sessionId, sensitive: true });
  }

  /** Whether this daemon marks its sessions sensitive (`session.sensitive.set`, a row's `sensitive`), from its own `initialize`. */
  get supportsSensitive(): boolean {
    return knowsSensitive(this.capabilities);
  }

  /** Keep a session at the top of the session list (`session.pin`), or let it go; the mark outlives the session's sleep. */
  pinSession(sessionId: string, pinned: boolean): Promise<{ session_id: string; pinned: boolean }> {
    return this.command(pinned ? "session.pin" : "session.unpin", { session_id: sessionId });
  }

  recentWorkspaces(): Promise<{ workspaces: RecentWorkspace[] }> {
    return this.call("workspace.recent");
  }

  /**
   * The worktrees of a workspace's repository, or of every live session's with none named.
   * `status: false` asks for the trees alone, without reading how each stands, which in a
   * repository of many worktrees is what takes the time (troupe #650).
   */
  worktrees(workspace?: string, opts: { status?: boolean } = {}): Promise<{ worktrees: Worktree[] }> {
    return this.call("worktree.list", { ...(workspace ? { workspace } : {}), ...(opts.status === false ? { status: false } : {}) });
  }

  removeWorktree(path: string, force = false): Promise<unknown> {
    return this.command("worktree.remove", { path, force });
  }

  /** Watch mode is exclusive per workspace; a second session on it answers `conflict`. */
  setWatch(workspace: string, enabled: boolean): Promise<{ enabled: boolean; backend?: string }> {
    return this.command("watch.set", { workspace, enabled });
  }

  /**
   * Whether a workspace is watched, by `native` or `poll`, and by which session (troupe
   * Decision 844): `backend` `off` and a null `session_id` when none. What a control shows,
   * rather than what it last set; the watching session's `watch_changed` says each change.
   */
  getWatch(workspace: string): Promise<WatchState> {
    return this.call<WatchState>("watch.get", { workspace });
  }

  /**
   * The model settings in effect, and the file they come from.
   *
   * `workspace` asks as a session in that directory would see them, which is what
   * surfaces a project's own settings file as an override.
   */
  modelConfig(workspace?: string): Promise<ModelConfig> {
    return this.call<ModelConfig>("config.get", workspace ? { workspace } : {});
  }

  /**
   * Ask a provider which models it offers, with settings that need not be saved yet.
   *
   * A query rather than a command — nothing changes — but it is `admin` all the same,
   * because it spends the key it is handed on a request to somebody else's server.
   */
  discoverModels(params: ModelsParams = {}, opts: CallOptions = {}): Promise<ModelDiscovery> {
    return this.call<ModelDiscovery>("config.models", { ...params }, opts);
  }

  /** Write the model settings. The next session reads them; nothing has to restart. */
  setModelConfig(params: ConfigSetParams, opts: CallOptions = {}): Promise<ModelConfig> {
    return this.command<ModelConfig>("config.set", { ...params }, opts);
  }

  /**
   * Write one setting into the file of `scope` (troupe #57) — the user's own unless told
   * otherwise — and answer what `config.get` now says, with `written`. `null` takes the
   * key out of that file. The daemon refuses a key that scope may not set. Ask only a
   * daemon that `servesKeys`: an older one would read this as the model panel's save.
   */
  setSetting(key: string, value: unknown, scope: ConfigScope = "user", workspace?: string, opts: CallOptions = {}): Promise<ModelConfig> {
    return this.command<ModelConfig>("config.set", { key, value, scope, ...(workspace ? { workspace } : {}) }, opts);
  }

  /**
   * Hear `config.changed`: a settings file the daemon writes changed, from this client or
   * another (troupe #57), so a screen shows what the terminal set. Returns the function
   * that stops listening. Heard while a socket is open, which every call opens.
   */
  onConfigChanged(listener: (changed: ConfigChanged) => void): () => void {
    this.configListeners.add(listener);
    return () => void this.configListeners.delete(listener);
  }

  /**
   * The first run's questions, as far as they have been answered (troupe Decision 705).
   *
   * The daemon holds the flow, so a screen that closes and reopens finds the answers
   * still there, and the key typed at one step is written at a later one without ever
   * coming back here.
   */
  setup(opts: CallOptions = {}): Promise<SetupFlow> {
    return this.call<SetupFlow>("setup.get", {}, opts);
  }

  /** Answer one step; the answer is the flow one step on. `admin`: it may send a key to a provider and write the settings. */
  answerSetup(step: SetupStepName, answer: SetupAnswer, opts: CallOptions = {}): Promise<SetupFlow> {
    return this.command<SetupFlow>("setup.answer", { step, answer }, opts);
  }

  /**
   * Offer a tool that runs on this computer to one session.
   *
   * Answered with a consent challenge the first time: the daemon will not let a client
   * put a tool in front of an agent until a person has confirmed the exact words it
   * sends back. Registering is `control`, because it is steering the session.
   */
  registerTools(sessionId: string, tools: unknown[], consent?: { challenge: string; confirmed_by?: string }): Promise<unknown> {
    return this.command("tools.register", { session_id: sessionId, tools, ...(consent ? { consent } : {}) });
  }

  /** Take back the tools named, by the names they were offered under; all of this client's when none are named. */
  unregisterTools(sessionId: string, names?: string[]): Promise<unknown> {
    return this.command("tools.unregister", { session_id: sessionId, ...(names ? { tools: names } : {}) });
  }

  /**
   * Your own MCP servers, from the daemon's layers (troupe-remote Decision 700).
   *
   * With a `workspace`, its `.troupe/mcp.json` is read over your own file; with a
   * `session_id`, each server carries the state it has in that session.
   */
  listServers(opts: { workspace?: string; session_id?: string } = {}): Promise<{ servers: LocalServer[]; warnings: string[] }> {
    return this.call("mcp.list", { ...opts });
  }

  /** Bring another tool's `.mcp.json` in: copied into the layer's file, or read in place with `link`. */
  importServers(params: ScopedParams & { from: string; link?: boolean }): Promise<ImportResult> {
    return this.command<ImportResult>("mcp.add", { ...params });
  }

  /** Write one server, merged onto what the layer has under that name: `{ disabled: true }` alone turns one off. */
  writeServer(params: ScopedParams & { name: string; server: Record<string, unknown> }): Promise<{ name: string; path: string; entry: Record<string, unknown>; warnings: string[] }> {
    return this.command("mcp.add", { ...params });
  }

  /** Take a server out of its file, or unlink a linked file with `include`. */
  removeServer(params: ScopedParams & ({ name: string } | { include: string })): Promise<RemoveResult> {
    return this.command<RemoveResult>("mcp.remove", { ...params });
  }

  /**
   * Try a server. In a session it is read again from its files and started, which is
   * also how one that died is brought back; otherwise it is run once and stopped.
   * `admin`, as it runs a command on this computer.
   */
  checkServer(params: { session_id?: string; workspace?: string; name: string; server?: Record<string, unknown> }): Promise<{ server: LocalServer }> {
    return this.call("mcp.check", { ...params });
  }

  /**
   * Sign in to a server that wants you (troupe-remote Decision 741). The daemon runs the
   * sign-in and listens for the browser on its own machine; open `url` there, and read
   * how it stands from `listServers`' `auth`. A session waiting for it carries on once
   * it lands.
   */
  signInServer(params: { name: string; workspace?: string; session_id?: string }): Promise<SignInStarted> {
    return this.command<SignInStarted>("mcp.sign_in", { ...params });
  }

  /** Forget your sign-in to a server on this computer, and say what the provider was told (`revocation`). */
  signOutServer(params: { name: string; workspace?: string; session_id?: string }): Promise<SignedOut> {
    return this.command<SignedOut>("mcp.sign_out", { ...params });
  }

  /**
   * A server's tools, asked with your sign-in outside any session (troupe Decision 748):
   * what a session on a pod is offered of it. `admin`, since the asking goes out as you.
   */
  serverTools(params: { name: string; workspace?: string }): Promise<ServerTools> {
    return this.call<ServerTools>("mcp.tools", { ...params });
  }

  /**
   * Call one of a server's tools with your sign-in, outside any session: how a pod's
   * `tool.invoke` for a server you offered it is served. The daemon makes the call and the
   * token stays there. `command_id` names the call, so one the pod sends again after a
   * drop is answered from the first rather than made twice.
   */
  callServerTool(params: { name: string; tool: string; arguments: Record<string, unknown>; command_id: string }): Promise<ServerToolResult> {
    return this.command<ServerToolResult>("mcp.call", { ...params });
  }

  /** Every skill the layers offer, and beside them the ones they hold and do not offer, with why (`skipped`; a daemon before 0.9.3 says none). */
  listSkills(workspace?: string): Promise<{ skills: LocalSkill[]; skipped?: SkippedSkill[] }> {
    return this.call("skills.list", workspace ? { workspace } : {});
  }

  /** The directories of skills other tools keep on this computer, and whether each is in already. */
  discoverSkills(workspace?: string): Promise<{ found: FoundSkills[] }> {
    return this.call("skills.discover", workspace ? { workspace } : {});
  }

  /**
   * Keep a value one of your servers needs in this computer's keychain, and write a
   * `{secret:…}` reference to it into the entry: never the value. `null` forgets it and
   * takes the key out. `field` is `env` (a variable) or `headers`.
   */
  setServerSecret(params: ScopedParams & { name: string; key: string; field?: "env" | "headers"; value: string | null }): Promise<{ name: string; key: string; field: string; state: "set" | "removed"; path: string }> {
    return this.command("mcp.secret", { ...params });
  }

  /** Bring a directory of skills in, such as `~/.claude/skills`: copied, or read in place with `link`. */
  importSkills(params: ScopedParams & { from: string; link?: boolean }): Promise<ImportResult> {
    return this.command<ImportResult>("skills.add", { ...params });
  }

  removeSkill(params: ScopedParams & ({ name: string } | { include: string })): Promise<RemoveResult> {
    return this.command<RemoveResult>("skills.remove", { ...params });
  }

  /**
   * The primary agents a session in `workspace` could run, as `session.create` resolves
   * them, each with what decides whether a person wants it (troupe Decision 841), and the
   * agent files found and not read, with why. `subagents: true` lists the subagents an
   * agent delegates to as well, each row with its `mode`, the primaries first (troupe
   * Decision 852): what a manager asks, never a picker of what a session runs.
   */
  listAgents(workspace: string, opts: { subagents?: boolean } = {}): Promise<{ agents: AgentRow[]; skipped?: AgentSkippedFile[] }> {
    return this.call("agents.list", { workspace, ...(opts.subagents ? { subagents: true } : {}) });
  }

  /**
   * One definition whole: its frontmatter, its instruction, its file and that file's text
   * with its `hash`, whether it is a person's to change here and, with a session, the
   * windows of its family running it. `not_found` (`kind: "agent"`) for a name nothing
   * defines; a name only a file that does not parse has is `brokenAgent`'s.
   */
  getAgent(params: { name: string; workspace?: string; session_id?: string }): Promise<AgentDefinition> {
    return this.call<AgentDefinition>("agents.get", { ...params });
  }

  /**
   * The person's or the repository's file of `name` that does not parse, to open and mend
   * (troupe Decision 852): `agents.get`'s `broken`, beside what answers to the name or alone
   * when nothing does. Null when there is none, or the daemon is older than it.
   */
  async brokenAgent(params: { name: string; workspace?: string }): Promise<AgentBroken | null> {
    try {
      const got = await this.call<{ broken?: AgentBroken | null }>("agents.get", { ...params });
      return got.broken ?? null;
    } catch (e) {
      if (e instanceof TroupeRpcError && e.code === ErrorCodes.not_found) return null;
      throw e;
    }
  }

  /** Check a definition's text as `putAgent` would, writing nothing. */
  validateAgent(params: { source: string; name?: string; workspace?: string }): Promise<AgentCheck> {
    return this.call<AgentCheck>("agents.validate", { ...params });
  }

  /**
   * Check a definition and write it as `<name>.md` in the scope's directory: the person's
   * agents (`user`, read by every session on this computer) or a workspace's
   * `.troupe/agents` (`project`, committed and shared). One with an error is refused with
   * every error at its field (`agentRefusal`) and nothing is written. `if_hash`, the
   * `hash` `getAgent` gave for the file the save replaces, refuses one over a file that
   * changed since (`agentConflict`, troupe Decision 852). `admin`.
   */
  putAgent(params: { name: string; scope: AgentScope; source: string; workspace?: string; if_hash?: string }): Promise<AgentWritten> {
    return this.command<AgentWritten>("agents.put", { ...params });
  }

  /** Take `<name>.md` away from the scope's directory; the answer says which layer answers to the name now. `admin`. */
  deleteAgent(params: { name: string; scope: AgentScope; workspace?: string }): Promise<AgentDeleted> {
    return this.command<AgentDeleted>("agents.delete", { ...params });
  }

  /** Hear `agents.changed`: an agent file was written or taken away, here or from another client. */
  onAgentsChanged(listener: (changed: AgentsChanged) => void): () => void {
    this.agentListeners.add(listener);
    return () => void this.agentListeners.delete(listener);
  }

  /** The schedules on this computer, with whether the daemon starts at login. */
  listSchedules(): Promise<LocalSchedules> {
    return this.call<LocalSchedules>("schedule.list");
  }

  /** Put one: a new name makes it, on; a name there is changed with what is sent. `admin`. */
  putSchedule(put: LocalSchedulePut): Promise<{ schedule: LocalSchedule; created: boolean }> {
    return this.command("schedule.put", { ...put });
  }

  /** Switch one on or off. `admin`. */
  setSchedule(name: string, enabled: boolean): Promise<{ schedule: LocalSchedule }> {
    return this.command("schedule.set", { name, enabled });
  }

  /** Take one away; its runs' sessions stay. `admin`. */
  removeSchedule(name: string): Promise<{ name: string; removed: true }> {
    return this.command("schedule.remove", { name });
  }

  /** Fire one once now, on or off. `admin`. */
  runSchedule(name: string): Promise<LocalScheduleRunNow> {
    return this.command<LocalScheduleRunNow>("schedule.run", { name });
  }

  /** Turn starting the daemon at login on or off, as `troupe daemon login on|off` does. `admin`. */
  setDaemonAtLogin(atLogin: boolean): Promise<Record<string, unknown>> {
    return this.command("daemon.login.set", { at_login: atLogin });
  }

  /** Hear `schedules.changed`: one put, switched, removed, or a run begun or ended. */
  onSchedulesChanged(listener: () => void): () => void {
    this.scheduleListeners.add(listener);
    return () => void this.scheduleListeners.delete(listener);
  }

  /**
   * What onboarding would write in a workspace, and whether its brief is due (troupe
   * Decision 835): each file with its diff, the other tools' files passed over, and the
   * daemon's sentence where onboarding may not run. Reads; writes nothing.
   */
  onboardPlan(workspace: string): Promise<OnboardPlan> {
    return this.call<OnboardPlan>("onboard.plan", { workspace });
  }

  /**
   * Write the files named, or with `all` every one that is only a write: an `AGENTS.md`
   * that is not there is written only when named (Decision 827). The daemon records the
   * version once the plan is answered.
   */
  onboardApply(workspace: string, which: "all" | string[]): Promise<OnboardApplied> {
    return this.command<OnboardApplied>("onboard.apply", { workspace, ...(which === "all" ? { all: true } : { ids: which }) });
  }

  /** Say no to the files named, or to all of them: remembered for this version of the rules. */
  onboardDecline(workspace: string, which: "all" | string[]): Promise<{ declined: number }> {
    return this.command("onboard.decline", { workspace, ...(which === "all" ? { all: true } : { ids: which }) });
  }

  /** Say no to rewriting a brief an older survey wrote: remembered for this survey's version. */
  declineBrief(workspace: string): Promise<unknown> {
    return this.command("memory.decline", { workspace });
  }

  /**
   * A repository's brief (troupe #248): its status, whether a librarian is due, and its
   * facts with their status, which a daemon from before facts leaves out for the text.
   */
  memory(workspace: string): Promise<MemoryBrief> {
    return this.call<MemoryBrief>("memory.get", { workspace });
  }

  /**
   * The person's own memory on the plane (troupe #55), read through this daemon's sign-in:
   * what every session of theirs reads after their organisation's. Refused with a sentence
   * where the daemon is signed in to no plane.
   */
  ownMemory(opts: { blame?: boolean } = {}): Promise<OwnMemory> {
    return this.call<OwnMemory>("me.memory", opts.blame ? { blame: true } : {});
  }

  /** Its history: every version, `version`'s text (the one in force for none) beside `against`'s, and the line diff. */
  ownMemoryHistory(params: { version?: number; against?: number } = {}): Promise<OwnMemoryHistory> {
    return this.call<OwnMemoryHistory>("me.memory.history", { ...params });
  }

  /** Version `to`'s text again as the next version, over `version`, the one in force as it was read. */
  rollbackOwnMemory(to: number, version: number): Promise<OwnMemorySaved> {
    return this.command<OwnMemorySaved>("me.memory.rollback", { to, version });
  }

  /** Where this computer's copy of the plane's memory stands, and what each session here read at its last turn. */
  memoryStatus(): Promise<MemoryStatus> {
    return this.call<MemoryStatus>("me.memory.status");
  }

  /**
   * The app's Local only switch moved: tell the daemon, which from now on makes no plane
   * call for the sessions this app runs while it is on, and puts the ones open here under
   * it. A socket not open yet says it at its `initialize` (`localOnly`), so this asks only
   * of one that is.
   */
  async setLocalOnly(on: boolean): Promise<void> {
    if (!this.conn) return;
    await this.conn.call("client.mode", { local_only: on });
  }

  /** Save it, the whole text over the version it was edited from; the sessions here read it from their next turn. */
  putOwnMemory(text: string, version: number): Promise<OwnMemorySaved> {
    return this.command<OwnMemorySaved>("me.memory.put", { text, version });
  }

  /** Save it as entries, written by the plane as `## Topic` sections in this order, over the version it was edited from. */
  putOwnMemoryEntries(entries: Array<Pick<MemoryEntry, "topic" | "body" | "heading">>, version: number): Promise<OwnMemorySaved> {
    return this.entriesOrText(entries, (doc) => this.command<OwnMemorySaved>("me.memory.put", { ...doc, version }));
  }

  /**
   * A save or preview as entries, sent again as text to a plane that reads only text. A
   * plane from before entries (0.28 and earlier) knows a memory document as `text` alone
   * and refuses a call carrying `entries` with `invalid_params` saying `text` is missing,
   * which the daemon passes on as the plane said it; so that an app newer than the plane
   * still edits memory, the same call goes again with the entries rendered as the plane
   * would have written them. Exactly that refusal and no other: a refusal of the document
   * itself (too long, a `## ` heading inside a body) reaches the screen as it is.
   */
  private async entriesOrText<T>(entries: Array<Pick<MemoryEntry, "topic" | "body" | "heading">>, send: (doc: EntriesOrText) => Promise<T>): Promise<T> {
    const sent = entries.map((e) => ({ topic: e.topic, body: e.body, ...(e.heading === false ? { heading: false } : {}) }));
    try {
      return await send({ entries: sent });
    } catch (e) {
      if (!planeReadsOnlyText(e)) throw e;
      return send({ text: renderEntries(sent) });
    }
  }

  /**
   * What a profile the person may use gives a session, through this daemon's sign-in: the
   * plane's `profile.get`, sent on as the person, its refusals under the plane's own code
   * (`not_found` for a profile they may not use). Refused where the daemon is signed in to
   * no plane, and in Local only.
   */
  profile(name: string): Promise<ProfileView> {
    return this.call<ProfileView>("profile.get", { name });
  }

  /**
   * What a new session of the person's in one of their teams (their first by name for none)
   * reads, on a worker profile where one is named: the plane's `memory.in_effect`, one list
   * of topics, the closest level's entry on each with what it replaces.
   */
  memoryInEffect(params: { team?: string; profile?: string } = {}): Promise<MemoryInEffect> {
    return this.call<MemoryInEffect>("memory.in_effect", { ...params });
  }

  /**
   * A level of the organisation's memory, read through this daemon as the person: the
   * plane's `admin.memory.get`, theirs to read where they administer it (a team admin their
   * team's, a platform admin the organisation's) and the plane's refusal otherwise.
   */
  levelMemory(scope: "organisation" | "team" | "profile", name: string | null): Promise<MemoryDocument> {
    return this.call<MemoryDocument>("admin.memory.get", name === null ? { scope } : { scope, name });
  }

  /** What saving a level the person administers would do, written nowhere: the plane's `admin.memory.preview`, with the running sessions it reaches. */
  previewLevelMemory(scope: "organisation" | "team" | "profile", name: string | null, doc: EntriesOrText): Promise<MemoryPreview> {
    const preview = (sent: EntriesOrText): Promise<MemoryPreview> => this.call<MemoryPreview>("admin.memory.preview", { scope, ...(name === null ? {} : { name }), ...sent });
    return "entries" in doc ? this.entriesOrText(doc.entries, preview) : preview(doc);
  }

  /** Save a level the person administers, as text or entries, over the version it was edited from. */
  putLevelMemory(scope: "organisation" | "team" | "profile", name: string | null, doc: EntriesOrText, version: number): Promise<MemorySaved> {
    const put = (sent: EntriesOrText): Promise<MemorySaved> => this.command<MemorySaved>("admin.memory.put", { scope, ...(name === null ? {} : { name }), ...sent, version });
    return "entries" in doc ? this.entriesOrText(doc.entries, put) : put(doc);
  }

  /**
   * Publish files as an artifact on the plane (troupe #62), as this daemon's person: a new
   * one, read by `teams` and the organisation switch (`visibility`), or with `id` the next
   * version of one of theirs, which keeps who reads it. `owner` says whose a new one is:
   * left out, the person's. The daemon sends a
   * version too large for one call by an upload handle. Refused with a sentence where it is
   * signed in to no plane. The answer names what the artifacts host will block in the
   * version (`blocked`); it is published all the same.
   */
  publishArtifact(params: { title: string; kind: ArtifactKind; visibility?: string; teams?: string[]; files: ArtifactUpload[]; owner?: ArtifactOwner; id?: string; note?: string; session_id?: string; thumbnail?: ArtifactThumbnail }): Promise<Artifact & { plane_url?: string; blocked?: ArtifactBlocked[] }> {
    return this.command<Artifact & { plane_url?: string; blocked?: ArtifactBlocked[] }>("artifact.publish", params);
  }

  /** The person's own artifacts on the plane, and where the console's gallery is. */
  artifacts(filter: ArtifactFilter = { mine: true }): Promise<ArtifactList & { plane_url?: string }> {
    return this.call<ArtifactList & { plane_url?: string }>("artifact.list", { ...filter });
  }

  /** One artifact with its versions, and for its owner its links: the plane's `artifact.get`. */
  artifact(id: string): Promise<ArtifactDetail> {
    return this.call<ArtifactDetail>("artifact.get", { id });
  }

  /** One text file of a version (the current one if none): the plane's `artifact.read`, as the person. */
  readArtifact(id: string, path: string, version?: number): Promise<ArtifactText> {
    return this.call<ArtifactText>("artifact.read", version === undefined ? { id, path } : { id, path, version });
  }

  /** A one-time address on the artifacts host that opens it, or one version of it, asked at the moment it is opened. */
  openArtifact(id: string, version?: number): Promise<ArtifactTicket> {
    return this.call<ArtifactTicket>("artifact.open", version === undefined ? { id } : { id, version });
  }

  /** A link to it, `view` or `edit`, its token shown this once. The owner's. */
  shareArtifact(id: string, role: "view" | "edit" = "view"): Promise<ArtifactNewLink> {
    return this.command<ArtifactNewLink>("artifact.share", { id, role });
  }

  /** Revoke a link by its id, or one person from every link to it. The owner's. */
  unshareArtifact(id: string, which: { share: string } | { person: string }): Promise<{ revoked: boolean }> {
    return this.command<{ revoked: boolean }>("artifact.unshare", { id, ...which });
  }

  /** Version `version`'s files again as the next version. */
  rollbackArtifact(id: string, version: number): Promise<ArtifactDetail> {
    return this.command<ArtifactDetail>("artifact.rollback", { id, version });
  }

  /** Who reads it, the plane's `artifact.access.get` as the person. The owner's. */
  artifactAccess(id: string): Promise<ArtifactAccess> {
    return this.call<ArtifactAccess>("artifact.access.get", { id });
  }

  /**
   * Change who reads it, the plane's `artifact.access.set` as the person: each part named the
   * whole of that part, applied as the difference, no version made; or, from a sensitive
   * session whose profile asks first, the change waits on a team administrator. The owner's.
   */
  setArtifactAccess(id: string, change: ArtifactAccessChange): Promise<ArtifactAccess | ArtifactAccessWaiting> {
    return this.command<ArtifactAccess | ArtifactAccessWaiting>("artifact.access.set", { id, ...change });
  }

  /** The names of every team granted a profile, the plane's `profile.teams` as the person. */
  profileTeams(profile: string): Promise<{ profile: string; teams: string[] }> {
    return this.call<{ profile: string; teams: string[] }>("profile.teams", { profile });
  }

  /** The version its address serves, or null for the newest. The owner's. */
  pinArtifact(id: string, version: number | null): Promise<ArtifactDetail> {
    return this.command<ArtifactDetail>("artifact.pin", { id, version });
  }

  /**
   * Give it to a team the person is in, or take it back from the team that owns it, as the
   * plane's `artifact.transfer`, forwarded as `artifact.pin` is: the owning person gives,
   * an admin of the owning team takes back and becomes its owner.
   */
  transferArtifact(id: string, to: ArtifactTransferTo): Promise<ArtifactDetail> {
    return this.command<ArtifactDetail>("artifact.transfer", { id, to });
  }

  /** Keep it at the top of the person's own gallery, or let it go: the plane's `artifact.keep`, forwarded as `artifact.pin` is. */
  keepArtifact(id: string, on: boolean): Promise<ArtifactDetail> {
    return this.command<ArtifactDetail>("artifact.keep", { id, on });
  }

  /** Share it with one person by name at `role`, no link made: the plane's `artifact.share` with `person`. The owner's. */
  sharePersonArtifact(id: string, person: string, role: ArtifactShareRole): Promise<{ id: string; person: ArtifactPersonShare }> {
    return this.command<{ id: string; person: ArtifactPersonShare }>("artifact.share", { id, person, role });
  }

  /** Its thread, oldest first: the plane's `artifact.comments`, as the person. */
  artifactComments(id: string): Promise<ArtifactThread> {
    return this.call<ArtifactThread>("artifact.comments", { id });
  }

  /** A comment in its thread: the plane's `artifact.comment`, as the person. */
  commentArtifact(id: string, body: string): Promise<{ id: string; comment: ArtifactComment }> {
    return this.command<{ id: string; comment: ArtifactComment }>("artifact.comment", { id, body });
  }

  /** A comment deleted from its thread: the plane's `artifact.comment.delete`, as the person. */
  deleteArtifactComment(id: string, comment: string): Promise<{ id: string; comment: string; deleted: boolean }> {
    return this.command<{ id: string; comment: string; deleted: boolean }>("artifact.comment.delete", { id, comment });
  }

  /** A comment's text replaced by its author: the plane's `artifact.comment.edit`, as the person. */
  editArtifactComment(id: string, comment: string, body: string): Promise<{ id: string; comment: ArtifactComment }> {
    return this.command<{ id: string; comment: ArtifactComment }>("artifact.comment.edit", { id, comment, body });
  }

  /** Its shared state document: the plane's `artifact.state.get`, as the person. */
  async artifactState(artifact: string): Promise<ArtifactState> {
    return stateOf(await this.call<unknown>("artifact.state.get", { artifact }));
  }

  /** Its shared state saved over `version`: the plane's `artifact.state.put`, as the person. */
  putArtifactState(artifact: string, document: unknown, version: number): Promise<ArtifactStateSaved> {
    return savedState(this.command<ArtifactState>("artifact.state.put", { artifact, document, version }));
  }

  /** The share picker's search, the plane's `people.search` as the person; with `artifact`, among the people its session's profile covers too. */
  searchPeople(query: string, opts: { artifact?: string } = {}): Promise<{ people: Person[] }> {
    return this.call<{ people: Person[] }>("people.search", { query, ...opts });
  }

  /** Forget one fact of a repository's memory, by its id; `memory.md` is written again without it. */
  forgetFact(workspace: string, id: string): Promise<unknown> {
    return this.command("memory.forget", { workspace, id });
  }

  /** Forget the whole brief, every fact with it, and the record of a librarian's try at it. */
  forgetBrief(workspace: string): Promise<unknown> {
    return this.command("memory.forget", { workspace });
  }

  /**
   * Start the librarian on a workspace's brief, as a branch of the session that asked, in
   * the checkout itself (it writes one file, the brief), as the terminal client starts it.
   */
  startLibrarian(params: { workspace: string; parent: string; prompt: string }): Promise<SessionCreateResult> {
    return this.createSession({ workspace: params.workspace, profile: "librarian", worktree: "never", parent: params.parent, prompt: params.prompt });
  }
}

/**
 * The daemon as a row source for the one list.
 *
 * `kind` comes from the daemon's own row where it says one and is `local` otherwise: a
 * session created before the daemon knew about kinds is a local session, because there
 * was nothing else it could have been. A private one carries its `sync`, and the device
 * that holds it where that is another one.
 */
export class DaemonSource implements FleetSource {
  readonly id: string;
  readonly kind = "local" as const;

  constructor(
    private readonly daemon: DaemonClient,
    id = "daemon",
  ) {
    this.id = id;
  }

  async list(): Promise<FleetRow[]> {
    const { sessions } = await this.daemon.listSessions();
    return sessions.map((s) => rowFromDaemon(s, this.id));
  }

  /** The archived sessions; a daemon from before archiving ignores the filter, and its rows, none archived, are dropped. */
  async listArchived(): Promise<FleetRow[]> {
    const { sessions } = await this.daemon.listSessions({ archived: true });
    return sessions.filter((s) => s.archived === true).map((s) => rowFromDaemon(s, this.id));
  }
}

/** A memory document as a save or preview sends it: its whole text, or its entries for the plane to write as sections. */
export type EntriesOrText = { text: string } | { entries: Array<Pick<MemoryEntry, "topic" | "body" | "heading">> };

/**
 * Whether a refusal is a plane's that reads a memory document as `text` alone, from
 * before entries: `invalid_params` whose data names `text` as what is missing, as the
 * plane's handler says of a call that carries no `text`. No other refusal, so a plane
 * refusing the document for what it holds is not asked again.
 */
export function planeReadsOnlyText(e: unknown): boolean {
  return e instanceof TroupeRpcError && e.code === ErrorCodes.invalid_params && e.data?.["missing"] === "text";
}

/**
 * Why `session.claim` was refused, in words a person can act on; the terminal client says
 * the same. Anything else is said as the error says it.
 */
export function claimRefusal(e: unknown): string {
  if (e instanceof TroupeRpcError) {
    const reason = e.data?.["reason"];
    if (reason === "diverged") return "Another device sealed events this computer's copy does not have, so it stays with that device";
    if (e.data?.["local_only"] === true) return "It is under Local only, so nothing of it goes to the plane until a client not in Local only gives it work";
    if (e.code === -32007) return "Another device claimed it first";
    if (reason === "erased") return "It has been erased";
    if (reason === "not_registered") return "It is not registered yet; it is once this computer is signed in";
    if (reason === "unlinked") return "Sign in on this computer to claim it";
  }
  return errorText(e);
}

export function rowFromDaemon(row: DaemonSessionRow, source = "daemon"): FleetRow {
  const kind = row.kind === "private" ? "private" : "local";
  return {
    id: row.id,
    kind,
    source,
    // A local session's name is where it is: nobody titles the work they are doing in
    // their own checkout, and the path is what they would have called it anyway.
    title: (row["title"] as string | undefined) ?? row.workspace ?? null,
    profile: row.profile ?? null,
    owner: row.owner ?? null,
    state: row.state ?? "dormant",
    status: row.status ?? null,
    doneReason: (row["done_reason"] as string | undefined) ?? null,
    pendingApprovals: row.pending_approvals ?? 0,
    pendingQuestions: row.pending_questions ?? 0,
    // The daemon reports whole currency units where the plane reports micros.
    costMicros: typeof row.cost === "number" ? Math.round(row.cost * 1_000_000) : null,
    createdAt: row.created_at ?? null,
    lastActiveAt: row.last_active_at ?? null,
    pinned: Boolean(row.pinned),
    archived: row.archived === true,
    lifespan: lifespanOf(row.lifespan),
    erasesAt: row.erases_at ?? null,
    // Since when and by what it is sensitive (troupe #1239); null from a daemon from before.
    sensitive: sensitiveOf(row["sensitive"]),
    // Everything on this machine is the user's own; there is no ACL to be a viewer on.
    yourRole: "owner",
    origin: row.origin ?? null,
    reviewedBy: null,
    sync: kind === "private" ? syncState(row.sync) : null,
    device: kind === "private" ? (row.device ?? null) : null,
    unseen: row.unseen ?? null,
    failed: row.failed ? { reason: row.failed.reason, detail: row.failed.detail ?? null } : null,
    remote: remoteOffer(row["remote"]),
    raw: row,
  };
}
