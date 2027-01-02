// A fake plane: discovery, the login exchange, the harness JSON-RPC, and the CORS
// allowlist — the four things a browser client touches.
//
// It places sessions on a `FakeWorker` and mints pod tokens for it, so a test can go
// from "sign in" to "watch an answer stream" without anything but Node.

import { createServer, type Server } from "node:http";
import { FakeChannels, OWN_MOST } from "./channels.js";
import type { AddressInfo } from "node:net";
import { WebSocketServer, type WebSocket } from "ws";
import type { FakeAdmin, FakeTrigger } from "./admin.js";
import { FakeNews } from "./news.js";
import { FakeFeedback } from "./feedback.js";
import { ownTriggerRow, ownTriggerRpc } from "./ownTriggers.js";
import { composeProfile, exampleProfiles, specOfAdminProfile } from "./profiles.js";
import type { FakeProfileSpec } from "./profiles.js";
import { readBody, subjectOfIdToken, type FakeIdp } from "./idp.js";
import { encodeToken, type FakeWorker } from "./worker.js";
import { fakeBlocked } from "./blocked.js";
import { inEffect, parse, render, type FakeLevel } from "./entries.js";

interface Row {
  id: string;
  owner: string;
  profile: string;
  /** `team`, everyone on its team; `private`, its owner and the people invited by name, as the plane's default is. */
  visibility: string;
  title: string | null;
  /** The agent it was created as; null for the profile's default. */
  agent: string | null;
  state: string;
  status: string | null;
  /** A turn the harness stopped, `tool_failures` or `agent_failed`, until the next input (Decision 750). */
  failed_reason: string | null;
  /** The plane still holds the prompt it was created with (a session parked for its agent before it ran). */
  has_prompt: boolean;
  /** Why its pods could not wake it (troupe #1459), set by `notWoken`; absent or null for one that woke. */
  activation_error?: { class: string; message: string; attempts: number; last_at: string | null; next_at: string | null } | null;
  epoch: number;
  pinned: boolean;
  /** Hidden from the session list by its owner, for everyone; `sessions.list` lists it only when asked for archived ones. */
  archived: boolean;
  reviewed_by: string | null;
  origin: { kind: string; trigger?: string } | null;
  created_at: number;
  /** The bundle version it is pinned to, as the worker's `agent_started` says (3), until its owner raises it. */
  bundle_version: number;
  /** A raise kept while its agent works, landed when the agent is done (troupe #1177). */
  bundle_raise_to: number | null;
  /** How long it lasts (troupe #1209): a throwaway one is said to go a day after it was made. */
  lifespan: "throwaway" | "normal" | "persistent";
  /** The GitHub repositories it holds, the one it was created on first (troupe #1207). */
  repositories: Array<{ owner: string; name: string; ref: string | null; path: string; attached_by: string; attached_at: string; github: null }>;
  /** Since when, and by what, it is sensitive (troupe #1239); null while it is not, and nothing clears it. */
  sensitive: { at: string; by: string; how: "call" | "person" } | null;
}

/** A share of a sensitive session held for a team administrator (troupe #1239), as `session.share_requests` lists it. */
interface HeldShare {
  id: string;
  session_id: string;
  team: string | null;
  kind: "visibility" | "invite";
  params: Record<string, unknown>;
  requested_by: string;
  state: "pending" | "approved" | "declined";
  decided_by: string | null;
  decided_at: string | null;
  at: string;
}

/** The agent a session given none runs as: `build` where the profile offers it, else its first; none where it offers none. */
function defaultAgent(offered: string[]): string | null {
  return offered.includes("build") ? "build" : (offered[0] ?? null);
}

/** The subject a break-glass token signs in as, as the plane's `Troupe.Plane.Breakglass.subject()` names it. */
export const BREAKGLASS_SUBJECT = "breakglass";

/** One server on a person's profile that acts as them. */
export interface FakeConnection {
  profile: string;
  server: string;
  slot: string;
  connected: boolean;
  kind: "value";
  updated_at: string | null;
  summary: string | null;
  host: string | null;
}

export interface PlaneOptions {
  idp: FakeIdp;
  worker: FakeWorker;
  /** Exact origins a browser may read an answer from. Empty is CORS off. */
  corsOrigins?: string[];
  /** Seconds a pod token is good for. */
  podTokenLifetime?: number;
  /** Seconds a plane token is good for. */
  planeTokenLifetime?: number;
  profiles?: string[];
  /**
   * The teams granted each profile, by profile (`profile.teams`): those an artifact a session
   * on it published may be given to by its owner, beside the owner's own teams.
   */
  profileTeams?: Record<string, string[]>;
  /**
   * The people each profile covers beyond those who share a team with the caller, by profile:
   * whom `people.search` with an `artifact` from a session on it finds too.
   */
  profilePeople?: Record<string, Array<{ subject: string; display_name: string; email: string }>>;
  /**
   * What `profile.get` composes its answer from, per profile: its bundle, rules, model,
   * egress, limits, budgets and grants. Defaults to `exampleProfiles()`.
   */
  profileSpecs?: FakeProfileSpec[];
  /**
   * How full each profile is, by name, where it is not the default (room for eight, none
   * running but this fake's own): `capacity`, `active` running now and `max_sessions`,
   * the administrator's ceiling (none by default). A create on a profile with no room
   * below its ceiling answers `pending` until `placeWaiting` gives it a place; one at the
   * ceiling is refused with `capacity`, as the plane refuses it.
   */
  room?: Record<string, { capacity: number; active: number; max_sessions?: number | null; gone?: number }>;
  /**
   * The primaries each profile offers, by name, where they are not the default: the
   * primaries of the profile's composition for the person asking (`profileSpecs`, its
   * rule and their team's grant applied), or the built-in `build` and `plan` for a profile
   * no spec names. What `profiles.list` answers as `agents`, what a create naming an agent
   * is held to, and what a create naming none is given, as the plane holds it.
   */
  agents?: Record<string, string[]>;
  /** The teams every person signed in here is in, which `team:<name>` artifacts are for. */
  teams?: string[];
  /**
   * GitHub, as the plane's App and its profiles set it (troupe #1207): the repositories the
   * person's teams list, `owner/name` or `owner/*`, and how many a session holds on each
   * profile with `spec.github`. A profile not named has none, and is offered none. None at
   * all is a plane with no App: every profile offers none.
   */
  github?: { repositories: string[]; profiles: Record<string, number> };
  /**
   * The teams of particular people, by subject, where membership differs between them: a
   * person named here is in these teams and no other, and anybody else in `teams`.
   */
  memberOf?: Record<string, string[]>;
  /**
   * `profiles.list` names only the first of the person's teams on each profile, as a
   * listing read before a second team was granted it would: the create then meets the
   * plane's "choose a team" without the screen having asked first.
   */
  listsOneTeam?: boolean;
  /**
   * What `me.client_defaults` answers. Defaults to an organisation that routes through
   * its own gateway; `{ configured: false }` is one whose administrator has set nothing.
   */
  clientDefaults?: Record<string, unknown>;
  /**
   * The version policy per component (`tui`, `daemon`, `desktop`), which `initialize` and
   * `me.client_versions` answer from (Decision 868). None is a plane with no policy set.
   */
  clientVersions?: Record<string, { recommended?: string | null; minimum?: string | null; blocked?: string[] }>;
  /** A plane from before the policy: no `initialize` over `/rpc`, no `me.client_versions`. */
  beforePolicy?: boolean;
  /** A plane from before lifespans (troupe #1209): its `initialize` says no `lifespans`, and its rows carry none. */
  beforeLifespans?: boolean;
  /** A plane from before sensitive sessions (troupe #1239): its `initialize` says no `sensitive`, its rows carry none, and it has no method for one. */
  beforeSensitive?: boolean;
  /** A plane from before a person's own triggers (troupe #1235): its `initialize` says no `own_triggers`, and it has no `trigger.own.*`. */
  beforeOwnTriggers?: boolean;
  /** A plane from before a person's connections: its `initialize` says no `connections`, and it has no `me.connections.*`. */
  beforeConnections?: boolean;
  /**
   * A plane from before it kept what a person chose to be told of (troupe #1329): its
   * `initialize` says no `notifications`, it has no `me.notifications`, and every run that
   * ends is told to the people named.
   */
  beforeNotifications?: boolean;
  /**
   * A plane from before it sent its own sessions' news (troupe #1345): its `initialize` says
   * no `notification_events`, it has no `me.notifications.deliveries`, and its watch says no
   * `notifications.event`.
   */
  beforeNotificationEvents?: boolean;
  /**
   * A plane from before platform news: its `initialize` says no `news`, it has no
   * `me.news`, and its watch says nothing of it.
   */
  beforeNews?: boolean;
  /**
   * A plane from before feedback (troupe #1542): its `initialize` says no `feedback`, and it
   * has no `me.feedback.send`.
   */
  beforeFeedback?: boolean;
  /**
   * Chat channels switched on (troupe #1455), where there is no admin half to say: its
   * `initialize` says `notification_webhooks` and `notification_own_webhooks`, and
   * `me.notifications` lists the webhooks. With an admin half, its setting `chat_channels`
   * says. Off, as a plane starts, none of it is there and the methods are not found.
   */
  chatChannels?: boolean;
  /**
   * Web Push switched on (troupe #1315): `me.push` answers it on, with this public key, and
   * takes subscriptions. None is a plane that has it off, which refuses a subscription.
   */
  webPush?: { publicKey: string };
  /** What every profile's `sensitive.sharing` says of a sensitive session: `allow` where none is given. */
  sensitiveSharing?: "allow" | "ask" | "deny";
  /** The people who administer a team, whom a held share waits on. */
  teamAdmins?: string[];
  /** The administrative half, `admin.*`. None is a plane whose admin methods are not found. */
  admin?: FakeAdmin;
  /** A plane from before a person's watch (`/v1/relay/watch`): `remote.list` is asked instead. */
  beforeWatch?: boolean;
  /** What `me.clients` answers: the person's own clients as the plane last saw them. Defaults to the administrative half's records of them, which Client versions counts. */
  clientsSeen?: Array<Record<string, unknown>>;
  /** What `me.memory` answers: the organisation's and the person's teams' documents. */
  memory?: Array<Record<string, unknown>>;
  /** Each person's own memory document to start with, by subject (#55's user level). */
  own?: Record<string, string>;
  /** What `artifact.*` serves, in any order: the list sorts them, newest published first. */
  artifacts?: FakeArtifact[];
  /**
   * Where the person's own memory and artifacts are kept, for a test that keeps them
   * somewhere else (`keptBy`, the fake daemon's): asked first for each method `KEPT` names,
   * its answer the plane's.
   */
  keeper?: Keeper;
  /** `false` is a plane whose administrator switched artifacts off. */
  artifactsEnabled?: boolean;
  /** Who may publish to the whole organisation. */
  publishOrganisation?: "everyone" | "platform_admins";
  /** Whether an administrator allows public links (`artifacts_public_links`). */
  publicLinks?: boolean;
  /** The administrator's retention periods in days (`artifacts_keep_versions_days`, `artifacts_keep_unopened_days`); none is both off. */
  retention?: { versions_days?: number | null; unopened_days?: number | null };
  /**
   * The break-glass token the plane holds, which `POST /auth/breakglass` exchanges for a
   * plane token of the break-glass subject, a platform admin with no teams. None is a
   * plane with no door: discovery says `breakglass: false` and the route is not found.
   */
  breakglass?: string;
  /** Seconds a break-glass plane token is good for; short, for a test of its expiry. */
  breakglassLifetime?: number;
  /** The plane's own build version, which discovery says as `plane.build.version`. None is a plane whose discovery names no build. */
  version?: string;
  /**
   * What discovery says a web page offers to install, as `plane.downloads` (#959). None is
   * a plane that recommends no desktop version: the latest release's page and no files.
   */
  downloads?: { version: string | null; page: string; windows: string | null; macos: string | null; linux: string | null };
  /** Where discovery says the desktop app's browser build is (`plane.app`, #1118). None is a plane that names none. */
  app?: string;
  /**
   * The admin writes discovery says take `dry_run: true` (`plane.dry_run`); absent, the
   * ones this fake does. An empty list is a plane from before, which would make the write.
   */
  dryRun?: string[];
}

/** A file of an artifact's version, with what it holds, which no answer carries. */
export interface FakeArtifactFile {
  path: string;
  content_type: string;
  content: string;
}

/** A version of an artifact as the fake keeps it. */
export interface FakeArtifactVersion {
  n: number;
  files: FakeArtifactFile[];
  published_by: { subject: string; display_name: string | null };
  published_at: string;
  note?: string | null;
  rolled_back_to?: number | null;
  /** The picture its publisher sent for its card, in base64 (a PNG here), or none. */
  thumbnail?: string | null;
}

/** The smallest PNG there is, one pixel, for a fake artifact's card picture. */
export const TINY_PNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=";

/** A small picture with something to see in it (a 16 by 9 gradient PNG), for `pnpm fake`'s gallery. */
export const SAMPLE_PICTURE =
  "iVBORw0KGgoAAAANSUhEUgAAABAAAAAJCAIAAAC0SDtlAAABTklEQVR4nAXBIQ6AIBQAUI7jCUxWMsFCJbMxg6N9G6P8QKCwH3+SWZ3R5jiAJ/AGnkDfE58bXicfp26nL2cOZ1c3kwN0cXFpcsU4Ht0m3d67s3NNfH54vXy8ur2+vDm8Xf1MHtDHxafJF+N59Jv0e+/PzjfxwfCCfEDdoC8wB9gVZgJAiAukCYoBHmGTsPdwdtDEF4Y3yCeoO+grmCPYNcwUAENcQppCMYHHsMmw9+HsQhMfDi/KB9WN+kJzoF1xJgTEuGCasBjkETeJe49nh018eXizfLK6s76yObJd80wZMMclpykXk3nMm8x7n88uN/HR8JJ8SN2kLzIH2ZVmIkCKC6WJiiEeaZO093R21MTHw8vyYXWzvtgcbFeeiQE5LpwmLoZ55E3y3vPZcRNfHd4qn6ruqq9qjmrXOlMFrHGpaarFVB7rJuve17Or7QfK5Or5y20MWAAAAABJRU5ErkJggg==";

/** The picture a publish sent for its card (`thumbnail: {content_type, bytes}`), or none. */
function sentPicture(params: Record<string, unknown>): string | null {
  const t = params["thumbnail"] as { bytes?: unknown } | undefined;
  return t && typeof t.bytes === "string" ? t.bytes : null;
}

/** A link to an artifact as the fake keeps it, token and all. */
export interface FakeArtifactShare {
  id: string;
  artifact: string;
  token: string;
  role: "view" | "comment" | "edit";
  public: boolean;
  expires_at: string | null;
  revoked_at: string | null;
  created_by: string;
  created_at: string;
  /** Who the plane signed in through it, by subject, and whether the owner revoked them. */
  uses: Array<{ subject: string; at: string; revoked: boolean }>;
}

/** An artifact as the fake keeps it: what `artifact.list` says of it, and its versions. */
export interface FakeArtifact {
  id: string;
  title: string;
  kind: "html" | "markdown" | "file";
  /** `private` or `organisation`; a `team:<name>` a test writes is that one team in `teams`. */
  visibility: string;
  /** The teams that read it, by name. */
  teams?: string[];
  /**
   * The sharing rule of the sensitive session it came from: `ask` holds a change that adds
   * readers for a team administrator (`waiting`), `deny` refuses it. None is a session that
   * is not sensitive.
   */
  sharing?: "ask" | "deny";
  owner: { subject: string; display_name: string | null };
  /** The team that owns it, every member its owner; null for a person's own. */
  owner_team?: string | null;
  origin: { session_id: string | null; profile: string | null; agent: string | null; where: "pod" | "laptop" | "person" };
  team: string | null;
  created_at: string;
  /** Oldest first, as they were published. */
  versions: FakeArtifactVersion[];
  /** The version its owner pinned, or null for the newest. */
  pinned?: number | null;
  /** The owner's switch for its public links. */
  public_links?: boolean;
  /** When somebody last opened it; none is never, and its count runs from its newest version. */
  opened_at?: string | null;
}

/** An artifact with the plane's shape: one version of one HTML page, unless told otherwise. */
export function artifact(id: string, owner: { subject: string; display_name: string | null }, fields: Partial<FakeArtifact> = {}): FakeArtifact {
  const a: FakeArtifact = {
    id,
    title: id,
    kind: "html",
    visibility: "organisation",
    owner,
    owner_team: null,
    origin: { session_id: null, profile: null, agent: null, where: "person" },
    team: null,
    created_at: "2026-10-25T10:00:00Z",
    versions: [{ n: 1, files: [{ path: "index.html", content_type: "text/html", content: "<h1>A page</h1>" }], published_by: owner, published_at: "2026-10-25T10:00:00Z" }],
    ...fields,
  };
  // One team a test names as a visibility, as the plane's migration reads one: that team in the set, private.
  if (a.visibility.startsWith("team:")) return { ...a, visibility: "private", teams: [...new Set([...(a.teams ?? []), a.visibility.slice("team:".length)])] };
  return a;
}

/** The teams that read an artifact the fake keeps. */
export function readersOf(a: FakeArtifact): string[] {
  return a.teams ?? [];
}

/** A person's own memory document as the fake plane keeps it. */
interface OwnMemory {
  version: number;
  text: string;
  changed_by: string | null;
  changed_at: string | null;
}

/** What a save changes, line by line: the lines both keep, then those it drops and adds. */
function lineDiff(before: string, now: string): Array<{ op: "same" | "del" | "add"; text: string }> {
  const a = before === "" ? [] : before.split("\n");
  const b = now === "" ? [] : now.split("\n");
  let same = 0;
  while (same < a.length && same < b.length && a[same] === b[same]) same += 1;
  return [
    ...a.slice(0, same).map((text) => ({ op: "same" as const, text })),
    ...a.slice(same).map((text) => ({ op: "del" as const, text })),
    ...b.slice(same).map((text) => ({ op: "add" as const, text })),
  ];
}

/** SemVer's order, enough for a policy's versions: the numbers, then a pre-release below none. */
export function older(a: string, b: string): boolean {
  const parse = (v: string) => /^(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?$/.exec(v);
  const x = parse(a);
  const y = parse(b);
  if (!x || !y) return false;
  for (let i = 1; i <= 3; i += 1) {
    if (Number(x[i]) !== Number(y[i])) return Number(x[i]) < Number(y[i]);
  }
  if (x[4] === y[4]) return false;
  if (!x[4]) return false;
  if (!y[4]) return true;
  const xs = x[4].split(".");
  const ys = y[4].split(".");
  for (let i = 0; i < Math.min(xs.length, ys.length); i += 1) {
    const [p, q] = [xs[i]!, ys[i]!];
    if (p === q) continue;
    const [pn, qn] = [/^\d+$/.test(p), /^\d+$/.test(q)];
    if (pn && qn) return Number(p) < Number(q);
    if (pn !== qn) return pn;
    return p < q;
  }
  return xs.length < ys.length;
}

const COMPONENTS: Record<string, string> = { troupe: "tui", "troupe-headless": "tui", "troupe-daemon": "daemon", "troupe-gui": "desktop" };

/** An organisation that points its clients at an OpenAI-compatible gateway of its own. */
export const GATEWAY_DEFAULTS = {
  configured: true,
  provider: "openai",
  base_url: "https://llm-gw.example/v1",
  auth: "bearer",
  models: { default: "glm-5.2", cheap: "qwen3.6-35b" },
};

/**
 * A laptop's session offered to the plane for steering (troupe #58). The
 * fake has no laptop: the worker stands in for it, so `remote.open` hands out the worker's
 * endpoint and a token for it, and what a test steers it is the worker's session.
 */
interface Relayed {
  id: string;
  owner: string;
  ownerName: string;
  workspace: string;
  shares: Array<{ subject: string; role: "observe" | "control" }>;
  offlineSince: string | null;
  /** Why the laptop is away, while it is: `stopped` or `offline` (troupe #932). */
  paused?: "stopped" | "offline";
  offeredAt: string;
  /** A private session, offered with its owner's yes (troupe #765). */
  private?: boolean;
}

/**
 * An invitation by name into a session (troupe #765), as the plane keeps it: into a pod
 * session the fake holds, or into a private one, sealed on its owner's machine, which the
 * fake only lists.
 */
interface Invited {
  session_id: string;
  subject: string;
  display_name: string;
  role: "observe" | "control";
  kind: "team" | "private";
  title: string | null;
  profile: string | null;
  owner: string;
  owner_name: string;
  invited_by: string;
  invited_by_name: string;
  invited_at: string;
  /** A private session's: whether its owner offers it for steering now. */
  offered?: boolean | null;
}

/** What a keeper answers for one of the plane's methods, as the plane would. */
export type Keeper = (method: string, params: Record<string, unknown>) => Promise<{ result: unknown } | { error: { code: number; message: string; data?: unknown } }>;

/** The person's own memory and artifacts, and the reads an artifact's sharing menu makes beside them (`profile.teams`, and `people.search` for an artifact): the methods a keeper answers. */
export const KEPT = (method: string, params: Record<string, unknown> = {}): boolean =>
  method.startsWith("me.memory") || method === "memory.in_effect" || method.startsWith("admin.memory.") || method.startsWith("artifact.") || method === "profile.teams" || (method === "people.search" && typeof params["artifact"] === "string");

/** The events a person chooses among (troupe #1329), as the plane lists them. */
const NOTIFY_EVENT_NAMES = ["waiting", "turn_ended", "loop_stopped", "run_ended", "run_failed", "feedback"];

export class FakePlane {
  readonly server: Server;
  readonly rows = new Map<string, Row>();
  /**
   * Sessions that exist but are not shared with the person asking: left out of
   * `sessions.list`, and `not_found` from `session.get` and `session.open`, as the plane
   * answers a session a person may not see without saying whether it exists.
   */
  readonly unseen = new Set<string>();
  readonly relayed = new Map<string, Relayed>();
  /** The invitations by name, by session and then by person (troupe #765). */
  readonly invitations = new Map<string, Map<string, Invited>>();
  /** Who `people.search` can find: each person's subject, name and email. */
  people: Array<{ subject: string; display_name: string; email: string }> = [];
  /** Every `client_info` an `initialize` over `/rpc` gave, in order. */
  readonly initialized: Array<{ name?: unknown; version?: unknown; platform?: unknown }> = [];
  /** What each person turned off being told of in an open app, by subject, as `me.notifications.set` keeps it. */
  readonly notificationsOff = new Map<string, Set<string>>();
  /** What became of each notification sent a person, by subject, newest first, as `me.notifications.deliveries` lists it. */
  readonly deliveries = new Map<string, Array<Record<string, unknown>>>();
  /** Platform news: the admin half's store where there is one, so both read the same messages. */
  readonly news: FakeNews;
  /** Feedback people sent: the admin half's store where there is one, so the console's fake lists what the app's fake sent. */
  readonly feedback: FakeFeedback;
  /** The browsers people subscribed to Web Push in, as `me.push.subscribe` keeps them, each with its id and the name its person gave it. */
  readonly pushSubscriptions: Array<{ id?: string; subject: string; endpoint: string; p256dh: string; auth: string; name?: string | null; added_at?: string }> = [];
  /** Webhook channels where there is no admin half: a person's own (troupe #1347) are kept here. */
  private readonly ownChannels = new FakeChannels();

  /** Whether the plane offers chat channels: the admin half's `chat_channels`, else `chatChannels`. */
  get chatChannelsOn(): boolean {
    return this.opts.admin ? this.opts.admin.settingOn("chat_channels") : this.opts.chatChannels === true;
  }

  /** The webhook channels: the admin half's store where there is one, so both read the same. */
  get channels(): FakeChannels {
    return this.opts.admin?.channels ?? this.ownChannels;
  }

  /** A person's browsers that take Web Push, newest first, as `me.push` lists them: never the endpoint. */
  devicesOf(subject: string): Array<{ id: string; name: string | null; service: string; added_at: string }> {
    return this.pushSubscriptions
      .filter((s) => s.subject === subject)
      .map((s) => {
        s.id ??= `dev-${Math.random().toString(16).slice(2, 10)}`;
        s.added_at ??= new Date().toISOString();
        return { id: s.id, name: s.name ?? null, service: new URL(s.endpoint).hostname, added_at: s.added_at };
      })
      .reverse();
  }
  /** Every `/rpc` method asked, in order: what a test counts to tell a push from a poll. */
  readonly asked: string[] = [];
  /** Each person's own memory document, by subject. */
  readonly own = new Map<string, OwnMemory>();
  /** The artifacts published to it, by id. */
  readonly artifacts = new Map<string, FakeArtifact>();
  /** Card pictures this fake serves at `/t/<id>/<n>` for artifacts a keeper answers for, in base64 by id. */
  readonly pictures = new Map<string, string>();
  /**
   * Sessions' views by id, as `view.open` answers them to anybody who may see the session
   * (troupe #1350): a test sets one with the session it is in.
   */
  readonly views = new Map<string, Record<string, unknown> & { session_id: string }>();
  /** Pages this fake serves at `/ui/<name>/` as the artifacts host serves a view, for a walk through one. */
  readonly viewPages = new Map<string, string>();
  /** Every `artifact.open` asked, in order, with the link it answered. */
  readonly opened: Array<{ subject: string; id: string; version: number | null; url: string }> = [];
  /** The artifacts each person keeps at the top of their own gallery, by subject. */
  readonly kept = new Map<string, Set<string>>();
  /** The links made to artifacts, by id. */
  readonly shares = new Map<string, FakeArtifactShare>();
  /** Who each artifact is shared with by name, by artifact and then by person. */
  readonly named = new Map<string, Map<string, { role: "view" | "comment" | "edit"; granted_by: string; granted_at: string }>>();
  /** Each artifact's thread, oldest first. */
  readonly comments = new Map<string, Array<{ id: string; author: { subject: string; display_name: string | null }; body: string; created_at: string; edited_at?: string | null }>>();
  /** Every `artifact.preview` asked, in order, with what it showed and the address it answered. */
  readonly previews: Array<{ subject: string; id: string; base: number; path: string; text: string; url: string }> = [];
  /**
   * The people's watches open now (`/v1/relay/watch`), with the list each was last sent. A
   * watch is here from the moment its `initialize` is answered, so a change made once a test
   * sees it is pushed behind that answer on the same socket.
   */
  readonly watches = new Set<{ ws: WebSocket; subject: string; sent: string; invited: string }>();
  private readonly wss: WebSocketServer | null;
  corsOrigins: string[];
  podTokenLifetime: number;

  private readonly opts: PlaneOptions;
  private url = "";
  private tokens = new Map<string, { subject: string; name: string; exp: number; breakglass?: boolean }>();
  private counter = 0;
  /** The plane's own signing key, once `sign()` gives it one (#657). */
  private signing: { publicKey: string; privateKey: CryptoKey; fingerprint: string } | null = null;
  /** Where the plane says releases are, in the version policy it signs. */
  releaseUrl: string | null = null;
  /** Refuse a version without signing the refusal, though the plane signs (#657). */
  unsignedRefusals = false;

  /** What `me.client_defaults` answers from now on, so a file can sign in once and vary this per test. */
  setClientDefaults(defaults: Record<string, unknown>): void {
    this.opts.clientDefaults = defaults;
  }

  private constructor(opts: PlaneOptions) {
    this.opts = opts;
    for (const [subject, text] of Object.entries(opts.own ?? {})) {
      this.keepOwn(subject, { version: 1, text, changed_by: subject, changed_at: "2026-10-24T09:00:00Z" });
    }
    for (const a of opts.artifacts ?? []) this.artifacts.set(a.id, a);
    this.corsOrigins = opts.corsOrigins ?? [];
    this.news = opts.admin?.news ?? new FakeNews();
    // A change is told as the plane tells it: everybody's watch, or the one person's.
    this.news.onChange = (to) => {
      if (this.opts.beforeNews) return;
      const subjects = to === "everyone" ? new Set([...this.watches].map((w) => w.subject)) : [to];
      for (const subject of subjects) this.tellWatches(subject, "news.changed", this.news.of(subject));
    };
    this.feedback = opts.admin?.feedback ?? new FakeFeedback();
    // Raised or closed is told to the person who sent it, as a plane's own event.
    this.feedback.onTold = (subject, payload) => {
      if (this.notificationsOff.get(subject)?.has("feedback:app")) return;
      this.delivered(subject, payload, this.tellWatches(subject, "notifications.event", payload));
    };
    this.podTokenLifetime = opts.podTokenLifetime ?? 900;
    this.server = createServer((req, res) => void this.handle(req, res));
    this.wss = opts.beforeWatch ? null : new WebSocketServer({ server: this.server, path: "/v1/relay/watch" });
    this.wss?.on("connection", (ws) => this.onWatch(ws));
  }

  /**
   * A person's watch on the laptop sessions offered to them, as the plane's
   * `Troupe.Plane.Remote.Watch` keeps it: `initialize` with a plane token answers the list,
   * and each change that alters it is sent as `remote.changed`.
   */
  private onWatch(ws: WebSocket): void {
    let watch: { ws: WebSocket; subject: string; sent: string; invited: string } | null = null;
    const send = (payload: unknown) => ws.readyState === ws.OPEN && ws.send(JSON.stringify(payload));
    ws.on("close", () => watch && this.watches.delete(watch));
    ws.on("message", (raw) => {
      let msg: { id?: number | string; method?: string; params?: Record<string, unknown> };
      try {
        msg = JSON.parse(String(raw)) as typeof msg;
      } catch {
        return;
      }
      const params = msg.params ?? {};
      const held = (token: unknown) => {
        const t = typeof token === "string" ? this.tokens.get(token) : undefined;
        return t && t.exp * 1000 > Date.now() ? t : null;
      };
      if (msg.method === "initialize") {
        const person = held((params["auth"] as { token?: unknown } | undefined)?.token);
        if (!person) {
          send({ jsonrpc: "2.0", id: msg.id, error: { code: -32003, message: "unauthenticated" } });
          return void ws.close(1000);
        }
        const sessions = this.remoteRows(person.subject);
        const invites = this.invitesTo(person.subject);
        watch = { ws, subject: person.subject, sent: JSON.stringify(sessions), invited: JSON.stringify(invites) };
        this.watches.add(watch);
        return void send({
          jsonrpc: "2.0",
          id: msg.id,
          result: {
            protocol_version: "1",
            server_info: { name: "troupe-plane", watch: "remote" },
            principal: { subject: person.subject, display_name: person.name },
            scopes: [],
            capabilities: { remote_changed: true, invites_changed: true },
            auth: { expires_at: person.exp },
            sessions,
            invites,
          },
        });
      }
      if (!watch) return void send({ jsonrpc: "2.0", id: msg.id, error: { code: -32001, message: "not_initialized" } });
      if (msg.method === "remote.list") return void send({ jsonrpc: "2.0", id: msg.id, result: { sessions: this.remoteRows(watch.subject) } });
      if (msg.method === "invites.list") return void send({ jsonrpc: "2.0", id: msg.id, result: { invites: this.invitesTo(watch.subject) } });
      if (msg.method === "auth.refresh") {
        const person = held((params["auth"] as { token?: unknown } | undefined)?.token);
        if (!person || person.subject !== watch.subject) return void send({ jsonrpc: "2.0", id: msg.id, error: { code: -32003, message: "unauthenticated" } });
        return void send({ jsonrpc: "2.0", id: msg.id, result: { auth: { expires_at: person.exp } } });
      }
      if (msg.id !== undefined) send({ jsonrpc: "2.0", id: msg.id, error: { code: -32601, message: "method_not_found" } });
    });
  }

  /** What `me.notifications` answers for a person: each event on each kind, on unless they turned it off. */
  notificationsOf(subject: string): { instances: string[]; kinds: string[]; events: Array<{ event: string; channels: Record<string, boolean> }>; webhooks?: Array<Record<string, unknown>>; own_most?: number } {
    const off = this.notificationsOff.get(subject);
    // The webhook channels an administrator made (troupe #1346): the organisation's and the
    // person's teams'; then the person's own (troupe #1347). None while chat channels are
    // off (troupe #1455), and no `webhooks` or `own_most` said.
    const store = this.channels;
    const chat = this.chatChannelsOn;
    const hooks = chat ? store.forPerson(this.teamsOf(subject), subject) : [];
    const instances = ["app", "push", ...hooks.map((c) => c.name)];
    return {
      instances,
      kinds: instances,
      events: NOTIFY_EVENT_NAMES.map((event) => ({
        event,
        channels: { app: !off?.has(`${event}:app`), push: !off?.has(`${event}:push`), ...Object.fromEntries(hooks.map((c) => [c.name, store!.wants(subject, event, c)])) },
      })),
      ...(chat ? { webhooks: this.webhooksOf(subject, hooks), own_most: OWN_MOST } : {}),
    };
  }

  /** The webhooks in `me.notifications`, each as the person reads it. */
  private webhooksOf(subject: string, hooks: ReturnType<FakeChannels["forPerson"]>): Array<Record<string, unknown>> {
    const store = this.channels;
    return hooks.map((c) => ({
      name: c.name,
      scope: c.owner ? "person" : c.team ? "team" : "organisation",
      team: c.team,
      state: c.state,
      default_on: c.default_on,
      handle: store.handleOf(subject, c.name),
      ...(c.owner
        ? { label: c.name.split(".")[0], host: c.url ? new URL(c.url).hostname : null, preset: c.preset, template: c.template, gone_reason: c.gone_reason, key_version: c.key.version }
        : {}),
    }));
  }

  /**
   * A run of a trigger that names `subject` ended, and the trigger asks for them to hear:
   * told on their open watches as `trigger.run_ended`, unless they turned that off for
   * themselves (a failed run is a choice of its own). A plane from before the choices tells
   * every one. Whether anybody was told.
   */
  endRun(subject: string, ended: Record<string, unknown>): boolean {
    const event = ended["state"] === "failed" ? "run_failed" : "run_ended";
    if (!this.opts.beforeNotifications && this.notificationsOff.get(subject)?.has(`${event}:app`)) return false;
    const told = this.tellWatches(subject, "trigger.run_ended", ended);
    this.delivered(subject, { event, session_id: ended["session_id"], team: ended["team"], trigger: ended["trigger"] }, told);
    return told;
  }

  /**
   * One of the plane's own sessions of `subject`'s waited for them, ended a turn or stopped a
   * loop (troupe #1345): told on their open watches as `notifications.event` in the fixed
   * shape, unless they turned it off, and recorded as `me.notifications.deliveries` lists it.
   * Whether anybody was told.
   */
  sessionEvent(subject: string, e: { id: string; event: string; session_id: string; team?: string | null; state?: string | null; reason?: string | null }): boolean {
    if (this.opts.beforeNotificationEvents || this.notificationsOff.get(subject)?.has(`${e.event}:app`)) return false;
    const payload = { team: null, trigger: null, state: null, reason: null, link: `/app#/session/${e.session_id}`, at: new Date().toISOString(), ...e };
    const told = this.tellWatches(subject, "notifications.event", payload);
    this.delivered(subject, payload, told);
    // Each webhook channel the person chose for it, theirs or a team's, as the plane posts it.
    const store = this.channels;
    for (const c of store.forPerson(this.teamsOf(subject), subject)) {
      if (!store.wants(subject, e.event, c) || (c.team && c.team !== (e.team ?? null))) continue;
      const ended = store.deliver(c);
      this.delivered(subject, payload, ended.state === "delivered", c.name, ended);
    }
    return told;
  }

  /** Record a delivery on `app`: told where a watch was open, not told after three attempts where none was; on another instance, as it `ended`. */
  delivered(subject: string, e: Record<string, unknown>, told: boolean, instance = "app", ended?: { state: string; reason: string | null }): void {
    if (this.opts.beforeNotificationEvents) return;
    const list = this.deliveries.get(subject) ?? [];
    this.deliveries.set(subject, list);
    list.unshift({
      id: `d-${list.length + 1}-${instance}`,
      event: e["event"],
      instance,
      state: ended?.state ?? (told ? "delivered" : "undelivered"),
      attempts: told || ended?.state === "gone" ? 1 : 3,
      reason: ended ? ended.reason : told ? null : "no app was open",
      session_id: e["session_id"] ?? null,
      team: e["team"] ?? null,
      trigger: e["trigger"] ?? null,
      at: new Date().toISOString(),
    });
  }

  /** Send one notification to each open watch of a person's; whether there was one. */
  private tellWatches(subject: string, method: string, params: unknown): boolean {
    let told = false;
    for (const w of this.watches) {
      if (w.subject !== subject || w.ws.readyState !== w.ws.OPEN) continue;
      w.ws.send(JSON.stringify({ jsonrpc: "2.0", method, params }));
      told = true;
    }
    return told;
  }

  /** Tell every watch whose list this changed, the offers and the invitations each. */
  private changed(): void {
    for (const w of this.watches) {
      const open = w.ws.readyState === w.ws.OPEN;
      const invites = this.invitesTo(w.subject);
      const invited = JSON.stringify(invites);
      if (invited !== w.invited) {
        w.invited = invited;
        if (open) w.ws.send(JSON.stringify({ jsonrpc: "2.0", method: "invites.changed", params: { invites } }));
      }
      const sessions = this.remoteRows(w.subject);
      const said = JSON.stringify(sessions);
      if (said === w.sent) continue;
      w.sent = said;
      if (open) w.ws.send(JSON.stringify({ jsonrpc: "2.0", method: "remote.changed", params: { sessions } }));
    }
  }

  /**
   * Invite `subject` into a session by name, as `session.invite` does: one the fake holds,
   * or, with `kind: "private"`, somebody's private session it only lists (troupe #765).
   */
  invite(
    sessionId: string,
    subject: string,
    role: "observe" | "control",
    by: string,
    meta: { kind?: "team" | "private"; title?: string; ownerName?: string; displayName?: string; byName?: string; offered?: boolean } = {},
  ): Invited {
    const row = this.rows.get(sessionId);
    const invited: Invited = {
      session_id: sessionId,
      subject,
      display_name: meta.displayName ?? this.people.find((p) => p.subject === subject)?.display_name ?? subject,
      role,
      kind: meta.kind ?? "team",
      title: meta.title ?? row?.title ?? null,
      profile: meta.kind === "private" ? null : (row?.profile ?? null),
      owner: row?.owner ?? by,
      owner_name: meta.ownerName ?? row?.owner ?? by,
      invited_by: by,
      invited_by_name: meta.byName ?? meta.ownerName ?? by,
      invited_at: new Date(Date.now() + ++this.counter).toISOString(),
      ...(meta.kind === "private" ? { offered: meta.offered === true } : {}),
    };
    const of = this.invitations.get(sessionId) ?? new Map<string, Invited>();
    of.set(subject, invited);
    this.invitations.set(sessionId, of);
    this.changed();
    return invited;
  }

  /** A private session's owner offered it for steering, or withdrew it: its invitations say so. */
  offered(sessionId: string, offered: boolean): void {
    for (const i of this.invitations.get(sessionId)?.values() ?? []) i.offered = offered;
    this.changed();
  }

  /** Take an invitation back, as `session.uninvite` does. */
  uninvite(sessionId: string, subject: string): boolean {
    const gone = this.invitations.get(sessionId)?.delete(subject) ?? false;
    this.changed();
    return gone;
  }

  /** The invitations to a person, as `invites.list` answers them. */
  private invitesTo(subject: string): Array<Record<string, unknown>> {
    return [...this.invitations.values()].flatMap((of) => {
      const i = of.get(subject);
      if (!i) return [];
      const { subject: _who, display_name: _name, ...invitation } = i;
      return [invitation];
    });
  }

  /** Whom a session is shared with, as `session.invites` lists them. */
  private inviteesOf(sessionId: string): Array<Record<string, unknown>> {
    return [...(this.invitations.get(sessionId)?.values() ?? [])].map((i) => ({
      subject: i.subject,
      display_name: i.display_name,
      email: this.people.find((p) => p.subject === i.subject)?.email ?? null,
      role: i.role,
      invited_by: i.invited_by,
      invited_at: i.invited_at,
    }));
  }

  static async start(opts: PlaneOptions): Promise<FakePlane> {
    const p = new FakePlane(opts);
    // What a pod asks over its control link for `fs.upload` with `artifact` (troupe #920):
    // the version's files, read as the person who asked, and nothing for one they may not see.
    opts.worker.artifactSource ??= (subject, id, version) => {
      const a = p.artifacts.get(id);
      if (!a || !p.mayRead(a, subject)) return null;
      const n = version ?? a.pinned ?? a.versions[a.versions.length - 1]!.n;
      const v = a.versions.find((x) => x.n === n);
      return v ? { id: a.id, title: a.title, version: v.n, files: v.files.map((f) => ({ path: f.path, text: f.content })) } : null;
    };
    await new Promise<void>((r) => p.server.listen(0, "127.0.0.1", r));
    p.url = `http://127.0.0.1:${(p.server.address() as AddressInfo).port}`;
    return p;
  }

  get baseUrl(): string {
    return this.url;
  }

  /** Change the version policy from now on, as an administrator does on the console. */
  setClientVersions(versions: NonNullable<PlaneOptions["clientVersions"]>): void {
    this.opts.clientVersions = versions;
  }

  /**
   * Sign the version policy from now on with a key of the plane's own, a new one each call
   * (a rotation), served at `/.well-known/troupe-signing-key`, as the plane does (#657).
   * Answers the key as a client pins it.
   */
  async sign(): Promise<{ algorithm: string; public_key: string; fingerprint: string }> {
    const pair = (await crypto.subtle.generateKey({ name: "Ed25519" }, true, ["sign", "verify"])) as CryptoKeyPair;
    const raw = new Uint8Array(await crypto.subtle.exportKey("raw", pair.publicKey));
    const publicKey = Buffer.from(raw).toString("base64");
    const digest = Buffer.from(await crypto.subtle.digest("SHA-256", raw)).toString("base64").replace(/=+$/, "");
    this.signing = { publicKey, privateKey: pair.privateKey, fingerprint: `SHA256:${digest}` };
    return { algorithm: "ed25519", public_key: publicKey, fingerprint: this.signing.fingerprint };
  }

  // As `Troupe.Protocol.PlaneSignature` lays it out: canonical JSON of the kind, the plane,
  // the window and the body, signed as it is.
  private async signed(kind: string, answer: Record<string, unknown>, body: Record<string, unknown>): Promise<Record<string, unknown>> {
    if (!this.signing) return answer;
    const canonical = (v: unknown): string =>
      Array.isArray(v)
        ? `[${v.map(canonical).join(",")}]`
        : v && typeof v === "object"
          ? `{${Object.keys(v as object)
              .sort()
              .map((k) => `${JSON.stringify(k)}:${canonical((v as Record<string, unknown>)[k])}`)
              .join(",")}}`
          : JSON.stringify(v ?? null);
    const now = new Date();
    const document = canonical({
      kind,
      plane: this.url,
      signed_at: now.toISOString().replace(/\.\d+Z$/, "Z"),
      expires_at: new Date(now.getTime() + (kind === "update_required" ? 3600 : 7 * 24 * 3600) * 1000).toISOString().replace(/\.\d+Z$/, "Z"),
      body,
    });
    const signature = Buffer.from(await crypto.subtle.sign({ name: "Ed25519" }, this.signing.privateKey, new TextEncoder().encode(document))).toString("base64");
    return { ...answer, signed: { algorithm: "ed25519", fingerprint: this.signing.fingerprint, document, signature } };
  }

  async stop(): Promise<void> {
    for (const w of this.watches) w.ws.terminate();
    this.watches.clear();
    if (this.wss) await new Promise<void>((r) => this.wss!.close(() => r()));
    // Ends what a page left open, a request its unmount cut off, which a close waits for.
    const closed = new Promise<void>((r) => this.server.close(() => r()));
    this.server.closeAllConnections();
    await closed;
  }

  /**
   * Put a session on the worker and in the index, as `session.create` would. Its ids are
   * `s-p-<n>`, apart from the fake daemon's `s-l-<n>`, so a list holding both shows each.
   * `prompt` is its first turn.
   */
  seed(
    owner: string,
    params: {
      id?: string;
      profile?: string;
      title?: string;
      agent?: string | null;
      origin?: Row["origin"];
      prompt?: string;
      visibility?: string;
      lifespan?: Row["lifespan"];
      sensitive?: Row["sensitive"];
    } = {},
  ): Row {
    const id = params.id ?? `s-p-${++this.counter}`;
    const row: Row = { ...this.blankRow(id, owner, params.profile ?? "dev", params.title ?? null), agent: params.agent ?? null };
    if (params.visibility) row.visibility = params.visibility;
    if (params.lifespan) row.lifespan = params.lifespan;
    if (params.origin) row.origin = params.origin;
    if (params.sensitive) row.sensitive = params.sensitive;
    this.rows.set(id, row);
    this.activate(row, params.prompt);
    // A seeded mark is in its log too, as the pod wrote it at the call.
    if (params.sensitive) {
      const { at, by, how } = params.sensitive;
      const data = how === "call" ? { at, by, how, rule: `mcp(${by.replace(/^mcp\./, "").split(".")[0]}.*)`, call_id: "call_seed" } : { at, by, how };
      this.opts.worker.sessions.get(row.id)?.log.append("session_marked_sensitive", data, { kind: "system" });
    }
    return row;
  }

  /** Mark a row sensitive by hand, once: the row, and the log's line the pod writes. */
  private markSensitive(row: Row, subject: string): void {
    if (row.sensitive) return;
    const at = new Date().toISOString().replace(/\.\d+Z$/, "Z");
    row.sensitive = { at, by: subject, how: "person" };
    const name = this.nameOf(subject);
    this.opts.worker.sessions.get(row.id)?.log.append("session_marked_sensitive", { at, by: subject, how: "person", ...(name ? { display_name: name } : {}) }, { kind: "system" });
  }

  /**
   * A share of a sensitive session beyond who reads it now, as the profile's `sharing`
   * says: null to go on, an error under `deny`, and under `ask` the hold's answer, nothing
   * applied. A team administrator's own share is not held.
   */
  private sensitiveShare(
    row: Row,
    subject: string,
    kind: HeldShare["kind"],
    params: Record<string, unknown>,
  ): { result: unknown } | { error: { code: number; message: string; data?: unknown } } | null {
    if (!row.sensitive) return null;
    const sharing = this.opts.sensitiveSharing ?? "allow";
    if (sharing === "allow") return null;
    const team = this.teamsOf(row.owner)[0] ?? null;
    if (sharing === "deny") {
      const readers = row.visibility === "team" && team ? `the team that already reads it, ${team}` : "the people who already read it";
      return { error: { code: -32004, message: "forbidden", data: { reason: `This session is sensitive and ${row.profile} does not allow sharing it outside ${readers}`, setting: "sensitive.sharing" } } };
    }
    if (this.opts.teamAdmins?.includes(subject)) return null;
    const request: HeldShare = {
      id: `share-${++this.counter}`,
      session_id: row.id,
      team,
      kind,
      params,
      requested_by: subject,
      state: "pending",
      decided_by: null,
      decided_at: null,
      at: new Date().toISOString(),
    };
    this.shareRequests.push(request);
    return {
      result: {
        waiting: true,
        reason: "This session is sensitive, so sharing it wider is waiting on a team administrator: the people who read it now go on reading it",
        share_request: request,
      },
    };
  }

  /**
   * Place a row's session on the worker: as the row's agent, or, for a row with none (a
   * seeded one, standing in for a row from before the plane kept one), the profile's
   * default, never the pod's own.
   */
  private activate(row: Row, prompt?: string): void {
    const agent = row.agent ?? defaultAgent(this.agentsOf(row.profile, row.owner));
    const ownerName = this.nameOf(row.owner);
    this.opts.worker.createSession(row.id, { profile: row.profile, ...(agent ? { agent } : {}), ...(prompt ? { prompt, owner: row.owner, ...(ownerName ? { ownerName } : {}) } : {}) });
  }

  /**
   * A person's name as the plane's identity record has it (troupe #931): one a test or the
   * fake deployment set in `names`, one `people.search` finds, or the one they signed in
   * with. Undefined where none is more than the subject again.
   */
  nameOf(subject: string): string | undefined {
    const tokens = [...this.tokens.values()].filter((t) => t.subject === subject);
    const name = this.names.get(subject) ?? this.people.find((p) => p.subject === subject)?.display_name ?? tokens.at(-1)?.name;
    return name && name !== subject ? name : undefined;
  }

  /** The names the identity record holds for people who have not signed in here, by subject. */
  names = new Map<string, string>();

  /** How long a waiting create says to wait before asking again, in milliseconds. */
  retryAfterMs = 50;

  /** Every `token.mint` asked, by session: what a client waiting for a place re-asks. */
  readonly mints: string[] = [];

  /** Say how full a profile is from now on, as `room` does at the start. */
  setRoom(profile: string, room: { capacity: number; active: number; max_sessions?: number | null; gone?: number }): void {
    this.opts.room = { ...(this.opts.room ?? {}), [profile]: room };
  }

  /** Waiting sessions the plane has given a pod, which that pod is still starting. */
  private readonly onPod = new Set<string>();

  /**
   * Give a session that waits for a place a pod, which has not made it yet: the plane still
   * answers `pending`, as `step: pod_starting`, until `placeWaiting`.
   */
  givePod(id: string): void {
    if (this.rows.get(id)?.state === "pending") this.onPod.add(id);
  }

  /** What a session still waiting is answered, for the half of the wait it is in. */
  private waitingFor(row: { id: string; epoch: number; profile: string }, epoch = row.epoch): Record<string, unknown> {
    const starting = this.onPod.has(row.id);
    return {
      session_id: row.id,
      epoch,
      state: "pending",
      mode: "waiting",
      step: starting ? "pod_starting" : "waiting_for_a_pod",
      reason: starting ? "the pod is starting the session" : `waiting for a free place on ${row.profile}`,
      retry_after_ms: this.retryAfterMs,
    };
  }

  /** Give a session that waits for a place its place, as the scaler does when room comes. */
  placeWaiting(id: string): void {
    const row = this.rows.get(id);
    if (!row || row.state !== "pending") return;
    this.onPod.delete(id);
    row.state = "active";
    // The prompt it held while it waited is its first turn now.
    const prompt = this.heldPrompts.get(id);
    this.heldPrompts.delete(id);
    this.activate(row, prompt);
  }

  /** What a waiting session holds to start with, by id. */
  private readonly heldPrompts = new Map<string, string>();

  /** The teams creates named, in order: whose each session was started for. */
  readonly createdFor: string[] = [];

  /** The visibility each create was made with, in order, the plane's default where it named none. */
  readonly createdVisibility: string[] = [];
  /** The lifespan each `session.create` asked for, `null` where it named none (troupe #1209). */
  readonly createdLifespan: Array<string | null> = [];
  /** Whether each `session.create` asked for a sensitive session (troupe #1239). */
  readonly createdSensitive: boolean[] = [];
  /** The shares of sensitive sessions held for a team administrator, every state, oldest first. */
  readonly shareRequests: HeldShare[] = [];
  /** The sessions erased through `session.erase`, in order. */
  readonly erased: string[] = [];

  /** Whether a person sees a session: its owner, one invited into it, or anyone where it is the team's. */
  private sees(row: Row, subject: string): boolean {
    return row.visibility !== "private" || row.owner === subject || this.invitations.get(row.id)?.has(subject) === true;
  }

  private agentsOf(profile: string, subject: string): string[] {
    const set = this.opts.agents?.[profile];
    if (set) return set;
    const spec = (this.opts.profileSpecs ?? exampleProfiles()).find((p) => p.name === profile);
    const view = spec ? composeProfile(spec, { teams: this.teamsOf(subject) }, { capacity: 0, active_sessions: 0 }) : null;
    return view ? view.agents.filter((a) => a.mode === "primary").map((a) => a.name) : ["build", "plan"];
  }

  /** How full a profile is: what a test set, else 8 places and its own active sessions, which `profiles.list` and `profile.get` both answer. */
  private roomOf(profile: string): { capacity: number; active: number; max_sessions?: number | null; gone?: number } {
    return this.opts.room?.[profile] ?? { capacity: 8, active: [...this.rows.values()].filter((r) => r.profile === profile && r.state === "active").length };
  }

  private blankRow(id: string, owner: string, profile: string, title: string | null): Row {
    return {
      id,
      owner,
      profile,
      // A seeded row stands for a team's session, as the lists the tests read were made of.
      visibility: "team",
      title,
      agent: null,
      state: "active",
      status: "idle",
      failed_reason: null,
      has_prompt: false,
      epoch: 1,
      pinned: false,
      archived: false,
      reviewed_by: null,
      origin: { kind: "user" },
      created_at: Date.now() + this.counter,
      bundle_version: this.bundleCurrent.get(profile) ?? 3,
      bundle_raise_to: null,
      lifespan: "normal",
      repositories: [],
      sensitive: null,
    };
  }

  /**
   * The version each profile's channel would start a session on now, by profile: 3 where
   * none is set, the version the worker's `agent_started` names. A test or the fake
   * deployment publishes a newer one by setting it, which leaves running sessions behind.
   */
  readonly bundleCurrent = new Map<string, number>();

  /**
   * Sessions whose pod the operator reports behind their profile, by id (troupe #1482): a
   * raise there moves the session to a current pod, and its answer's `moved` says so.
   */
  readonly podBehind = new Set<string>();

  /** Whether this plays a plane whose triggers are a repository's, for a yes to a proposal (troupe #1208). */
  proposalsGitops = false;

  /** Each yes to a proposal this plane took: the session, the proposal and the edits sent. */
  readonly proposalsAccepted: Array<{ session: string; id: string; edits: Record<string, unknown>; run_now?: boolean }> = [];

  /**
   * The people's own triggers (troupe #1235) where there is no administrative half; with one
   * they are its trigger rows, so the console's Triggers page and the person's list agree.
   */
  readonly ownTriggerRows: FakeTrigger[] = [];

  /** Whether a person's own triggers are a repository's here, with no administrative half to say so. */
  ownTriggersGitops = false;

  /** The teams that do not let their members schedule a trigger of their own. */
  readonly ownTriggersNoScheduling = new Set<string>();

  /** The servers on a person's profiles that act as them, as `me.connections.list` answers them. */
  readonly connectionsOf = new Map<string, FakeConnection[]>();

  /** Give `owner` a connection: a server of a profile, connected or not. */
  seedConnection(owner: string, fields: Partial<FakeConnection> & { server: string }): FakeConnection {
    const row: FakeConnection = { profile: "dev", slot: fields.server, connected: false, kind: "value", updated_at: null, summary: null, host: `mcp.${fields.server}.example`, ...fields };
    this.connectionsOf.set(owner, [...(this.connectionsOf.get(owner) ?? []), row]);
    return row;
  }

  /** What the people did to their own triggers, with no administrative half to record it. */
  readonly ownTriggerAudit: Array<{ actor: string; action: string; subject: string; detail: Record<string, unknown> }> = [];

  /** The rows a person's own triggers are among. */
  get triggerRows(): FakeTrigger[] {
    return this.opts.admin?.triggerRows ?? this.ownTriggerRows;
  }

  /** One of `owner`'s own triggers, as a yes of theirs would have made it. */
  seedOwnTrigger(owner: string, fields: Partial<FakeTrigger> & { name: string; team?: string; cron?: string }): FakeTrigger {
    const row = { ...ownTriggerRow({ team: fields.team ?? this.teamsOf(owner)[0] ?? "core", name: fields.name, owner, cron: fields.cron ?? "0 6 * * 1", profile: fields.profile ?? "dev", session_id: fields.made?.session_id ?? `s-${fields.name}`, artifact_id: fields.made?.artifact_id ?? null }), ...fields };
    this.triggerRows.push(row);
    return row;
  }

  /** A laptop's session, offered by `owner` and shared as `shares` says, its laptop online. */
  relay(
    owner: string,
    params: { id?: string; ownerName?: string; workspace?: string; shares?: Relayed["shares"]; private?: boolean } = {},
  ): Relayed {
    const id = params.id ?? `s-laptop-${++this.counter}`;
    const offer: Relayed = {
      id,
      owner,
      ownerName: params.ownerName ?? owner,
      workspace: params.workspace ?? "project",
      shares: params.shares ?? [],
      offlineSince: null,
      offeredAt: new Date(Date.now() + this.counter).toISOString(),
      ...(params.private ? { private: true } : {}),
    };
    this.relayed.set(id, offer);
    this.opts.worker.createSession(id, { profile: "build" });
    this.changed();
    return offer;
  }

  /** The laptop went: offline since now, or `at`; `null` brings it back. */
  offline(id: string, at: string | null = new Date().toISOString()): void {
    const offer = this.relayed.get(id);
    if (!offer) throw new Error(`no relayed session ${id}`);
    offer.offlineSince = at;
    this.changed();
  }

  /**
   * The laptop went with views open, as the plane says it (troupe #932): offline since now
   * and paused for `reason`, and every view open on it is sent `offer_paused` and kept.
   */
  pause(id: string, reason: "stopped" | "offline" = "offline"): void {
    const offer = this.relayed.get(id);
    if (!offer) throw new Error(`no relayed session ${id}`);
    offer.offlineSince = new Date().toISOString();
    offer.paused = reason;
    this.opts.worker.pauseRelay(id, reason);
    this.changed();
  }

  /** The paused laptop is back: online, and each view is sent `offer_resumed` and ends, to be opened again. */
  resume(id: string): void {
    const offer = this.relayed.get(id);
    if (!offer) throw new Error(`no relayed session ${id}`);
    offer.offlineSince = null;
    delete offer.paused;
    this.opts.worker.resumeRelay(id);
    this.changed();
  }

  /** The laptop's person withdrew it: gone from every list. */
  withdraw(id: string): void {
    this.relayed.delete(id);
    this.changed();
  }

  /** The laptop's person shared it anew. */
  share(id: string, shares: Relayed["shares"]): void {
    const offer = this.relayed.get(id);
    if (!offer) throw new Error(`no relayed session ${id}`);
    offer.shares = shares;
    this.changed();
  }

  /** The person's `remote.list`, as the plane answers it. */
  private ownOf(subject: string): OwnMemory {
    return this.own.get(subject) ?? { version: 0, text: "", changed_by: null, changed_at: null };
  }

  /** A person's own memory saved: the version in force here, and every version where an admin fake keeps them for `admin.memory.person`. */
  private keepOwn(subject: string, now: { version: number; text: string; changed_by: string; changed_at: string }): void {
    this.own.set(subject, now);
    const admin = this.opts.admin;
    if (admin) admin.personal.set(subject, [...(admin.personal.get(subject) ?? []), now]);
  }

  private ownJson(own: OwnMemory): Record<string, unknown> {
    return { ...own, hash: own.version ? `sha256:own-${own.version}` : null, bytes: new TextEncoder().encode(own.text).length, limit: 8192 };
  }

  /** Whether this person may see this artifact: their own, the organisation's, a profile of theirs, or a link's. */
  mayRead(a: FakeArtifact, subject: string): boolean {
    return this.roleOf(a, subject) !== null;
  }

  /** The teams this person is in: their own where named (`join` names more), else the ones everybody here is in. */
  teamsOf(subject: string): string[] {
    return this.opts.memberOf?.[subject] ?? this.opts.teams ?? ["core"];
  }

  /** Put a person in these teams and no other from now on, as the identity provider's groups would. */
  join(subject: string, teams: string[]): void {
    this.opts.memberOf = { ...(this.opts.memberOf ?? {}), [subject]: teams };
  }

  /** Every team there is here, for a platform admin to give an artifact to. */
  private allTeams(): string[] {
    return [...new Set([...(this.opts.teams ?? ["core"]), ...Object.values(this.opts.memberOf ?? {}).flat(), ...(this.opts.admin?.teams.keys() ?? [])])];
  }

  /** Whether this person administers a team: its admin, or a platform admin. */
  private teamAdmin(team: string, subject: string): boolean {
    return this.opts.admin?.role(subject) === "platform_admin" || (this.opts.admin?.teams.get(team)?.admins.includes(subject) ?? false);
  }

  /** Whether this person owns it: the person who published it, or any member or administrator of the team that owns it. */
  private owns(a: FakeArtifact, subject: string): boolean {
    if (a.owner_team) return this.teamsOf(subject).includes(a.owner_team) || (this.opts.admin?.teams.get(a.owner_team)?.admins.includes(subject) ?? false);
    return a.owner.subject === subject;
  }

  /** What this person is to it: its owner, an edit link's holder, or one who may view it. */
  private roleOf(a: FakeArtifact, subject: string): "owner" | "edit" | "comment" | "view" | null {
    if (this.owns(a, subject)) return "owner";
    const linked = this.linkRole(a, subject);
    if (linked === "edit" || linked === "comment") return linked;
    if (linked === "view" || this.forThem(a, subject)) return "view";
    return null;
  }

  /** Whether it is for somebody this person is: the organisation, or a team of theirs that reads it. */
  private forThem(a: FakeArtifact, subject: string): boolean {
    if (a.visibility === "organisation") return true;
    return readersOf(a).some((t) => this.teamsOf(subject).includes(t));
  }

  /** The gallery tab it is under for this person, as the plane says it. */
  private scopeOf(a: FakeArtifact, subject: string): string {
    if (this.owns(a, subject)) return a.visibility === "private" && readersOf(a).length === 0 ? "private" : "mine";
    const theirs = readersOf(a).find((t) => this.teamsOf(subject).includes(t));
    if (theirs) return `team:${theirs}`;
    if (a.visibility === "organisation") return "organisation";
    if (this.linkRole(a, subject) !== null) return "shared";
    return readersOf(a)[0] ? `team:${readersOf(a)[0]}` : a.visibility;
  }

  /** Whether this person administers a team that reads it. */
  private administers(a: FakeArtifact, subject: string): boolean {
    return readersOf(a).some((t) => this.opts.admin?.teams.get(t)?.admins.includes(subject) ?? false);
  }

  /** The teams this person may give an artifact to: theirs, and those granted the profile its session ran on. */
  private mayAdd(a: FakeArtifact, subject: string): string[] {
    const granted = a.origin.profile ? (this.opts.profileTeams?.[a.origin.profile] ?? []) : [];
    return [...new Set([...this.teamsOf(subject), ...granted])].sort();
  }

  /** Who reads it, as `artifact.access.get` answers it. */
  private accessJson(a: FakeArtifact): Record<string, unknown> {
    const people = [...(this.named.get(a.id) ?? new Map()).entries()].map(([s, g]) => ({ subject: s, display_name: this.nameOf(s), role: g.role }));
    const links = [...this.shares.values()].filter((sh) => sh.artifact === a.id).map((sh) => this.shareJson(sh));
    const teams = readersOf(a);
    const live = links.filter((l) => l["state"] === "live").length;
    const words = [a.visibility === "organisation" ? "the whole organisation" : null, teams.length === 1 ? `the ${teams[0]} team` : teams.length > 1 ? `the ${teams.join(" and ")} teams` : null, people.length > 0 ? `${people.length} ${people.length === 1 ? "person" : "people"}` : null].filter(Boolean).join(" and ");
    return {
      id: a.id,
      owner: a.owner,
      owner_team: a.owner_team ?? null,
      teams: teams.map((name) => ({ name, granted_by: a.owner.subject, at: a.created_at })),
      people,
      organisation: a.visibility === "organisation",
      links,
      words: (words || "nobody else") + (live > 0 ? `; ${live === 1 ? "a view link" : `${live} view links`}` : ""),
    };
  }

  /**
   * `artifact.access.set`: the owner's, each part named the whole of that part, applied as the
   * difference; a team the owner may not give it to refuses the whole change; one that adds
   * readers to an artifact of a sensitive session waits for a team administrator, or is
   * refused, by its rule. No version is made.
   */
  private setAccess(a: FakeArtifact, subject: string, params: Record<string, unknown>): { result: unknown } | { error: { code: number; message: string; data?: unknown } } {
    if (!this.owns(a, subject)) return { error: { code: -32004, message: "forbidden", data: { id: a.id, reason: "only its owner changes who reads an artifact" } } };
    const teams = Array.isArray(params["teams"]) ? params["teams"].map(String) : null;
    const people = Array.isArray(params["people"]) ? (params["people"] as Array<{ subject: string; role: "view" | "comment" | "edit" }>) : null;
    const organisation = typeof params["organisation"] === "boolean" ? params["organisation"] : null;
    const may = this.mayAdd(a, subject);
    const added = (teams ?? []).filter((t) => !readersOf(a).includes(t));
    const refused = added.filter((t) => !may.includes(t));
    if (refused.length > 0) {
      const profile = a.origin.profile ? ` and teams granted profile ${a.origin.profile}, which its session ran on` : "";
      return { error: { code: -32004, message: "forbidden", data: { teams: refused, reason: `you may not give it to ${refused.map((t) => `team ${t}`).join(" and ")}: an artifact goes to teams you are in${profile}; you may give it to ${may.join(", ")}` } } };
    }
    const there = this.named.get(a.id) ?? new Map<string, { role: "view" | "comment" | "edit"; granted_by: string; granted_at: string }>();
    const widens = added.length > 0 || (organisation === true && a.visibility !== "organisation") || (people ?? []).some((p) => there.get(p.subject)?.role !== p.role);
    if (widens && a.sharing === "deny") return { error: { code: -32004, message: "forbidden", data: { setting: "sensitive.sharing", reason: "This session is sensitive and its profile does not allow sharing it beyond the people who already read it" } } };
    if (widens && a.sharing === "ask") return { result: { waiting: true, reason: "This session is sensitive, so sharing it wider is waiting on a team administrator: the people who read it now go on reading it", share_request: { id: `share-${++this.counter}`, state: "pending" } } };
    for (const p of people ?? []) if (!this.people.some((x) => x.subject === p.subject) && !Object.values(this.opts.profilePeople ?? {}).flat().some((x) => x.subject === p.subject)) return { error: { code: -32005, message: "not_found", data: { person: p.subject, reason: "nobody of that name is a person of this plane" } } };
    if (teams) a.teams = teams;
    if (organisation !== null) a.visibility = organisation ? "organisation" : "private";
    if (people) {
      const next = new Map<string, { role: "view" | "comment" | "edit"; granted_by: string; granted_at: string }>();
      for (const p of people) next.set(p.subject, there.get(p.subject)?.role === p.role ? there.get(p.subject)! : { role: p.role, granted_by: subject, granted_at: "2026-10-25T12:00:00Z" });
      this.named.set(a.id, next);
    }
    return { result: { ...this.accessJson(a), may_add: may } };
  }

  /**
   * Whether this person may move it between a person and a team: the owning person or a
   * platform admin gives one a person owns to a team; an admin of the owning team or a
   * platform admin takes a team's back.
   */
  private mayTransfer(a: FakeArtifact, subject: string): boolean {
    if (a.owner_team) return this.teamAdmin(a.owner_team, subject);
    return a.owner.subject === subject || this.opts.admin?.role(subject) === "platform_admin";
  }

  /**
   * `artifact.transfer`: to a team the owning person is in (a platform admin to any team), or
   * back to the caller from the team that owns it, by its admin or a platform admin.
   */
  private transfer(a: FakeArtifact, subject: string, name: string, to: unknown): { result: unknown } | { error: { code: number; message: string; data?: unknown } } {
    const forbidden = (reason: string) => ({ error: { code: -32004, message: "forbidden", data: { id: a.id, reason } } });
    if (to === "me") {
      if (!a.owner_team) return { error: { code: -32602, message: "invalid_params", data: { id: a.id, reason: "this artifact is not a team's, so there is nothing to take back" } } };
      if (!this.teamAdmin(a.owner_team, subject)) return forbidden(`only an administrator of team ${a.owner_team}, or a platform administrator, takes an artifact back from the team`);
      a.owner = { subject, display_name: name };
      a.owner_team = null;
      return { result: { ...this.artifactJson(a, subject), versions: this.artifactVersions(a) } };
    }
    if (typeof to !== "string" || !to.startsWith("team:") || to.length === "team:".length) {
      return { error: { code: -32602, message: "invalid_params", data: { reason: "to must be me or team:<name>" } } };
    }
    const team = to.slice("team:".length);
    const admin = this.opts.admin?.role(subject) === "platform_admin";
    if (a.owner_team) return forbidden(`team ${a.owner_team} owns it; an admin of that team takes it back first`);
    if (!admin && a.owner.subject !== subject) return forbidden("only its owner gives an artifact to a team");
    if (!admin && !this.teamsOf(subject).includes(team)) return forbidden(`you are not in team ${team}, so you cannot give it to that team; you are in ${this.teamsOf(subject).map((t) => `team:${t}`).join(", ")}`);
    if (admin && !this.allTeams().includes(team)) return { error: { code: -32005, message: "not_found", data: { team } } };
    a.owner_team = team;
    a.team = team;
    return { result: { ...this.artifactJson(a, subject), versions: this.artifactVersions(a) } };
  }

  /**
   * `artifact.publish`: a new artifact, private unless said, the team's when published for
   * a team unless the publisher says `me`; with `id` the next version of one of theirs.
   */
  private publishNew(subject: string, name: string, params: Record<string, unknown>): { result: unknown } | { error: { code: number; message: string; data?: unknown } } {
    const visibility = typeof params["visibility"] === "string" ? params["visibility"] : "private";
    if (visibility !== "private" && visibility !== "organisation") return { error: { code: -32602, message: "invalid_params", data: { reason: `visibility is private or organisation, not ${JSON.stringify(visibility)}; the teams that read it are teams, and artifact.access.set changes them` } } };
    const teams = Array.isArray(params["teams"]) ? params["teams"].map(String) : [];
    const files = ((params["files"] as Array<{ path: string; bytes: string; content_type?: string }> | undefined) ?? []).map((f) => ({ path: f.path, content_type: f.content_type ?? (f.path.endsWith(".md") ? "text/markdown" : "text/html"), content: Buffer.from(f.bytes, "base64").toString("utf8") }));
    if (typeof params["id"] === "string") {
      const a = this.artifacts.get(params["id"]);
      if (!a || !this.mayRead(a, subject)) return { error: { code: -32005, message: "not_found" } };
      if (!["owner", "edit"].includes(this.roleOf(a, subject) ?? "")) return { error: { code: -32004, message: "forbidden" } };
      if (params["owner"] !== undefined && params["owner"] !== null) return { error: { code: -32602, message: "invalid_params", data: { reason: "whose an artifact is does not change with a version; artifact.transfer moves it" } } };
      if (params["teams"] !== undefined) return { error: { code: -32602, message: "invalid_params", data: { reason: "a new version keeps who reads it; artifact.access.set changes who does" } } };
      this.publish(a, subject, files, { note: typeof params["note"] === "string" ? params["note"] : null, thumbnail: sentPicture(params) });
      return { result: { ...this.artifactJson(a, subject), blocked: fakeBlocked(files) } };
    }
    const admin = this.opts.admin?.role(subject) === "platform_admin";
    const notMine = teams.filter((t) => !this.teamsOf(subject).includes(t));
    if (notMine.length > 0 && !admin) {
      return { error: { code: -32004, message: "forbidden", data: { reason: `you may not give it to ${notMine.map((t) => `team ${t}`).join(" and ")}: an artifact goes to teams you are in; you may give it to ${this.teamsOf(subject).join(", ")}`, teams: this.teamsOf(subject) } } };
    }
    const forTeam = teams.length === 1 ? teams[0]! : null;
    const owner = params["owner"] ?? "me";
    let ownerTeam: string | null = null;
    if (owner === "team") {
      if (forTeam === null) return { error: { code: -32602, message: "invalid_params", data: { reason: "owner team is the one team in teams, and this names " + (teams.length === 0 ? "none" : `${teams.length}`) + "; name one as owner: team:<name>" } } };
      ownerTeam = forTeam;
    } else if (typeof owner === "string" && owner.startsWith("team:")) {
      ownerTeam = owner.slice("team:".length);
      if (!admin && !this.teamsOf(subject).includes(ownerTeam)) return { error: { code: -32004, message: "forbidden", data: { reason: `you are not in team ${ownerTeam}, so it cannot be that team's` } } };
    } else if (owner !== "me") {
      return { error: { code: -32602, message: "invalid_params", data: { reason: "owner must be me, team or team:<name>" } } };
    }
    const id = `art-${++this.counter}`;
    const a: FakeArtifact = {
      id,
      title: String(params["title"] ?? id),
      kind: params["kind"] === "markdown" || params["kind"] === "file" ? params["kind"] : "html",
      visibility,
      teams,
      owner: { subject, display_name: name },
      owner_team: ownerTeam,
      origin: { session_id: typeof params["session_id"] === "string" ? params["session_id"] : null, profile: null, agent: null, where: "person" },
      team: ownerTeam ?? forTeam ?? this.teamsOf(subject)[0] ?? null,
      created_at: "2026-10-25T10:00:00Z",
      versions: [{ n: 1, files, published_by: { subject, display_name: name }, published_at: "2026-10-25T10:00:00Z", note: typeof params["note"] === "string" ? params["note"] : null, thumbnail: sentPicture(params) }],
    };
    this.artifacts.set(id, a);
    return { result: { ...this.artifactJson(a, subject), blocked: fakeBlocked(files) } };
  }

  /** The administrators' table of artifacts, an artifact's page as they read it, and its takedown (`admin.artifacts.list`, `admin.artifact.get`, `admin.artifact.takedown`). */
  private adminArtifacts(subject: string, method: string, params: Record<string, unknown>): { result: unknown } | { error: { code: number; message: string; data?: unknown } } {
    const role = this.opts.admin?.role(subject) ?? "none";
    if (role === "none") return { error: { code: -32004, message: "forbidden", data: { required_role: "team_admin" } } };
    const mayTake = (a: FakeArtifact) => role === "platform_admin" || this.administers(a, subject);
    if (method === "admin.artifacts.list") {
      const rows = [...this.artifacts.values()].filter(mayTake).map((a) => {
        const latest = a.versions[a.versions.length - 1]!;
        const bytes = latest.files.reduce((n, f) => n + new TextEncoder().encode(f.content).length, 0);
        return { id: a.id, title: a.title, kind: a.kind, visibility: a.visibility, teams: readersOf(a), owner: a.owner, owner_team: a.owner_team ?? null, team: a.team, origin: a.origin, version: latest.n, bytes, total_bytes: bytes, created_at: a.created_at, published_at: latest.published_at, may_take_down: true };
      });
      return { result: rows.sort((x, y) => y.published_at.localeCompare(x.published_at)) };
    }
    const a = this.artifacts.get(String(params["id"] ?? ""));
    if (!a || !mayTake(a)) return { error: { code: -32005, message: "not_found", data: { id: params["id"] } } };
    if (method === "admin.artifact.get") {
      // Its page as its owner's has it, a private one's too, and every read in the audit.
      this.opts.admin?.record(subject, "artifact.read", a.id, { title: a.title, visibility: a.visibility, owner: a.owner.subject });
      const people = [...(this.named.get(a.id) ?? new Map()).entries()].map(([s, g]) => ({ subject: s, display_name: this.nameOf(s), email: this.people.find((p) => p.subject === s)?.email ?? null, ...g }));
      const thread = (this.comments.get(a.id) ?? []).map((c) => ({ ...c, may_edit: false, may_delete: true }));
      const retention = { versions_days: this.opts.retention?.versions_days || null, unopened_days: this.opts.retention?.unopened_days || null };
      return {
        result: {
          ...this.artifactJson(a, subject),
          thumbnail_url: null,
          versions: this.artifactVersions(a),
          retention,
          shares: [...this.shares.values()].filter((sh) => sh.artifact === a.id).map((sh) => this.shareJson(sh)),
          people,
          thread,
          may_open: this.mayRead(a, subject),
        },
      };
    }
    this.artifacts.delete(a.id);
    return { result: { deleted: true, id: a.id } };
  }

  private liveShare(sh: FakeArtifactShare): boolean {
    return !sh.revoked_at && (!sh.expires_at || Date.parse(sh.expires_at) > Date.now());
  }

  /** The strongest role a link this person used, or the owner's naming them, gives: edit above comment above view. */
  private linkRole(a: FakeArtifact, subject: string): "edit" | "comment" | "view" | null {
    const rank = ["view", "comment", "edit"] as const;
    let role: (typeof rank)[number] | null = this.named.get(a.id)?.get(subject)?.role ?? null;
    for (const sh of this.shares.values()) {
      if (sh.artifact !== a.id || !this.liveShare(sh) || !sh.uses.some((u) => u.subject === subject && !u.revoked)) continue;
      if (role === null || rank.indexOf(sh.role) > rank.indexOf(role)) role = sh.role;
    }
    return role;
  }

  private isPublic(a: FakeArtifact): boolean {
    return (this.opts.publicLinks ?? false) && a.public_links !== false && [...this.shares.values()].some((sh) => sh.artifact === a.id && sh.public && this.liveShare(sh));
  }

  private shareJson(sh: FakeArtifactShare): Record<string, unknown> {
    const state = sh.revoked_at ? "revoked" : sh.expires_at && Date.parse(sh.expires_at) <= Date.now() ? "expired" : sh.public && !this.opts.publicLinks ? "switched off" : "live";
    return {
      id: sh.id,
      role: sh.role,
      public: sh.public,
      state,
      expires_at: sh.expires_at,
      revoked_at: sh.revoked_at,
      created_by: sh.created_by,
      created_at: sh.created_at,
      used_by: sh.uses.map((u) => ({ person: { subject: u.subject, display_name: u.subject }, first_used_at: u.at, last_used_at: u.at, revoked_at: u.revoked ? u.at : null })),
    };
  }

  private publish(a: FakeArtifact, subject: string, files: FakeArtifactFile[], extra: Partial<FakeArtifactVersion> = {}): void {
    const n = a.versions[a.versions.length - 1]!.n + 1;
    a.versions.push({ n, files, published_by: { subject, display_name: subject }, published_at: new Date(Date.parse("2026-10-25T10:00:00Z") + n * 60_000).toISOString(), note: null, rolled_back_to: null, ...extra });
  }

  /** An artifact as `artifact.list` answers it to this person: never a file's content. */
  private artifactJson(a: FakeArtifact, subject: string): Record<string, unknown> {
    const latest = a.versions[a.versions.length - 1]!;
    const { versions: _versions, opened_at: _opened, sharing: _sharing, ...shown } = a;
    return {
      ...shown,
      teams: readersOf(a),
      organisation: a.visibility === "organisation",
      goes_at: this.goesAt(a),
      owner_team: a.owner_team ?? null,
      mine: this.owns(a, subject),
      may_transfer: this.mayTransfer(a, subject),
      scope: this.scopeOf(a, subject),
      role: this.roleOf(a, subject),
      version: latest.n,
      current: a.pinned ?? latest.n,
      pinned: a.pinned ?? null,
      may_edit: ["owner", "edit"].includes(this.roleOf(a, subject) ?? ""),
      may_comment: ["owner", "edit", "comment"].includes(this.roleOf(a, subject) ?? ""),
      comments: this.comments.get(a.id)?.length ?? 0,
      commented_at: this.comments.get(a.id)?.at(-1)?.created_at ?? null,
      public_links: a.public_links !== false,
      public: this.isPublic(a),
      kept: this.kept.get(subject)?.has(a.id) ?? false,
      bytes: latest.files.reduce((n, f) => n + new TextEncoder().encode(f.content).length, 0),
      url: `https://artifacts.example.test/a/${a.id}/`,
      // The served version's picture, which this fake serves itself, standing in for the artifacts host.
      thumbnail_url: this.pictureOf(a) ? `${this.baseUrl}/t/${a.id}/${a.pinned ?? latest.n}` : null,
      // What the artifacts host blocks in the served version, as the plane read it at publish.
      blocked_count: fakeBlocked((a.versions.find((v) => v.n === (a.pinned ?? latest.n)) ?? latest).files).length,
      published_at: latest.published_at,
      may_delete: this.owns(a, subject) || this.opts.admin?.role(subject) === "platform_admin" || this.administers(a, subject),
    };
  }

  /** The picture of the version an artifact's address serves, in base64, or none. */
  private pictureOf(a: FakeArtifact, n: number = a.pinned ?? a.versions[a.versions.length - 1]!.n): string | null {
    return a.versions.find((v) => v.n === n)?.thumbnail ?? null;
  }

  /** When the unopened period removes it, as the plane says it: from the later of its last open and its newest version. */
  private goesAt(a: FakeArtifact): string | null {
    const days = this.opts.retention?.unopened_days;
    if (!days) return null;
    const last = Math.max(Date.parse(a.versions[a.versions.length - 1]!.published_at), a.opened_at ? Date.parse(a.opened_at) : 0);
    return new Date(last + days * 86_400_000).toISOString();
  }

  /** When a version goes for its age: never the newest or the pinned one, nor any while that period is off. */
  private versionGoesAt(a: FakeArtifact, v: FakeArtifactVersion): string | null {
    const days = this.opts.retention?.versions_days;
    const newest = a.versions[a.versions.length - 1]!.n;
    if (!days || v.n === newest || v.n === a.pinned) return null;
    return new Date(Date.parse(v.published_at) + days * 86_400_000).toISOString();
  }

  /** Its versions, newest first, each with its files described and none of what they hold. */
  private artifactVersions(a: FakeArtifact): Array<Record<string, unknown>> {
    return [...a.versions]
      .sort((x, y) => y.n - x.n)
      .map((v) => {
        const files = v.files.map((f) => ({ path: f.path, sha256: `sha256:${a.id}-${v.n}-${f.path}`, content_type: f.content_type, bytes: new TextEncoder().encode(f.content).length }));
        return {
          n: v.n,
          hash: `sha256:${a.id}-${v.n}`,
          bytes: files.reduce((n, f) => n + f.bytes, 0),
          files,
          blocked: fakeBlocked(v.files),
          published_by: v.published_by,
          published_at: v.published_at,
          note: v.note ?? null,
          rolled_back_to: v.rolled_back_to ?? null,
          goes_at: this.versionGoesAt(a, v),
          url: `https://artifacts.example.test/a/${a.id}/v${v.n}/`,
        };
      });
  }

  private remoteRows(subject: string): Array<Record<string, unknown>> {
    return [...this.relayed.values()].flatMap((o) => {
      const role = this.relayRole(o, subject);
      if (!role) return [];
      return [
        {
          id: o.id,
          kind: "remote",
          owner: o.owner,
          owner_name: o.ownerName,
          workspace: o.workspace,
          state: o.offlineSince ? "offline" : "online",
          offline_since: o.offlineSince,
          paused: o.offlineSince ? (o.paused ?? "offline") : null,
          offered_at: o.offeredAt,
          private: o.private === true,
          your_role: o.owner === subject ? "owner" : role,
          shares: o.owner === subject ? o.shares : null,
        },
      ];
    });
  }

  private relayRole(offer: Relayed, subject: string): string | null {
    if (offer.owner === subject) return "control";
    return offer.shares.find((s) => s.subject === subject)?.role ?? null;
  }

  /**
   * A turn the harness stopped, as the pod's report leaves the row (Decision 750): the
   * reason and nothing else, and a root that kept crashing asleep after it.
   */
  /** Each session its owner moved to another agent, in order (troupe #1267). */
  readonly agentMoves: Array<{ session_id: string; agent: string; by: string }> = [];

  /** Refusals put in the way of a method's next call, each answered once (`refuseNext`). */
  private readonly refusals = new Map<string, { code: number; message: string; data?: unknown }>();

  /** Answer the next call of `method` with this error instead, once. */
  refuseNext(method: string, error: { code: number; message: string; data?: unknown }): void {
    this.refusals.set(method, error);
  }

  /**
   * A session parked because its pod would not run it as `agent` (troupe #1267): read-only,
   * saying why, as a wake its pod refused leaves it.
   */
  park(id: string, agent: string, opts: { unrun?: boolean } = {}): void {
    const row = this.rows.get(id);
    if (!row) throw new Error(`no session ${id}`);
    row.agent = agent;
    row.state = "read_only";
    row.failed_reason = "agent_not_here";
    row.has_prompt = opts.unrun === true;
  }

  /** Each session somebody asked to try again (`session.retry`, troupe #1459), in order. */
  readonly retries: Array<{ session_id: string; by: string }> = [];

  /**
   * A session its pods could not wake (troupe #1459): waiting for its next try with what
   * failed on its row, or, `parked`, read-only for it after three tries.
   */
  notWoken(id: string, error: { class: string; message: string; attempts: number; next_in_ms?: number }, opts: { parked?: boolean } = {}): void {
    const row = this.rows.get(id);
    if (!row) throw new Error(`no session ${id}`);
    const now = Date.now();
    row.state = opts.parked ? "read_only" : "pending";
    row.activation_error = {
      class: error.class,
      message: error.message,
      attempts: error.attempts,
      last_at: new Date(now).toISOString(),
      next_at: opts.parked ? null : new Date(now + (error.next_in_ms ?? 60_000)).toISOString(),
    };
  }

  fail(id: string, reason: "tool_failures" | "agent_failed"): void {
    const row = this.rows.get(id);
    if (!row) throw new Error(`no session ${id}`);
    row.failed_reason = reason;
    if (reason === "agent_failed") row.state = "dormant";
  }

  private async handle(req: import("node:http").IncomingMessage, res: import("node:http").ServerResponse): Promise<void> {
    const path = (req.url ?? "/").split("?")[0]!;
    const origin = (req.headers["origin"] as string | undefined) ?? null;

    // The allowlist, as the plane implements it: exact match, echoed back only to a
    // request that presented it, never `*`, and only on the routes a browser calls.
    const browserRoute = path === "/rpc" || path === "/auth/exchange" || path === "/auth/breakglass" || path.startsWith("/.well-known/");
    const headers: Record<string, string> = { "content-type": "application/json" };
    if (this.corsOrigins.length > 0 && browserRoute) {
      headers["vary"] = "origin";
      if (origin && this.corsOrigins.includes(origin)) headers["access-control-allow-origin"] = origin;
    }
    if (req.method === "OPTIONS") {
      if (headers["access-control-allow-origin"]) {
        headers["access-control-allow-methods"] = "GET, POST, OPTIONS";
        headers["access-control-allow-headers"] = "authorization, content-type";
        headers["access-control-max-age"] = "600";
      }
      res.writeHead(204, headers);
      res.end();
      return;
    }

    const json = (status: number, payload: unknown) => {
      res.writeHead(status, headers);
      res.end(JSON.stringify(payload));
    };

    // A view's page, sandboxed with no origin of its own, as the artifacts host serves one.
    const page = /^\/ui\/([^/]+)\/$/.exec(path);
    if (page && this.viewPages.has(page[1]!)) {
      res.writeHead(200, { "content-type": "text/html; charset=utf-8", "content-security-policy": "sandbox allow-scripts", "cache-control": "no-store" });
      res.end(this.viewPages.get(page[1]!));
      return;
    }

    if (path === "/.well-known/troupe") {
      return json(200, {
        issuer: this.opts.idp.issuer,
        client_id: "troupe-gui",
        device_authorization_endpoint: this.opts.idp.deviceAuthorizationEndpoint,
        token_endpoint: this.opts.idp.tokenEndpoint,
        scopes: ["openid", "profile", "email", "offline_access", "groups"],
        plane: {
          name: "fake",
          rpc: "/rpc",
          jwks: "/.well-known/jwks.json",
          protocol_version: "1",
          console: null,
          app: this.opts.app ?? null,
          downloads: this.opts.downloads ?? { version: null, page: "https://github.com/it-minds/troupe/releases/latest", windows: null, macos: null, linux: null },
          ...(this.opts.version ? { build: { version: this.opts.version } } : {}),
          dry_run: this.opts.dryRun ?? ["admin.clients.put"],
        },
        breakglass: typeof this.opts.breakglass === "string",
      });
    }

    // A card's picture, as the artifacts host serves one: an image and nothing else, to anybody
    // here (the real host checks who the signed address names).
    const picture = /^\/t\/([^/]+)\/(\d+)$/.exec(path);
    if (picture && req.method === "GET") {
      const id = decodeURIComponent(picture[1]!);
      const a = this.artifacts.get(id);
      const png = this.pictures.get(id) ?? (a ? this.pictureOf(a, Number(picture[2])) : null);
      if (!png) return json(404, { error: "not_found" });
      res.writeHead(200, { "content-type": "image/png", "cache-control": "private, max-age=3600" });
      res.end(Buffer.from(png, "base64"));
      return;
    }

    if (path === "/.well-known/troupe-signing-key") {
      if (!this.signing) return json(404, { error: "not_found" });
      return json(200, { algorithm: "ed25519", public_key: this.signing.publicKey, fingerprint: this.signing.fingerprint, version: 1 });
    }

    const body = await readBody(req);

    if (path === "/auth/exchange") {
      const parsed = JSON.parse(body || "{}") as { id_token?: string };
      if (!parsed.id_token) return json(401, { error: "unauthenticated", reason: "no_token" });
      const { sub, name } = subjectOfIdToken(parsed.id_token);
      const token = `pt-${sub}-${++this.counter}`;
      const exp = Math.floor(Date.now() / 1000) + (this.opts.planeTokenLifetime ?? 900);
      this.tokens.set(token, { subject: sub, name, exp });
      return json(200, {
        token,
        expires_at: exp,
        subject: sub,
        display_name: name,
        teams: ["core"],
        profiles: this.opts.profiles ?? ["dev", "ux"],
      });
    }

    // The break-glass door, as the plane serves it: a door that is not configured is a path
    // that does not exist; a wrong token is refused; the right one is a plane token for
    // the break-glass subject, who administers as a platform admin with no teams.
    if (path === "/auth/breakglass") {
      if (typeof this.opts.breakglass !== "string") {
        res.writeHead(404, headers);
        res.end();
        return;
      }
      const parsed = JSON.parse(body || "{}") as { token?: unknown };
      if (parsed.token !== this.opts.breakglass) return json(403, { error: "refused" });
      const token = `bg-${++this.counter}`;
      // Rounded up to the second, so a token lives at least its lifetime: rounded down, one
      // of a second's life could end before the exchange had asked who it is.
      const exp = Math.ceil(Date.now() / 1000) + (this.opts.breakglassLifetime ?? 900);
      this.tokens.set(token, { subject: BREAKGLASS_SUBJECT, name: "Break-glass administrator", exp, breakglass: true });
      this.opts.admin?.platformAdmins.add(BREAKGLASS_SUBJECT);
      return json(200, { token, expires_at: new Date(exp * 1000).toISOString(), subject: BREAKGLASS_SUBJECT });
    }

    if (path === "/rpc") {
      const auth = (req.headers["authorization"] as string | undefined) ?? "";
      const held = this.tokens.get(auth.replace(/^Bearer /i, ""));
      if (!held || held.exp * 1000 <= Date.now()) return json(401, { error: "unauthenticated" });
      const request = JSON.parse(body || "{}") as { id?: number; method?: string; params?: Record<string, unknown> };
      const method = request.method ?? "";
      this.asked.push(method);
      let answer =
        method === "me" && held.breakglass
          ? { result: { subject: held.subject, display_name: held.name, kind: "breakglass", teams: [], profiles: [], platform_admin: true, breakglass: true } }
          : this.opts.keeper && KEPT(method, request.params ?? {})
          ? await this.opts.keeper(method, request.params ?? {})
          : method === "admin.artifacts.list" || method === "admin.artifact.get" || method === "admin.artifact.takedown"
          ? this.adminArtifacts(held.subject, method, request.params ?? {})
          : this.opts.admin && method.startsWith("admin.")
          ? await this.opts.admin.call(held.subject, method, request.params ?? {})
          : this.rpc(held.subject, held.name, method, request.params ?? {});
      // The version policy, with where releases are, signed where the plane has a key.
      if (method === "me.client_versions" && "result" in answer && (this.signing || this.releaseUrl)) {
        const versions = answer.result as Record<string, unknown>;
        const release = { url: this.releaseUrl };
        answer = { result: await this.signed("client_versions", { ...versions, release }, { versions, release }) };
      }
      // A refusal of a version, signed as `update_required` where the plane has a key.
      if ("error" in answer && answer.error.code === -32016 && !this.unsignedRefusals) {
        const data = answer.error.data as Record<string, unknown>;
        answer = { error: { ...answer.error, data: await this.signed("update_required", data, data) } };
      }
      return json(200, { jsonrpc: "2.0", id: request.id ?? null, ...answer });
    }

    json(404, { error: "not_found" });
  }

  /** A plane token for a person, as a sign-in leaves one: what a test opens a watch with. */
  tokenFor(subject: string): string {
    const token = `pt-${subject}-${++this.counter}`;
    this.tokens.set(token, { subject, name: this.nameOf(subject) ?? subject, exp: Math.floor(Date.now() / 1000) + 900 });
    return token;
  }

  /** A method asked as `subject`, as their client would, for a test to set the scene another person's client made. */
  rpcAs(subject: string, method: string, params: Record<string, unknown>): { result: unknown } | { error: { code: number; message: string; data?: unknown } } {
    return this.rpc(subject, this.nameOf(subject) ?? subject, method, params);
  }

  private rpc(
    subject: string,
    name: string,
    method: string,
    params: Record<string, unknown>,
  ): { result: unknown } | { error: { code: number; message: string; data?: unknown } } {
    const worker = this.opts.worker;
    const profiles = this.opts.profiles ?? ["dev", "ux"];

    // A refusal a test put in the way of the next call of this method, answered once.
    const refusal = this.refusals.get(method);
    if (refusal) {
      this.refusals.delete(method);
      return { error: refusal };
    }

    const policy = (component: string) => {
      const p = this.opts.clientVersions?.[component] ?? {};
      return { recommended: p.recommended ?? null, minimum: p.minimum ?? null, blocked: p.blocked ?? [] };
    };

    switch (method) {
      // The handshake over `/rpc` (Decision 868): `me`, and the policy for the kind of
      // client this is, or `update_required` for one on a blocked version or below the
      // minimum.
      case "initialize": {
        if (this.opts.beforePolicy) return { error: { code: -32601, message: "method_not_found", data: { method } } };
        const info = (params["client_info"] ?? {}) as { name?: unknown; version?: unknown; platform?: unknown };
        // Recorded as the plane records a client: only one that says what it is.
        if (params["client_info"]) this.initialized.push(info);
        const component = COMPONENTS[String(info.name)];
        const version = typeof info.version === "string" ? info.version : null;
        const principal = this.rpc(subject, name, "me", {});
        const hello = (clientUpdate: unknown) => ({
          result: {
            protocol_version: "1",
            server_info: { name: "troupe-plane", version: "test" },
            principal: "result" in principal ? principal.result : null,
            client_update: clientUpdate,
            // What this plane takes that one before it did not (troupe #1209, #1239).
            ...(this.opts.beforeLifespans
              ? {}
              : { capabilities: { lifespans: true, ...(this.opts.beforeSensitive ? {} : { sensitive: true }), ...(this.opts.beforeOwnTriggers ? {} : { own_triggers: true, web_push: true }), ...(this.opts.beforeNotifications ? {} : { notifications: true }), ...(this.opts.beforeNotifications || this.opts.beforeNotificationEvents ? {} : { notification_events: true }), ...(this.opts.beforeNotifications || !this.chatChannelsOn ? {} : { notification_webhooks: true, notification_own_webhooks: true }), ...(this.opts.beforeOwnTriggers ? {} : { push_devices: true }), ...(this.opts.beforeConnections ? {} : { connections: true }), ...(this.opts.beforeNews ? {} : { news: true }), ...(this.opts.beforeFeedback ? {} : { feedback: true }) } }),
          },
        });
        if (!component) return hello(null);
        const p = policy(component);
        const blocked = version !== null && p.blocked.includes(version);
        if (blocked || (version !== null && p.minimum && older(version, p.minimum))) {
          const program = { tui: "troupe", daemon: "troupe-daemon", desktop: "the desktop app" }[component];
          const reason = blocked
            ? `This plane does not serve ${program} ${version}, which its administrators have blocked.`
            : `This plane needs ${program} ${p.minimum} or later, and this is ${version}.`;
          return {
            error: {
              code: -32016,
              message: "update_required",
              data: { component, version, minimum: p.minimum, recommended: p.recommended, blocked, run: null, reason },
            },
          };
        }
        const action = version !== null && p.recommended && older(version, p.recommended) ? "suggest" : "none";
        return hello({ component, ...p, action });
      }

      case "me.client_versions":
        if (this.opts.beforePolicy) return { error: { code: -32601, message: "method_not_found", data: { method } } };
        return { result: { tui: policy("tui"), daemon: policy("daemon"), desktop: policy("desktop") } };

      case "me":
        return {
          result: {
            subject,
            display_name: name,
            kind: "user",
            teams: [{ name: "core", id: "t-1", budget_micros: 1_000_000, repositories: this.opts.github?.repositories ?? [] }],
            profiles,
            platform_admin: this.opts.admin?.role(subject) === "platform_admin",
          },
        };

      // What any signed-in person's client should use. Never a key: the plane does not
      // hold one to hand out, and each person brings their own.
      case "me.client_defaults":
        return { result: this.opts.clientDefaults ?? GATEWAY_DEFAULTS };

      case "teams.list":
        return { result: { teams: [{ name: "core", id: "t-1", budget_micros: 1_000_000, repositories: this.opts.github?.repositories ?? [] }] } };

      case "profiles.list":
        return {
          result: {
            profiles: profiles.map((p) => ({
              name: p,
              // A pod the operator removed is listed `gone` until the plane forgets it, and counts for nothing.
              pods: [
                { pod: `${p}-0`, ordinal: 0, endpoint: worker.endpoint, healthy: true, draining: false, gone: false, capacity: this.roomOf(p).capacity, active_sessions: this.roomOf(p).active },
                ...Array.from({ length: this.roomOf(p).gone ?? 0 }, (_, i) => ({ pod: `${p}-${i + 1}`, ordinal: i + 1, endpoint: worker.endpoint, healthy: true, draining: false, gone: true, capacity: 4, active_sessions: 0 })),
              ],
              capacity: this.roomOf(p).capacity,
              active_sessions: this.roomOf(p).active,
              healthy_pods: 1,
              max_sessions: this.roomOf(p).max_sessions ?? null,
              max_repositories: this.opts.github?.profiles[p] ?? null,
              teams: this.opts.listsOneTeam ? this.teamsOf(subject).slice(0, 1) : this.teamsOf(subject),
              channel: "stable",
              bundle_version: "3",
              bundle_hash: "sha256:abc",
              agents: this.agentsOf(p, subject),
              skills: [{ name: "review", description: "read a diff and comment" }],
              mcp_servers: ["github"],
            })),
          },
        };

      // What a profile gives a session on it, for this person: `not_found` for one none of
      // their teams is granted, unless they administer, who are answered for no team.
      case "profile.get": {
        const wanted = String(params["name"] ?? "");
        const role = this.opts.admin?.role(subject) ?? "none";
        const admin = role !== "none";
        const known = this.opts.admin?.profiles.find((p) => p.name === wanted);
        const spec =
          (this.opts.profileSpecs ?? exampleProfiles()).find((p) => p.name === wanted) ??
          (known ? specOfAdminProfile(known, [...this.opts.admin!.teams.values()].filter((t) => t.grants.some((g) => g.profile === wanted)).map((t) => t.name)) : undefined);
        const view =
          spec && (admin || profiles.includes(wanted))
            ? composeProfile(spec, { teams: this.teamsOf(subject), admin }, { capacity: this.roomOf(wanted).capacity, active_sessions: this.roomOf(wanted).active })
            : null;
        if (!view) return { error: { code: -32005, message: "not_found", data: { profile: wanted } } };
        return { result: view };
      }

      case "sessions.list": {
        const rows = [...this.rows.values()]
          .filter((r) => !this.unseen.has(r.id) && this.sees(r, subject))
          .filter((r) => !params["profile"] || r.profile === params["profile"])
          .filter((r) => !params["state"] || r.state === params["state"])
          .filter((r) => !params["status"] || r.status === params["status"])
          .filter((r) => !params["origin"] || r.origin?.kind === params["origin"])
          .filter((r) => !params["needs_review"] || (r.origin?.kind !== "user" && !r.reviewed_by))
          // Archived ones only when asked for, and then nothing else.
          .filter((r) => r.archived === (params["archived"] === true))
          .sort((a, b) => b.created_at - a.created_at);
        return { result: { sessions: rows.map((r) => this.sessionJson(r, subject)) } };
      }

      case "session.get": {
        const row = this.rows.get(String(params["session_id"] ?? ""));
        if (!row || this.unseen.has(row.id) || !this.sees(row, subject)) return { error: { code: -32005, message: "not_found" } };
        return { result: this.sessionJson(row, subject) };
      }

      case "session.create": {
        const profile = String(params["profile"] ?? "");
        if (!profiles.includes(profile)) return { error: { code: -32002, message: "invalid_params", data: { profiles } } };
        // Whose it is: the only team of theirs, or the one named. With several and none
        // named the plane asks rather than guess, since the answer is whose budget pays.
        const mayUse = this.teamsOf(subject);
        const team = params["team"] === undefined || params["team"] === null ? undefined : String(params["team"]);
        if (team !== undefined && !mayUse.includes(team)) return { error: { code: -32004, message: "forbidden", data: { reason: `no team of yours may use ${profile}` } } };
        if (team === undefined && mayUse.length > 1) return { error: { code: -32602, message: "invalid_params", data: { reason: "choose a team", teams: mayUse } } };
        if (team !== undefined) this.createdFor.push(team);
        // The agent named, or the profile's default (`build` where offered, else the first),
        // kept on the row; one the profile lacks, or a profile offering none, is refused.
        const offered = this.agentsOf(profile, subject);
        const named = params["agent"] === undefined || params["agent"] === null ? undefined : String(params["agent"]);
        if (named !== undefined && !offered.includes(named)) {
          return { error: { code: -32602, message: "invalid_params", data: { field: "agent", agent: named, reason: `no primary agent named ${named}`, agents: offered } } };
        }
        const agent = named ?? defaultAgent(offered);
        if (!agent) return { error: { code: -32602, message: "invalid_params", data: { field: "agent", reason: `${profile} offers no agent a session can start as`, agents: [] } } };
        const prompt = typeof params["prompt"] === "string" && params["prompt"].trim() ? params["prompt"] : undefined;
        const title = params["title"] === undefined ? undefined : String(params["title"]);
        // The plane's default: a create naming none is its owner's and the people invited by name.
        const visibility = typeof params["visibility"] === "string" ? params["visibility"] : "private";
        this.createdVisibility.push(visibility);
        // How long it lasts, absent normal; another word refused before anything exists.
        const asked = params["lifespan"];
        if (asked !== undefined && asked !== "throwaway" && asked !== "normal" && asked !== "persistent") {
          return { error: { code: -32602, message: "invalid_params", data: { field: "lifespan", reason: "lifespan is throwaway, normal or persistent" } } };
        }
        const lifespan = this.opts.beforeLifespans ? "normal" : ((asked as Row["lifespan"] | undefined) ?? "normal");
        this.createdLifespan.push(asked === undefined ? null : String(asked));
        this.createdSensitive.push(params["sensitive"] === true);
        const held = this.repositoriesFor(profile, params, subject);
        if ("error" in held) return held;
        const room = this.opts.room?.[profile];
        if (room && typeof room.max_sessions === "number" && room.active >= room.max_sessions) {
          const reason = `${profile} allows ${room.max_sessions} session(s) at once, and they are running`;
          return { error: { code: -32008, message: "capacity", data: { profile, max_sessions: room.max_sessions, reason } } };
        }
        if (room && room.active >= room.capacity) {
          // No room, and more coming: the session exists, waits, and holds its prompt.
          const id = `s-p-${++this.counter}`;
          const row: Row = { ...this.blankRow(id, subject, profile, title ?? null), agent, visibility, lifespan, state: "pending", repositories: held.repositories };
          this.rows.set(id, row);
          if (prompt) this.heldPrompts.set(id, prompt);
          return { result: { session_id: id, epoch: 1, state: "pending", mode: "waiting", reason: `waiting for a free place on ${profile}`, retry_after_ms: this.retryAfterMs } };
        }
        const row = this.seed(subject, { profile, ...(title === undefined ? {} : { title }), agent, visibility, lifespan, ...(prompt ? { prompt } : {}) });
        row.repositories = held.repositories;
        if (params["sensitive"] === true && !this.opts.beforeSensitive) this.markSensitive(row, subject);
        if (room) room.active += 1;
        return { result: this.attachment(row, subject, name, "owner", "activate") };
      }

      case "session.open": {
        const row = this.rows.get(String(params["session_id"] ?? ""));
        if (!row || this.unseen.has(row.id)) return { error: { code: -32005, message: "not_found" } };
        const mode = params["mode"] === "activate" ? "activate" : "read";
        const role = row.owner === subject ? "owner" : "collaborator";
        // Parked for its agent: a wake is refused before any pod is asked, naming the agent
        // that is gone and the ones to move to.
        if (mode === "activate" && row.state === "read_only" && row.failed_reason === "agent_not_here") {
          return {
            error: {
              code: -32004,
              message: "forbidden",
              data: {
                reason: `${row.agent ?? "its agent"} is not an agent on ${row.profile} any more, so this session is read-only; its owner can move it to one ${row.profile} offers`,
                failed_reason: "agent_not_here",
                agent: row.agent,
                agents: this.agentsOf(row.profile, row.owner),
                session_id: row.id,
              },
            },
          };
        }
        // A wake on a profile with no room waits for a place as a create does, until
        // `placeWaiting` gives it one; a session already waiting is answered the same.
        const room = this.opts.room?.[row.profile];
        const full = room !== undefined && room.active >= room.capacity;
        if (mode === "activate" && (row.state === "pending" || (row.state === "dormant" && full))) {
          row.state = "pending";
          return { result: this.waitingFor(row) };
        }
        return { result: this.attachment(row, subject, name, role, mode) };
      }

      case "token.mint": {
        const row = this.rows.get(String(params["session_id"] ?? ""));
        if (!row) return { error: { code: -32005, message: "not_found" } };
        this.mints.push(row.id);
        if (row.state === "pending") return { result: this.waitingFor(row, 1) };
        const role = row.owner === subject ? "owner" : "collaborator";
        return { result: this.attachment(row, subject, name, role, "activate") };
      }

      case "remote.list":
        return { result: { sessions: this.remoteRows(subject) } };

      // Inviting by name (troupe #765): the owner invites and takes back, anybody in the
      // session reads whom it is shared with, and a person reads the invitations to them.
      case "session.invite": {
        const id = String(params["session_id"] ?? "");
        const row = this.rows.get(id);
        if (!row) return { error: { code: -32005, message: "not_found" } };
        if (row.owner !== subject) return { error: { code: -32004, message: "forbidden", data: { required_role: "owner" } } };
        const who = String(params["subject"] ?? "");
        const person = this.people.find((p) => p.subject === who || p.email === who);
        if (!person) return { error: { code: -32005, message: "not_found", data: { kind: "person", reason: "nobody of that name has signed in to this plane, so they cannot be invited yet" } } };
        if (person.email.endsWith("@elsewhere.example.com")) {
          return { error: { code: -32004, message: "forbidden", data: { person: person.subject, reason: "not on this profile's teams", profile: row.profile } } };
        }
        const role = params["role"] === "control" ? "control" : "observe";
        const held = this.sensitiveShare(row, subject, "invite", { subject: person.subject, role });
        if (held) return held;
        const made = this.invite(id, person.subject, role, subject, { byName: name, ownerName: name, displayName: person.display_name });
        return { result: { session_id: id, invite: this.inviteesOf(id).find((i) => i["subject"] === made.subject), pushed: true } };
      }

      case "session.uninvite": {
        const id = String(params["session_id"] ?? "");
        const row = this.rows.get(id);
        if (!row) return { error: { code: -32005, message: "not_found" } };
        if (row.owner !== subject) return { error: { code: -32004, message: "forbidden", data: { required_role: "owner" } } };
        const who = String(params["subject"] ?? "");
        const sub = this.people.find((p) => p.email === who)?.subject ?? who;
        if (!this.uninvite(id, sub)) return { error: { code: -32005, message: "not_found", data: { kind: "invitation" } } };
        return { result: { session_id: id, subject: sub, rekey_due: false, pushed: true } };
      }

      case "session.invites":
        return { result: { session_id: params["session_id"], invites: this.inviteesOf(String(params["session_id"] ?? "")) } };

      case "invites.list":
        return { result: { invites: this.invitesTo(subject) } };

      // With `artifact`, one of the caller's, the people the profile its session ran on
      // covers are found too, as a session's invitation picker finds them.
      case "people.search": {
        const q = String(params["query"] ?? "").toLowerCase();
        let pool = this.people;
        if (typeof params["artifact"] === "string") {
          const a = this.artifacts.get(params["artifact"]);
          if (!a || !this.owns(a, subject)) return { error: { code: -32005, message: "not_found", data: { artifact: params["artifact"] } } };
          const covered = a.origin.profile ? (this.opts.profilePeople?.[a.origin.profile] ?? []) : [];
          pool = [...pool, ...covered.filter((c) => !pool.some((p) => p.subject === c.subject))];
        }
        const people = pool.filter((p) => p.subject !== subject && [p.display_name, p.email, p.subject].some((s) => s.toLowerCase().startsWith(q)));
        return { result: { people } };
      }

      // The teams granted a profile, for an artifact's sharing menu.
      case "profile.teams": {
        const wanted = String(params["profile"] ?? "");
        const teams = this.opts.profileTeams?.[wanted];
        if (!teams) return { error: { code: -32005, message: "not_found", data: { profile: wanted } } };
        return { result: { profile: wanted, teams } };
      }

      // Web Push (troupe #1315): whether the plane sends it and the key to subscribe with, and
      // a browser kept (one endpoint, whoever subscribed it last) or forgotten.
      case "me.push":
        if (this.opts.beforeOwnTriggers) return { error: { code: -32601, message: "method_not_found", data: { method } } };
        return { result: { enabled: !!this.opts.webPush, public_key: this.opts.webPush?.publicKey ?? null, devices: this.devicesOf(subject) } };
      case "me.push.subscribe": {
        if (!this.opts.webPush) return { error: { code: -32004, message: "forbidden", data: { reason: "Web Push is switched off on this plane" } } };
        const endpoint = String(params["endpoint"] ?? "");
        const keys = (params["keys"] ?? {}) as { p256dh?: unknown; auth?: unknown };
        if (!endpoint.startsWith("https://")) return { error: { code: -32602, message: "invalid_params", data: { field: "endpoint", reason: "is an https URL" } } };
        const at = this.pushSubscriptions.findIndex((s) => s.endpoint === endpoint);
        const before = at >= 0 ? this.pushSubscriptions.splice(at, 1)[0] : undefined;
        const name = typeof params["name"] === "string" && params["name"].trim() !== "" ? params["name"].trim() : (before?.name ?? null);
        const id = before?.id ?? `dev-${Math.random().toString(16).slice(2, 10)}`;
        this.pushSubscriptions.push({ id, subject, endpoint, p256dh: String(keys.p256dh ?? ""), auth: String(keys.auth ?? ""), name, added_at: before?.added_at ?? new Date().toISOString() });
        return { result: { subscribed: true, id } };
      }
      case "me.push.unsubscribe": {
        this.devicesOf(subject);
        const at = this.pushSubscriptions.findIndex((s) => (s.endpoint === params["endpoint"] || (params["id"] !== undefined && s.id === params["id"])) && s.subject === subject);
        if (at >= 0) this.pushSubscriptions.splice(at, 1);
        return { result: { removed: at >= 0 } };
      }
      // One of the person's browsers named (troupe #1347).
      case "me.push.device.set": {
        const device = this.devicesOf(subject).find((d) => d.id === params["id"]);
        if (!device) return { error: { code: -32005, message: "not_found", data: { device: params["id"] } } };
        const name = typeof params["name"] === "string" ? params["name"].trim() : "";
        if (/[\r\n]/.test(name) || name.length > 60) return { error: { code: -32602, message: "invalid_params", data: { field: "name", reason: "is one line of at most 60 bytes" } } };
        this.pushSubscriptions.find((s) => s.id === device.id)!.name = name || null;
        return { result: { devices: this.devicesOf(subject) } };
      }

      // What the person chose to be told of (troupe #1329): every event on every kind of
      // channel, on unless turned off, and one choice kept and told to their open clients.
      case "me.notifications":
        if (this.opts.beforeNotifications) return { error: { code: -32601, message: "method_not_found", data: { method } } };
        return { result: this.notificationsOf(subject) };
      case "me.notifications.set": {
        if (this.opts.beforeNotifications) return { error: { code: -32601, message: "method_not_found", data: { method } } };
        const event = String(params["event"] ?? "");
        // The instance by name, or as `kind` by a client from before instances.
        const kind = String(params["instance"] ?? params["kind"] ?? "");
        if (!NOTIFY_EVENT_NAMES.includes(event)) return { error: { code: -32602, message: "invalid_params", data: { field: "event", reason: `is one of ${NOTIFY_EVENT_NAMES.join(", ")}` } } };
        const hooks = (this.notificationsOf(subject).webhooks ?? []).map((w) => String(w["name"]));
        if (kind !== "app" && kind !== "push" && !hooks.includes(kind)) return { error: { code: -32602, message: "invalid_params", data: { field: params["instance"] !== undefined ? "instance" : "kind", reason: `is one of ${["app", "push", ...hooks].join(", ")}` } } };
        if (typeof params["enabled"] !== "boolean") return { error: { code: -32602, message: "invalid_params", data: { field: "enabled", reason: "is true or false" } } };
        if (hooks.includes(kind)) {
          this.channels.choose(subject, event, kind, params["enabled"]);
          const chosen = this.notificationsOf(subject);
          this.tellWatches(subject, "notifications.changed", chosen);
          return { result: chosen };
        }
        const off = this.notificationsOff.get(subject) ?? new Set<string>();
        this.notificationsOff.set(subject, off);
        if (params["enabled"]) off.delete(`${event}:${kind}`);
        else off.add(`${event}:${kind}`);
        const chosen = this.notificationsOf(subject);
        this.tellWatches(subject, "notifications.changed", chosen);
        return { result: chosen };
      }

      // A person's handle on a webhook channel, and a sample sent to it (troupe #1346).
      case "me.notifications.handle.set":
      case "me.notifications.test": {
        if (this.opts.beforeNotifications || !this.chatChannelsOn) return { error: { code: -32601, message: "method_not_found", data: { method } } };
        const store = this.channels;
        const channel = store.forPerson(this.teamsOf(subject), subject).find((c) => c.name === params["instance"]);
        if (!channel) return { error: { code: -32602, message: "invalid_params", data: { field: "instance", reason: "names a webhook channel you may choose" } } };
        if (method === "me.notifications.test") return { result: store.test(channel, this.opts.admin?.names[subject] ?? subject, store.handleOf(subject, channel.name), subject) };
        const handle = typeof params["handle"] === "string" ? params["handle"] : "";
        if (/[\r\n]/.test(handle) || handle.length > 200) return { error: { code: -32602, message: "invalid_params", data: { field: "handle", reason: "is one line of at most 200 bytes" } } };
        store.setHandle(subject, channel.name, handle);
        const chosen = this.notificationsOf(subject);
        this.tellWatches(subject, "notifications.changed", chosen);
        return { result: chosen };
      }

      // A webhook of the person's own (troupe #1347): made or changed, removed, and a sample.
      case "me.notifications.channel.put": {
        if (this.opts.beforeNotifications || !this.chatChannelsOn) return { error: { code: -32601, message: "method_not_found", data: { method } } };
        const attrs = params["channel"];
        if (typeof attrs !== "object" || attrs === null) return { error: { code: -32602, message: "invalid_params", data: { field: "channel", reason: "is {name, url, preset or template, default_on, secret}" } } };
        const put = this.channels.putOwn(subject, attrs as Record<string, unknown>);
        if ("refused" in put) return { error: { code: -32602, message: "invalid_params", data: put.refused } };
        const chosen = this.notificationsOf(subject);
        this.tellWatches(subject, "notifications.changed", chosen);
        return { result: { ...chosen, channel: put.channel.name, created: put.created, ...(put.secret ? { secret: put.secret } : {}) } };
      }
      case "me.notifications.channel.delete": {
        if (this.opts.beforeNotifications || !this.chatChannelsOn) return { error: { code: -32601, message: "method_not_found", data: { method } } };
        const channel = this.channels.ownNamed(subject, params["name"]);
        if (!channel) return { error: { code: -32005, message: "not_found", data: { channel: params["name"] } } };
        this.channels.delete(channel);
        const chosen = this.notificationsOf(subject);
        this.tellWatches(subject, "notifications.changed", chosen);
        return { result: chosen };
      }
      case "me.notifications.channel.test": {
        if (this.opts.beforeNotifications || !this.chatChannelsOn) return { error: { code: -32601, message: "method_not_found", data: { method } } };
        const channel = this.channels.ownNamed(subject, params["name"]);
        if (!channel) return { error: { code: -32005, message: "not_found", data: { channel: params["name"] } } };
        return { result: this.channels.test(channel, this.opts.admin?.names[subject] ?? subject, this.channels.handleOf(subject, channel.name), subject) };
      }

      // Platform news: what shows to the person now and they have not put away, and one
      // put away, kept so it stays away in each of their clients.
      case "me.notifications.deliveries":
        if (this.opts.beforeNotifications || this.opts.beforeNotificationEvents) return { error: { code: -32601, message: "method_not_found", data: { method } } };
        return { result: { instances: this.notificationsOf(subject).instances, deliveries: (this.deliveries.get(subject) ?? []).slice(0, 40) } };

      case "me.news":
        if (this.opts.beforeNews) return { error: { code: -32601, message: "method_not_found", data: { method } } };
        return { result: this.news.of(subject) };
      case "me.news.dismiss":
        if (this.opts.beforeNews) return { error: { code: -32601, message: "method_not_found", data: { method } } };
        if (typeof params["id"] !== "string") return { error: { code: -32602, message: "invalid_params", data: { field: "id", reason: "is a message's id, as the list gives it" } } };
        if (!this.news.dismiss(subject, params["id"])) return { error: { code: -32005, message: "not_found", data: { news: params["id"] } } };
        return { result: this.news.of(subject) };

      // Feedback the person sends: general, in their only team, or about a session they may
      // read, with nothing of a sensitive one but its id and the words.
      case "me.feedback.send": {
        if (this.opts.beforeFeedback) return { error: { code: -32601, message: "method_not_found", data: { method } } };
        let about: { team: string | null; sensitive: boolean };
        if (params["kind"] === "session") {
          const row = typeof params["session_id"] === "string" ? this.rows.get(params["session_id"]) : undefined;
          const shared = row?.visibility === "team" && this.teamsOf(row.owner).some((t) => this.teamsOf(subject).includes(t));
          if (!row || row.state === "erased" || (row.owner !== subject && !shared)) return { error: { code: -32005, message: "not_found", data: { session: params["session_id"] } } };
          about = { team: this.teamsOf(row.owner)[0] ?? null, sensitive: row.sensitive !== null };
        } else {
          const teams = this.teamsOf(subject);
          const named = typeof params["team"] === "string" && params["team"] !== "" ? params["team"] : null;
          if (named && !teams.includes(named)) return { error: { code: -32005, message: "not_found", data: { team: named } } };
          about = { team: named ?? (teams.length === 1 ? (teams[0] ?? null) : null), sensitive: false };
        }
        const sent = this.feedback.submit(subject, params, about);
        if ("refused" in sent) return { error: { code: -32602, message: "invalid_params", data: sent.refused } };
        return { result: { feedback: { id: sent.id, kind: sent.kind, state: sent.state, at: sent.at } } };
      }

      // A person's own clients, as the plane last saw them, against its policy now.
      case "me.clients":
        return { result: { clients: this.opts.clientsSeen ?? this.opts.admin?.clientsOf(subject) ?? [] } };

      // The memory a person's machine reads into every session: signed, as the plane signs it.
      // With `entries`, as a client showing memory asks it: each document's and their own's
      // `## Topic` sections, their teams by name, the organisation's name and their roles.
      case "me.memory": {
        const own = this.ownOf(subject);
        const mine = own.text === "" ? [] : [{ scope: "user", name: null, version: own.version, hash: `sha256:own-${own.version}`, updated_at: own.changed_at, text: own.text }];
        const documents = [...(this.opts.memory ?? []), ...mine];
        if (params["entries"] !== true) return { result: { documents, user: this.ownJson(own) } };
        const entriesOf = (d: Record<string, unknown>): Array<Record<string, unknown>> => parse(String(d["text"] ?? "")).map((e) => ({ ...e, version: d["version"], by: d["changed_by"] ?? "root@example.com", at: "2026-10-26T08:00:00Z", used: 3 }));
        const admin = this.opts.admin?.role(subject) === "platform_admin";
        const administers = [...(this.opts.admin?.teams.entries() ?? [])].filter(([, t]) => t.admins.includes(subject)).map(([name]) => name);
        return {
          result: {
            documents: documents.map((d) => ({ ...d, entries: entriesOf(d) })),
            user: { ...this.ownJson(own), entries: entriesOf({ text: own.text, version: own.version, changed_by: subject }) },
            teams: [...this.teamsOf(subject)].sort(),
            organisation: { name: "Example" },
            roles: { platform_admin: admin, team_admin: administers },
            // What the person's agents proposed for a level above their own, as the plane
            // keeps them: the shared admin fake's, so a console's decision shows here.
            proposals: (this.opts.admin?.memoryProposals ?? []).filter((p) => p.by === subject).slice().reverse(),
          },
        };
      }

      // What a new session of the person's in one of their teams reads: the organisation's,
      // the team's (their first by name for none) and their own, per topic the closest.
      case "memory.in_effect": {
        const teams = [...this.teamsOf(subject)].sort();
        const team = typeof params["team"] === "string" ? params["team"] : (teams[0] ?? null);
        if (team !== null && !teams.includes(team)) return { error: { code: -32005, message: "not_found", data: { team, reason: `you are in no team called ${team}` } } };
        const docs = this.opts.memory ?? [];
        const textOf = (scope: string, name: string | null): string => String(docs.find((d) => d["scope"] === scope && (d["name"] ?? null) === name)?.["text"] ?? "");
        const levels: FakeLevel[] = [
          { level: { scope: "organisation", name: null }, rank: 0, entries: parse(textOf("organisation", null)) },
          ...(team ? [{ level: { scope: "team", name: team }, rank: 1, entries: parse(textOf("team", team)) }] : []),
          { level: { scope: "user", name: null }, rank: 9, entries: parse(this.ownOf(subject).text) },
        ];
        return { result: { team, profile: null, organisation: { name: "Example" }, levels: levels.map((l) => ({ ...l.level, version: 1, entries: l.entries.length })), entries: inEffect(levels) } };
      }

      // A person's own memory: what a save would change, written nowhere; and the save, over
      // the version edited, refused where somebody saved since.
      case "me.memory.preview": {
        const own = this.ownOf(subject);
        const text = String(params["text"] ?? "").replace(/\r\n/g, "\n").trimEnd();
        const bytes = new TextEncoder().encode(text).length;
        if (bytes > 8192) return { error: { code: -32602, message: "invalid_params", data: { reason: `a memory document holds at most 8192 bytes; this one is ${bytes}` } } };
        return {
          result: {
            version: own.version,
            bytes,
            limit: 8192,
            unchanged: own.text === text,
            diff: lineDiff(own.text, text),
            effect: "Every session you run reads it from its next turn. The plane's platform administrators may read it, and the audit records each read.",
          },
        };
      }

      case "me.memory.put": {
        const own = this.ownOf(subject);
        // As text, or as entries the plane writes as `## Topic` sections in order.
        const text = (Array.isArray(params["entries"]) ? render(params["entries"] as Array<{ topic?: string; body?: string }>) : String(params["text"] ?? "")).replace(/\r\n/g, "\n").trimEnd();
        if (params["version"] !== own.version) {
          return { error: { code: -32006, message: "conflict", data: { reason: `your memory was saved somewhere else since; version ${own.version} is in force now`, version: own.version } } };
        }
        if (text === own.text) return { result: { changed: false, entry: null, user: this.ownJson(own) } };
        const now = { version: own.version + 1, text, changed_by: subject, changed_at: new Date().toISOString() };
        this.keepOwn(subject, now);
        return { result: { changed: true, entry: null, user: this.ownJson(now) } };
      }

      // Artifacts, as any signed-in person asks for them: the list, one with its versions, a
      // one-time link to open it on the artifacts host, a publish, a transfer between a
      // person and a team, and its deletion by its owner or a platform admin's takedown. An
      // owner is the person who published it or any member of the team that owns it. No
      // answer carries what a file holds.
      case "artifact.list": {
        const enabled = this.opts.artifactsEnabled ?? true;
        const session = params["session_id"];
        if (session !== undefined && !(typeof session === "string" && /^\d{8}T\d{6}-[A-Za-z0-9_-]{6}$/.test(session))) {
          return { error: { code: -32602, message: "invalid_params", data: { field: "session_id", reason: "not a session id" } } };
        }
        const rows = enabled
          ? [...this.artifacts.values()]
              .filter((a) => this.mayRead(a, subject))
              .filter((a) => params["mine"] !== true || this.owns(a, subject))
              .filter((a) => params["shared"] !== true || (!this.owns(a, subject) && this.linkRole(a, subject) !== null))
              .filter((a) => params["teams"] !== true || (readersOf(a).length > 0 && (this.forThem(a, subject) || this.opts.admin?.role(subject) === "platform_admin")))
              .filter((a) => typeof params["team"] !== "string" || readersOf(a).includes(params["team"]))
              .filter((a) => typeof params["visibility"] !== "string" || a.visibility === params["visibility"])
              .filter((a) => session === undefined || a.origin.session_id === session)
              .map((a) => this.artifactJson(a, subject))
              .sort((x, y) => String(y["published_at"]).localeCompare(String(x["published_at"])))
          : [];
        return {
          result: { enabled, profiles: [], teams: this.teamsOf(subject), publish_organisation: this.opts.publishOrganisation ?? "everyone", public_links: this.opts.publicLinks ?? false, gallery_url: `${this.url}/console#/artifacts`, artifacts: rows },
        };
      }

      case "artifact.get": {
        const a = this.artifacts.get(String(params["id"] ?? ""));
        if (!a || !this.mayRead(a, subject)) return { error: { code: -32005, message: "not_found" } };
        const people = [...(this.named.get(a.id) ?? new Map()).entries()].map(([s, g]) => ({ subject: s, display_name: this.nameOf(s), email: this.people.find((p) => p.subject === s)?.email ?? null, ...g }));
        const shares = this.owns(a, subject) ? { shares: [...this.shares.values()].filter((sh) => sh.artifact === a.id).map((sh) => this.shareJson(sh)), people, public_links_allowed: this.opts.publicLinks ?? false, access: this.accessJson(a) } : {};
        const retention = { versions_days: this.opts.retention?.versions_days || null, unopened_days: this.opts.retention?.unopened_days || null };
        return { result: { ...this.artifactJson(a, subject), versions: this.artifactVersions(a), retention, ...shares } };
      }

      case "artifact.publish":
        return this.publishNew(subject, name, params);

      // Who reads it, read and changed by its owner: no version is made.
      case "artifact.access.get": {
        const a = this.artifacts.get(String(params["id"] ?? ""));
        if (!a || !this.mayRead(a, subject)) return { error: { code: -32005, message: "not_found" } };
        if (!this.owns(a, subject) && this.opts.admin?.role(subject) !== "platform_admin") return { error: { code: -32004, message: "forbidden", data: { reason: "only its owner reads who reads an artifact" } } };
        return { result: { ...this.accessJson(a), may_add: this.mayAdd(a, subject) } };
      }

      case "artifact.access.set": {
        const a = this.artifacts.get(String(params["id"] ?? ""));
        if (!a || !this.mayRead(a, subject)) return { error: { code: -32005, message: "not_found" } };
        return this.setAccess(a, subject, params);
      }

      // Between a person and a team: given to a team of the owner's, or taken back by the team's admin.
      case "artifact.transfer": {
        const a = this.artifacts.get(String(params["id"] ?? ""));
        if (!a || !this.mayRead(a, subject)) return { error: { code: -32005, message: "not_found" } };
        return this.transfer(a, subject, name, params["to"]);
      }

      // A version, a rollback and a pin; one text file read for an editor and an edit's
      // preview; links made, spent, listed and revoked; the owner's public-links switch.
      case "artifact.put": {
        const a = this.artifacts.get(String(params["id"] ?? ""));
        if (!a || !this.mayRead(a, subject)) return { error: { code: -32005, message: "not_found" } };
        if (!["owner", "edit"].includes(this.roleOf(a, subject) ?? "")) return { error: { code: -32004, message: "forbidden", data: { reason: "only its owner, or somebody the owner gave an edit link, publishes a new version of an artifact" } } };
        if (params["owner"] !== undefined && params["owner"] !== null) return { error: { code: -32602, message: "invalid_params", data: { reason: "whose an artifact is does not change with a version; artifact.transfer moves it" } } };
        if (params["teams"] !== undefined) return { error: { code: -32602, message: "invalid_params", data: { reason: "who reads it is artifact.access.set's, which makes no version" } } };
        const newest = a.versions[a.versions.length - 1]!;
        const base = typeof params["base"] === "number" ? params["base"] : null;
        if (base !== null && base !== newest.n) return { error: { code: -32009, message: "conflict", data: { reason: `version ${newest.n} was published after version ${base}, which this edit was made on; open version ${newest.n} and make the edit again` } } };
        const sent = ((params["files"] as Array<{ path: string; bytes: string; content_type?: string }> | undefined) ?? []).map((f) => ({ path: f.path, content_type: f.content_type ?? (f.path.endsWith(".md") ? "text/markdown" : "text/html"), content: Buffer.from(f.bytes, "base64").toString("utf8") }));
        const kept = base === null ? [] : newest.files.filter((f) => !sent.some((x) => x.path === f.path));
        this.publish(a, subject, [...kept, ...sent].sort((x, y) => x.path.localeCompare(y.path)), { note: typeof params["note"] === "string" ? params["note"] : null });
        return { result: { ...this.artifactJson(a, subject), versions: this.artifactVersions(a) } };
      }

      case "artifact.rollback": {
        const a = this.artifacts.get(String(params["id"] ?? ""));
        if (!a || !this.mayRead(a, subject)) return { error: { code: -32005, message: "not_found" } };
        if (!["owner", "edit"].includes(this.roleOf(a, subject) ?? "")) return { error: { code: -32004, message: "forbidden" } };
        const old = a.versions.find((v) => v.n === params["version"]);
        if (!old) return { error: { code: -32005, message: "not_found" } };
        this.publish(a, subject, old.files, { note: `rolled back to v${old.n}`, rolled_back_to: old.n });
        return { result: { ...this.artifactJson(a, subject), versions: this.artifactVersions(a) } };
      }

      case "artifact.pin": {
        const a = this.artifacts.get(String(params["id"] ?? ""));
        if (!a || !this.mayRead(a, subject)) return { error: { code: -32005, message: "not_found" } };
        if (!this.owns(a, subject)) return { error: { code: -32004, message: "forbidden", data: { reason: "only its owner pins a version of an artifact" } } };
        a.pinned = typeof params["version"] === "number" ? params["version"] : null;
        return { result: { ...this.artifactJson(a, subject), versions: this.artifactVersions(a) } };
      }

      // Kept at the top of the person's own gallery, or let go: anybody who may open it, for themselves alone.
      case "artifact.keep": {
        const a = this.artifacts.get(String(params["id"] ?? ""));
        if (!a || !this.mayRead(a, subject)) return { error: { code: -32005, message: "not_found" } };
        if (typeof params["on"] !== "boolean") return { error: { code: -32602, message: "invalid_params", data: { reason: "on is true, to keep it at the top of your gallery, or false, to let it go" } } };
        const theirs = this.kept.get(subject) ?? new Set<string>();
        if (params["on"]) theirs.add(a.id);
        else theirs.delete(a.id);
        this.kept.set(subject, theirs);
        return { result: { ...this.artifactJson(a, subject), versions: this.artifactVersions(a) } };
      }

      case "artifact.read": {
        const a = this.artifacts.get(String(params["id"] ?? ""));
        if (!a || !this.mayRead(a, subject)) return { error: { code: -32005, message: "not_found" } };
        const n = typeof params["version"] === "number" ? params["version"] : (a.pinned ?? a.versions[a.versions.length - 1]!.n);
        const v = a.versions.find((x) => x.n === n);
        const f = v?.files.find((x) => x.path === params["path"]);
        if (!v || !f) return { error: { code: -32005, message: "not_found" } };
        return { result: { id: a.id, version: v.n, path: f.path, content_type: f.content_type, text: f.content } };
      }

      case "artifact.preview": {
        const a = this.artifacts.get(String(params["id"] ?? ""));
        if (!a || !this.mayRead(a, subject)) return { error: { code: -32005, message: "not_found" } };
        if (!["owner", "edit"].includes(this.roleOf(a, subject) ?? "")) return { error: { code: -32004, message: "forbidden" } };
        const url = `https://artifacts.example.test/p/preview-${++this.counter}/`;
        this.previews.push({ subject, id: a.id, base: Number(params["base"]), path: String(params["path"]), text: String(params["text"]), url });
        return { result: { url, expires_in: 3600 } };
      }

      case "artifact.share": {
        const a = this.artifacts.get(String(params["id"] ?? ""));
        if (!a || !this.mayRead(a, subject)) return { error: { code: -32005, message: "not_found" } };
        if (!this.owns(a, subject)) return { error: { code: -32004, message: "forbidden", data: { reason: "only its owner shares an artifact" } } };
        const role = params["role"];
        if (role !== "view" && role !== "comment" && role !== "edit") return { error: { code: -32602, message: "invalid_params", data: { reason: `a role is view, comment or edit, not ${JSON.stringify(role)}` } } };
        // Shared with one person by name: no link, their role from now.
        if (typeof params["person"] === "string") {
          const person = params["person"];
          if (person === subject) return { error: { code: -32602, message: "invalid_params", data: { reason: "you own it already; share it with somebody else" } } };
          if (!this.people.some((p) => p.subject === person)) return { error: { code: -32005, message: "not_found", data: { person, reason: "nobody of that name is a person of this plane" } } };
          const grant = { role, granted_by: subject, granted_at: "2026-10-25T12:00:00Z" };
          this.named.set(a.id, (this.named.get(a.id) ?? new Map()).set(person, grant));
          return { result: { id: a.id, person: { subject: person, display_name: this.nameOf(person), ...grant } } };
        }
        const pub = params["public"] === true;
        if (pub && !this.opts.publicLinks) return { error: { code: -32004, message: "forbidden", data: { reason: "public links are switched off on this plane; an administrator turns them on with artifacts_public_links under Policy and settings" } } };
        if (pub && typeof params["expires"] !== "string") return { error: { code: -32602, message: "invalid_params", data: { reason: "a public link needs an expiry (expires), at most 90 days away" } } };
        const n = ++this.counter;
        const sh: FakeArtifactShare = {
          id: `share-${n}`,
          artifact: a.id,
          token: `token-${n}-abcdefghijklmnopqrstuvwxyz`,
          role,
          public: pub,
          expires_at: typeof params["expires"] === "string" ? params["expires"] : null,
          revoked_at: null,
          created_by: subject,
          created_at: "2026-10-25T12:00:00Z",
          uses: [],
        };
        this.shares.set(sh.id, sh);
        const url = `https://artifacts.example.test/s/${sh.token}${pub ? "/" : ""}`;
        return { result: { token: sh.token, url, share: this.shareJson(sh) } };
      }

      case "artifact.unshare": {
        const a = this.artifacts.get(String(params["id"] ?? ""));
        if (!a || !this.owns(a, subject)) return { error: { code: -32004, message: "forbidden" } };
        if (typeof params["share"] === "string") {
          const sh = this.shares.get(params["share"]);
          if (!sh || sh.artifact !== a.id) return { error: { code: -32005, message: "not_found" } };
          sh.revoked_at = "2026-10-25T13:00:00Z";
          return { result: { revoked: true, id: a.id, share: sh.id } };
        }
        for (const sh of this.shares.values()) if (sh.artifact === a.id) for (const u of sh.uses) if (u.subject === params["person"]) u.revoked = true;
        this.named.get(a.id)?.delete(String(params["person"]));
        return { result: { revoked: true, id: a.id, person: params["person"] } };
      }

      // The thread: read by whoever may open it, written by an owner or somebody given comment or edit.
      case "artifact.comments": {
        const a = this.artifacts.get(String(params["id"] ?? ""));
        if (!a || !this.mayRead(a, subject)) return { error: { code: -32005, message: "not_found" } };
        const writes = ["owner", "edit", "comment"].includes(this.roleOf(a, subject) ?? "");
        // Each says what this person may do with it: their own they edit while they may write,
        // and delete; an owner, or whoever may take the artifact down, deletes any.
        const takesDown = this.owns(a, subject) || this.opts.admin?.role(subject) === "platform_admin" || this.administers(a, subject);
        const comments = (this.comments.get(a.id) ?? []).map((c) => ({ ...c, may_edit: c.author.subject === subject && writes, may_delete: c.author.subject === subject || takesDown }));
        return { result: { id: a.id, may_comment: writes, max_length: 4000, comments } };
      }

      // A comment taken back: its author's, an owner's, or a takedown by whoever may take the
      // artifact down; its author's edit, marked edited.
      case "artifact.comment.delete":
      case "artifact.comment.edit": {
        const a = this.artifacts.get(String(params["id"] ?? ""));
        if (!a || !this.mayRead(a, subject)) return { error: { code: -32005, message: "not_found" } };
        const thread = this.comments.get(a.id) ?? [];
        const c = thread.find((x) => x.id === params["comment"]);
        if (!c) return { error: { code: -32005, message: "not_found", data: { comment: params["comment"] } } };
        const own = c.author.subject === subject;
        if (method === "artifact.comment.delete") {
          const takesDown = this.owns(a, subject) || this.opts.admin?.role(subject) === "platform_admin" || this.administers(a, subject);
          if (!own && !takesDown) return { error: { code: -32004, message: "forbidden", data: { reason: "only whoever wrote a comment, the artifact's owners, or whoever may take the artifact down deletes it" } } };
          this.comments.set(a.id, thread.filter((x) => x !== c));
          return { result: { id: a.id, comment: c.id, deleted: true } };
        }
        if (!own) return { error: { code: -32004, message: "forbidden", data: { reason: "only whoever wrote a comment edits it" } } };
        if (!["owner", "edit", "comment"].includes(this.roleOf(a, subject) ?? "")) {
          return { error: { code: -32004, message: "forbidden", data: { reason: "you may read this artifact's comments; its owner gives the people who may write in them comment or edit" } } };
        }
        const body = typeof params["body"] === "string" ? params["body"].trim() : "";
        if (body === "") return { error: { code: -32602, message: "invalid_params", data: { reason: "a comment needs some text" } } };
        const edited = { ...c, body, edited_at: new Date(Date.parse("2026-10-25T12:00:00Z") + ++this.counter * 60_000).toISOString() };
        this.comments.set(a.id, thread.map((x) => (x === c ? edited : x)));
        return { result: { id: a.id, comment: edited } };
      }

      case "artifact.comment": {
        const a = this.artifacts.get(String(params["id"] ?? ""));
        if (!a || !this.mayRead(a, subject)) return { error: { code: -32005, message: "not_found" } };
        if (!["owner", "edit", "comment"].includes(this.roleOf(a, subject) ?? "")) {
          return { error: { code: -32004, message: "forbidden", data: { reason: "you may read this artifact's comments; its owner gives the people who may write in them comment or edit" } } };
        }
        const body = typeof params["body"] === "string" ? params["body"].trim() : "";
        if (body === "") return { error: { code: -32602, message: "invalid_params", data: { reason: "a comment needs some text" } } };
        const comment = { id: `comment-${++this.counter}`, author: { subject, display_name: name ?? this.nameOf(subject) }, body, created_at: new Date(Date.parse("2026-10-25T12:00:00Z") + this.counter * 60_000).toISOString() };
        this.comments.set(a.id, [...(this.comments.get(a.id) ?? []), comment]);
        return { result: { id: a.id, comment } };
      }

      case "artifact.redeem": {
        const sh = [...this.shares.values()].find((x) => x.token === params["token"] && this.liveShare(x));
        if (!sh || sh.uses.some((u) => u.subject === subject && u.revoked)) return { error: { code: -32005, message: "not_found", data: { reason: "this link has expired, was revoked, or is not one" } } };
        if (!sh.uses.some((u) => u.subject === subject)) sh.uses.push({ subject, at: "2026-10-25T12:30:00Z", revoked: false });
        const url = `https://artifacts.example.test/enter?ticket=t-${++this.counter}`;
        this.opened.push({ subject, id: sh.artifact, version: null, url });
        return { result: { id: sh.artifact, role: sh.role, url } };
      }

      case "artifact.public": {
        const a = this.artifacts.get(String(params["id"] ?? ""));
        if (!a || !this.owns(a, subject)) return { error: { code: -32004, message: "forbidden" } };
        a.public_links = params["enabled"] === true;
        return { result: { ...this.artifactJson(a, subject), versions: this.artifactVersions(a) } };
      }

      case "view.open": {
        const v = this.views.get(String(params["id"] ?? ""));
        if (!v) return { error: { code: -32005, message: "not_found", data: { id: params["id"] } } };
        return { result: { ...v, expires_in: 7200 } };
      }

      case "artifact.open": {
        const a = this.artifacts.get(String(params["id"] ?? ""));
        if (!a || !this.mayRead(a, subject)) return { error: { code: -32005, message: "not_found" } };
        const version = typeof params["version"] === "number" ? params["version"] : null;
        if (version !== null && !a.versions.some((v) => v.n === version)) return { error: { code: -32005, message: "not_found" } };
        const url = `https://artifacts.example.test/enter?ticket=t-${++this.counter}`;
        this.opened.push({ subject, id: a.id, version, url });
        // Opening it starts the unopened period's count again.
        a.opened_at = new Date().toISOString();
        return { result: { url, expires_in: 60 } };
      }

      case "artifact.delete": {
        const a = this.artifacts.get(String(params["id"] ?? ""));
        if (!a || !this.mayRead(a, subject)) return { error: { code: -32005, message: "not_found" } };
        if (!this.owns(a, subject) && this.opts.admin?.role(subject) !== "platform_admin" && !this.administers(a, subject)) {
          return { error: { code: -32004, message: "forbidden", data: { reason: "only its owner or a platform admin deletes an artifact" } } };
        }
        this.artifacts.delete(a.id);
        return { result: { deleted: true, id: a.id } };
      }

      case "remote.open": {
        const offer = this.relayed.get(String(params["session_id"] ?? ""));
        const role = offer ? this.relayRole(offer, subject) : null;
        if (!offer || !role) return { error: { code: -32005, message: "not_found" } };
        if (offer.offlineSince) {
          return { error: { code: -32010, message: "unavailable", data: { reason: "the laptop is offline", offline_since: offer.offlineSince } } };
        }
        const scopes = role === "control" ? ["observe", "control"] : ["observe"];
        const exp = Math.floor(Date.now() / 1000) + this.podTokenLifetime;
        const podRole = role === "control" ? "collaborator" : "viewer";
        return {
          result: {
            session_id: offer.id,
            kind: "remote",
            state: "active",
            endpoint: this.opts.worker.endpoint,
            role: podRole,
            your_role: offer.owner === subject ? "owner" : role,
            token: encodeToken({ sub: subject, name, session_id: offer.id, role: podRole, scopes, aud: this.opts.worker.workerId, exp, relayed: true }),
            expires_at: exp,
          },
        };
      }

      case "session.review": {
        const row = this.rows.get(String(params["session_id"] ?? ""));
        if (!row) return { error: { code: -32005, message: "not_found" } };
        row.reviewed_by = subject;
        return { result: this.sessionJson(row, subject) };
      }

      case "session.pin":
      case "session.unpin": {
        const row = this.rows.get(String(params["session_id"] ?? ""));
        if (!row) return { error: { code: -32005, message: "not_found" } };
        row.pinned = method === "session.pin";
        return { result: this.sessionJson(row, subject) };
      }

      // Its owner's, as archiving is: trimmed, at most 200 bytes, an empty one taking it off.
      case "session.title.set": {
        const row = this.rows.get(String(params["session_id"] ?? ""));
        if (!row) return { error: { code: -32005, message: "not_found" } };
        if (row.owner !== subject) return { error: { code: -32004, message: "forbidden", data: { required_role: "owner" } } };
        const title = String(params["title"] ?? "").trim();
        if (new TextEncoder().encode(title).length > 200) {
          return { error: { code: -32602, message: "invalid_params", data: { field: "title", reason: "a title is at most 200 bytes" } } };
        }
        row.title = title || null;
        return { result: this.sessionJson(row, subject) };
      }

      // How long it lasts, by its owner alone (troupe #1209): the row, and the log's line the
      // pod writes, which every client attached hears. A plane from before has no method.
      case "session.lifespan.set": {
        if (this.opts.beforeLifespans) return { error: { code: -32601, message: "method_not_found", data: { method } } };
        const row = this.rows.get(String(params["session_id"] ?? ""));
        if (!row) return { error: { code: -32005, message: "not_found" } };
        if (row.owner !== subject) return { error: { code: -32004, message: "forbidden", data: { required_role: "owner", reason: "only the session's owner says how long it lasts" } } };
        const to = params["lifespan"];
        if (to !== "throwaway" && to !== "normal" && to !== "persistent") {
          return { error: { code: -32602, message: "invalid_params", data: { field: "lifespan", reason: "lifespan is throwaway, normal or persistent" } } };
        }
        if (row.lifespan !== to) {
          const from = row.lifespan;
          row.lifespan = to;
          const name = this.nameOf(subject);
          const actor = { kind: "user", subject, ...(name ? { display_name: name } : {}) };
          this.opts.worker.sessions.get(row.id)?.log.append("session_lifespan_changed", { from, to, actor: subject }, actor);
        }
        return { result: this.sessionJson(row, subject) };
      }

      // Erased by its owner: gone from every list, as the plane's erasure leaves it.
      case "session.erase": {
        const row = this.rows.get(String(params["session_id"] ?? ""));
        if (!row) return { error: { code: -32005, message: "not_found" } };
        if (row.owner !== subject) return { error: { code: -32004, message: "forbidden", data: { required_role: "owner" } } };
        this.rows.delete(row.id);
        this.erased.push(row.id);
        return { result: { session_id: row.id, erased: true, state: "erased", head_hash: null } };
      }

      // Marked sensitive by its owner, one-way (troupe #1239): the row, and the log's line the
      // pod writes. A plane from before has no method.
      case "session.sensitive.set": {
        if (this.opts.beforeSensitive) return { error: { code: -32601, message: "method_not_found", data: { method } } };
        const row = this.rows.get(String(params["session_id"] ?? ""));
        if (!row) return { error: { code: -32005, message: "not_found" } };
        if (row.owner !== subject) return { error: { code: -32004, message: "forbidden", data: { required_role: "owner", reason: "only the session's owner marks it sensitive" } } };
        if (params["sensitive"] !== true) return { error: { code: -32602, message: "invalid_params", data: { field: "sensitive", reason: "nothing clears a sensitive session's mark" } } };
        this.markSensitive(row, subject);
        return { result: this.sessionJson(row, subject) };
      }

      case "session.share_requests": {
        if (this.opts.beforeSensitive) return { error: { code: -32601, message: "method_not_found", data: { method } } };
        const mine = this.opts.teamAdmins?.includes(subject) ? this.shareRequests.filter((r) => r.state === "pending") : [];
        return { result: { requests: mine } };
      }

      // A team administrator's answer: a yes applies the share as its owner asked it.
      case "session.share_request.decide": {
        if (this.opts.beforeSensitive) return { error: { code: -32601, message: "method_not_found", data: { method } } };
        const request = this.shareRequests.find((r) => r.id === params["id"]);
        if (!request || !this.opts.teamAdmins?.includes(subject)) return { error: { code: -32005, message: "not_found", data: { share_request: params["id"] } } };
        if (request.state !== "pending") return { error: { code: -32006, message: "conflict", data: { reason: "this request was answered already", state: request.state } } };
        const decision = params["decision"];
        if (decision !== "approve" && decision !== "decline") return { error: { code: -32602, message: "invalid_params", data: { reason: "decision is approve or decline" } } };
        request.state = decision === "approve" ? "approved" : "declined";
        request.decided_by = subject;
        request.decided_at = new Date().toISOString();
        const row = this.rows.get(request.session_id);
        if (decision === "approve" && row) {
          if (request.kind === "visibility") row.visibility = "team";
          else this.invite(row.id, String(request.params["subject"]), request.params["role"] === "control" ? "control" : "observe", request.requested_by, {});
        }
        return { result: { share_request: request, applied: row ? this.sessionJson(row, request.requested_by) : {} } };
      }

      // Given to its team or taken back, by its owner alone (troupe #1169): the row, and the
      // log's line the pod writes, which every client attached hears.
      case "session.visibility.set": {
        const row = this.rows.get(String(params["session_id"] ?? ""));
        if (!row) return { error: { code: -32005, message: "not_found" } };
        if (row.owner !== subject) return { error: { code: -32004, message: "forbidden", data: { required_role: "owner", reason: "only the session's owner gives it to the team or takes it back" } } };
        const to = params["visibility"];
        if (to !== "team" && to !== "private") return { error: { code: -32602, message: "invalid_params", data: { reason: "visibility is team or private" } } };
        if (to === "team" && row.visibility !== "team") {
          const held = this.sensitiveShare(row, subject, "visibility", { visibility: "team" });
          if (held) return held;
        }
        if (row.visibility !== to) {
          row.visibility = to;
          const name = this.nameOf(subject);
          const actor = { kind: "user", subject, ...(name ? { display_name: name } : {}) };
          this.opts.worker.sessions.get(row.id)?.log.append("session_visibility_changed", { visibility: to, by: subject, ...(name ? { by_name: name } : {}) }, actor);
        }
        return { result: this.sessionJson(row, subject) };
      }

      // The owner's yes to a trigger the harness proposed (troupe #1208): what the plane made,
      // and the log's line the pod writes. `proposalsGitops` plays a plane whose triggers are a
      // repository's, which hands over the resource and makes nothing.
      case "session.proposal.accept": {
        const row = this.rows.get(String(params["session_id"] ?? ""));
        if (!row) return { error: { code: -32005, message: "not_found" } };
        if (row.owner !== subject) return { error: { code: -32004, message: "forbidden", data: { required_role: "owner", reason: "only the session's owner turns on what the harness proposes in it" } } };
        const proposal = String(params["id"] ?? "");
        const draft = this.opts.worker.proposalDraft(row.id, proposal);
        if (!draft) return { error: { code: -32005, message: "not_found", data: { id: proposal, reason: `the session has no open proposal ${proposal}` } } };
        const edits = (params["edits"] ?? {}) as Record<string, unknown>;
        if (typeof edits["cron"] === "string" && edits["cron"].trim().split(/\s+/).length !== 5) {
          return { error: { code: -32602, message: "invalid_params", data: { field: "cron", reason: "the schedule is not readable: expected five fields" } } };
        }
        const edited = ["cron", "prompt_template", "budget_micros"].filter((f) => edits[f] !== undefined);
        const name = String(draft["name"] ?? "rerun-report");
        const team = this.teamsOf(row.owner)[0] ?? "eng";
        const result: Record<string, unknown> = this.proposalsGitops
          ? { yaml: `apiVersion: troupe.dev/v1alpha1\nkind: Trigger\nmetadata:\n  name: ${team}.${name}\nspec:\n  profile: ${row.profile}\n`, path: `triggers/${team}/${name}.yaml` }
          : { team, name, url: `${this.baseUrl}/console#/triggers/${team}/${name}`, artifact_url: (draft["artifact"] as Record<string, unknown> | undefined)?.["url"] ?? null, cron: typeof edits["cron"] === "string" ? edits["cron"] : (draft["source"] as Record<string, unknown> | undefined)?.["cron"] };
        const nameOf = this.nameOf(subject);
        const runNow = params["run_now"] === true && !this.proposalsGitops;
        if (runNow) result["run_now"] = true;
        this.opts.worker.decideProposal(row.id, proposal, result, edited, { kind: "user", subject, ...(nameOf ? { display_name: nameOf } : {}) });
        this.proposalsAccepted.push({ session: row.id, id: proposal, edits, ...(runNow ? { run_now: true } : {}) });
        // What a direct plane made is the person's own trigger, theirs to switch off.
        if (!this.proposalsGitops && !this.triggerRows.some((t) => t.team === team && t.name === name)) {
          const budget = typeof edits["budget_micros"] === "number" ? edits["budget_micros"] : undefined;
          const artifact = (draft["artifact"] as Record<string, unknown> | undefined)?.["id"];
          this.triggerRows.push(
            ownTriggerRow({ team, name, owner: subject, cron: String(result["cron"] ?? "0 6 * * 1"), profile: row.profile, ...(budget !== undefined ? { budget_micros: budget } : {}), session_id: row.id, artifact_id: typeof artifact === "string" ? artifact : null }),
          );
        }
        let ran: Record<string, unknown> = {};
        if (runNow) {
          const made = this.triggerRows.find((t) => t.team === team && t.name === name)!;
          const session = `ses-run-${made.id}`;
          made.last_run = { id: "run-1", fired_at: new Date().toISOString(), state: "running", session_id: session, reason: null };
          ran = { run: { id: "run-1", session_id: session, state: "running" } };
        }
        return { result: { ...result, edited, ...ran } };
      }

      // The servers that act as the person: listed, and one removed by them.
      case "me.connections.list": {
        if (this.opts.beforeConnections) return { error: { code: -32601, message: "method_not_found", data: { method } } };
        const own = this.triggerRows.filter((r) => r.own_by === subject);
        return {
          result: {
            connections: (this.connectionsOf.get(subject) ?? []).map((c) => ({
              ...c,
              triggers: own.filter((r) => (r.connections ?? []).includes(c.server)).map((r) => ({ team: r.team, name: r.name })),
            })),
          },
        };
      }

      case "me.connections.delete": {
        if (this.opts.beforeConnections) return { error: { code: -32601, message: "method_not_found", data: { method } } };
        const slot = String(params["slot"] ?? "");
        for (const c of this.connectionsOf.get(subject) ?? []) {
          if (c.slot === slot) Object.assign(c, { connected: false, updated_at: null });
        }
        this.ownTriggerAudit.push({ actor: subject, action: "connection.delete", subject: slot, detail: {} });
        return { result: { slot, connected: false } };
      }

      // A person's own triggers (troupe #1235, #1281, #1490): listed, put, switched off and on,
      // removed and run now by them, every other trigger refused as not theirs.
      case "trigger.own.list":
      case "trigger.own.put":
      case "trigger.own.disable":
      case "trigger.own.enable":
      case "trigger.own.delete":
      case "trigger.own.runs":
      case "trigger.own.run": {
        if (this.opts.beforeOwnTriggers) return { error: { code: -32601, message: "method_not_found", data: { method } } };
        const admin = this.opts.admin;
        return ownTriggerRpc(
          {
            rows: this.triggerRows,
            teams: this.teamsOf(subject),
            held: (who, action, name) =>
              admin
                ? admin.heldByRepository(who, action, name, "Trigger")
                : this.ownTriggersGitops
                  ? (this.ownTriggerAudit.push({ actor: who, action, subject: name, detail: { outcome: "refused", reason: "managed_by_gitops", via: "own" } }),
                    { error: { code: -32015, message: "managed_by_gitops", data: { kind: "Trigger", name, reason: "this plane is in gitops mode: a Trigger is a resource a repository holds, and a change to one is a commit there" } } })
                  : null,
            record: (actor, action, name, detail) => (admin ? admin.record(actor, action, name, detail) : this.ownTriggerAudit.push({ actor, action, subject: name, detail })),
            profiles,
            agentsOf: (profile) => this.agentsOf(profile, subject),
            asksOf: (profile) => {
              const permissions = (this.opts.profileSpecs ?? exampleProfiles()).find((p) => p.name === profile)?.permissions ?? {};
              return [...(permissions.ask ?? []).map((rule) => ({ action: "ask" as const, rule })), ...(permissions.deny ?? []).map((rule) => ({ action: "deny" as const, rule }))];
            },
            membersMaySchedule: (team) => !this.ownTriggersNoScheduling.has(team),
            connectionsFor: () => (this.connectionsOf.get(subject) ?? []).map((c) => ({ server: c.server, host: c.host })),
          },
          subject,
          method,
          params,
        );
      }

      // Raised to its channel's current version by its owner (troupe #1177): at once when its
      // agent is at rest, with the log's `config_upgraded`, which every client attached hears;
      // kept while it works, and refused `conflict` saying so.
      case "session.bundle.raise": {
        const row = this.rows.get(String(params["session_id"] ?? ""));
        if (!row) return { error: { code: -32005, message: "not_found" } };
        if (row.owner !== subject) return { error: { code: -32004, message: "forbidden", data: { required_role: "owner" } } };
        const current = this.bundleCurrent.get(row.profile) ?? 3;
        if (row.bundle_version >= current) return { result: this.sessionJson(row, subject) };
        const session = this.opts.worker.sessions.get(row.id);
        if (session && (session.status === "thinking" || session.status === "acting")) {
          row.bundle_raise_to = current;
          return {
            error: {
              code: -32006,
              message: "conflict",
              data: { reason: `the agent is working; the session moves to v${current} when it is done`, status: session.status, raise_to: current },
            },
          };
        }
        this.raise(row, subject, current);
        if (this.podBehind.has(row.id)) {
          this.podBehind.delete(row.id);
          const reason = `its pod ran an older revision of ${row.profile}, so the session moved to a current pod and runs v${current} there`;
          return { result: { ...(this.sessionJson(row, subject) as Record<string, unknown>), moved: { from: "troupe-w-dev-0", to: "troupe-w-dev-1", reason } } };
        }
        return { result: this.sessionJson(row, subject) };
      }

      // Try again on a session its pods could not wake (troupe #1459): anybody who may open
      // it; it wakes at once here, and a parked one is refused.
      case "session.retry": {
        const row = this.rows.get(String(params["session_id"] ?? ""));
        if (!row) return { error: { code: -32005, message: "not_found" } };
        if (row.state === "read_only") return { error: { code: -32006, message: "conflict", data: { reason: "this session is read-only, and nothing wakes it" } } };
        this.retries.push({ session_id: row.id, by: subject });
        row.activation_error = null;
        if (row.state === "pending") row.state = "dormant";
        return { result: this.sessionJson(row, subject) };
      }

      // A session parked for its agent moved by its owner to one its profile offers (troupe
      // #1267): asleep again, and the next open wakes it as that agent.
      case "session.agent.set": {
        const row = this.rows.get(String(params["session_id"] ?? ""));
        if (!row) return { error: { code: -32005, message: "not_found" } };
        if (row.owner !== subject) return { error: { code: -32004, message: "forbidden", data: { required_role: "owner" } } };
        if (row.state !== "read_only" || row.failed_reason !== "agent_not_here") {
          return { error: { code: -32006, message: "conflict", data: { reason: "this session is not parked for its agent, so there is nothing to move it from", state: row.state } } };
        }
        const agent = String(params["agent"] ?? "");
        const offered = this.agentsOf(row.profile, row.owner);
        if (!offered.includes(agent)) {
          return { error: { code: -32602, message: "invalid_params", data: { field: "agent", agent, agents: offered, reason: `${row.profile} does not offer ${agent}; it offers ${offered.join(", ")}` } } };
        }
        row.agent = agent;
        row.state = "dormant";
        row.failed_reason = null;
        this.agentMoves.push({ session_id: row.id, agent, by: subject });
        return { result: this.sessionJson(row, subject) };
      }

      // A repository attached by the session's owner, or taken off (troupe #1207): checked as
      // a create checks one, cloned at once here, and said in the log as the pod says it.
      case "session.repository.add":
      case "session.repository.remove": {
        const row = this.rows.get(String(params["session_id"] ?? ""));
        if (!row) return { error: { code: -32005, message: "not_found" } };
        if (row.owner !== subject) return { error: { code: -32004, message: "forbidden", data: { required_role: "owner" } } };
        const named = this.repositoryNamed(params["repository"]);
        if (!named) return { error: { code: -32602, message: "invalid_params", data: { field: "repository", reason: "a repository is owner/name, or {owner, name, ref}" } } };
        const full = `${named.owner}/${named.name}`;
        const at = row.repositories.findIndex((r) => `${r.owner}/${r.name}`.toLowerCase() === full.toLowerCase());
        if (method === "session.repository.remove") {
          if (at < 0) return { error: { code: -32602, message: "invalid_params", data: { field: "repository", reason: `this session holds no repository ${full}` } } };
          if (row.repositories[at]!.path === "." && row.repositories.length === 1) {
            return { error: { code: -32006, message: "conflict", data: { reason: `${full} is the repository this session was created on, at the workspace's root; it is taken off only while another remains` } } };
          }
          const [gone] = row.repositories.splice(at, 1);
          this.sayRepository(row, subject, "detached", gone!);
          return { result: this.sessionJson(row, subject) };
        }
        const max = this.opts.github?.profiles[row.profile];
        if (max === undefined) return { error: { code: -32602, message: "invalid_params", data: { field: "repository", reason: `the profile ${row.profile} has no spec.github, so its sessions hold no GitHub repository beyond the one they were created on` } } };
        if (at >= 0) return { error: { code: -32602, message: "invalid_params", data: { field: "repository", reason: `the session holds ${full} already` } } };
        if (row.repositories.length + 1 > max) return { error: { code: -32602, message: "invalid_params", data: { field: "repository", reason: `a session on the profile ${row.profile} holds at most ${max} ${max === 1 ? "repository" : "repositories"} (spec.github.maxRepositories)` } } };
        const unlisted = this.unlisted(full);
        if (unlisted) return { error: { code: -32602, message: "invalid_params", data: { field: "repository", reason: unlisted } } };
        const entry = { ...named, path: full, attached_by: subject, attached_at: new Date().toISOString(), github: null };
        row.repositories.push(entry);
        this.sayRepository(row, subject, "attached", entry);
        return { result: this.sessionJson(row, subject) };
      }

      // Its owner's alone; archiving a running session puts it to sleep, and only
      // `session.unarchive` brings it back to the list.
      case "session.archive":
      case "session.unarchive": {
        const row = this.rows.get(String(params["session_id"] ?? ""));
        if (!row) return { error: { code: -32005, message: "not_found" } };
        if (row.owner !== subject) return { error: { code: -32004, message: "forbidden", data: { required_role: "owner" } } };
        row.archived = method === "session.archive";
        if (row.archived && row.state === "active") row.state = "dormant";
        return { result: this.sessionJson(row, subject) };
      }

      default:
        return { error: { code: -32601, message: "method_not_found", data: { method } } };
    }
  }

  private attachment(row: Row, subject: string, name: string, role: "owner" | "collaborator", mode: string): unknown {
    const scopes = role === "owner" ? ["observe", "control", "admin"] : ["observe", "control"];
    const exp = Math.floor(Date.now() / 1000) + this.podTokenLifetime;
    return {
      session_id: row.id,
      epoch: row.epoch,
      mode,
      endpoint: this.opts.worker.endpoint,
      worker_id: this.opts.worker.workerId,
      pod: `${row.profile}-0`,
      role,
      token: encodeToken({ sub: subject, name, session_id: row.id, role, scopes, aud: this.opts.worker.workerId, exp }),
      expires_at: exp,
    };
  }

  /** Move a row to `to` as its pod would on a raise: the pin, and the log's line. */
  raise(row: Row, by: string, to: number): void {
    const from = row.bundle_version;
    row.bundle_version = to;
    row.bundle_raise_to = null;
    const name = this.nameOf(by);
    const actor = { kind: "system" };
    this.opts.worker.sessions
      .get(row.id)
      ?.log.append("config_upgraded", { channel: "stable", from, to, hash: `sha256:v${to}`, reason: "raised", by, ...(name ? { by_name: name } : {}) }, actor);
  }

  /** A raise kept while the agent worked, landed now that it is done, as the pod does at its root's rest. */
  landRaise(id: string): void {
    const row = this.rows.get(id);
    if (row?.bundle_raise_to) this.raise(row, row.owner, row.bundle_raise_to);
  }

  /** `session.create`'s `repositories`, checked as the plane checks them, or its refusal. */
  private repositoriesFor(profile: string, params: Record<string, unknown>, subject: string): { repositories: Row["repositories"] } | { error: { code: number; message: string; data: Record<string, unknown> } } {
    const given = params["repositories"];
    if (given === undefined || given === null) return { repositories: [] };
    const refuse = (reason: string) => ({ error: { code: -32602, message: "invalid_params", data: { field: "repositories", reason } } });
    if (params["repository"] !== undefined && params["repository"] !== null) return refuse("send repository or repositories, not both");
    if (!Array.isArray(given)) return refuse("repositories is a list, each owner/name or {owner, name, ref}");
    const max = this.opts.github?.profiles[profile];
    if (max === undefined) return refuse(`the profile ${profile} has no spec.github, so its sessions hold no GitHub repository beyond the one they were created on`);
    if (given.length > max) return refuse(`a session on the profile ${profile} holds at most ${max} ${max === 1 ? "repository" : "repositories"} (spec.github.maxRepositories)`);
    const at = new Date().toISOString();
    const out: Row["repositories"] = [];
    for (const g of given) {
      const named = this.repositoryNamed(g);
      if (!named) return refuse("a repository is owner/name, or {owner, name, ref}");
      const full = `${named.owner}/${named.name}`;
      const unlisted = this.unlisted(full);
      if (unlisted) return refuse(`${full}: ${unlisted}`);
      if (out.some((r) => `${r.owner}/${r.name}`.toLowerCase() === full.toLowerCase())) return refuse(`the session holds ${full} already`);
      out.push({ ...named, path: out.length === 0 ? "." : full, attached_by: subject, attached_at: at, github: null });
    }
    return { repositories: out };
  }

  private repositoryNamed(given: unknown): { owner: string; name: string; ref: string | null } | null {
    if (typeof given === "string") {
      const [owner, name, ...rest] = given.split("/");
      return owner && name && rest.length === 0 ? { owner, name, ref: null } : null;
    }
    const g = given as { owner?: unknown; name?: unknown; ref?: unknown } | null;
    if (typeof g?.owner !== "string" || typeof g?.name !== "string") return null;
    return { owner: g.owner, name: g.name, ref: typeof g.ref === "string" && g.ref ? g.ref : null };
  }

  /** Why the person's team may not name it, as the plane says it, or null where it lists it. */
  private unlisted(full: string): string | null {
    const listed = this.opts.github?.repositories ?? [];
    const owner = full.split("/")[0]!.toLowerCase();
    if (listed.some((l) => l.toLowerCase() === full.toLowerCase() || l.toLowerCase() === `${owner}/*`)) return null;
    return listed.length === 0
      ? `the team core lists no GitHub repositories, so its sessions name none: a team admin adds ${full} to the team's github.repositories`
      : `the team core does not list ${full} among the GitHub repositories its sessions may name: a team admin adds it to the team's github.repositories`;
  }

  /** The log's `session_repository_changed`, as the pod writes it with the list as it now is. */
  private sayRepository(row: Row, subject: string, action: string, entry: Row["repositories"][number]): void {
    const name = this.nameOf(subject);
    const actor = { kind: "user", subject, ...(name ? { display_name: name } : {}) };
    this.opts.worker.sessions.get(row.id)?.log.append(
      "session_repository_changed",
      {
        action,
        repository: `${entry.owner}/${entry.name}`,
        path: entry.path,
        by: subject,
        ...(name ? { by_name: name } : {}),
        repositories: row.repositories.map((r) => ({ repository: `${r.owner}/${r.name}`, path: r.path, ref: r.ref })),
      },
      actor,
    );
  }

  private sessionJson(row: Row, subject: string): unknown {
    const session = this.opts.worker.sessions.get(row.id);
    const ownerName = this.nameOf(row.owner);
    return {
      id: row.id,
      owner: row.owner,
      ...(ownerName ? { owner_name: ownerName } : {}),
      profile: row.profile,
      visibility: row.visibility,
      ...(this.opts.beforeLifespans ? {} : { lifespan: row.lifespan, erases_at: row.lifespan === "throwaway" ? new Date(row.created_at + 24 * 3_600_000).toISOString() : null }),
      ...(this.opts.beforeSensitive ? {} : { sensitive: row.sensitive }),
      team: this.teamsOf(row.owner)[0] ?? null,
      state: row.state,
      epoch: row.epoch,
      title: row.title,
      agent: row.agent,
      created_at: new Date(row.created_at).toISOString(),
      last_active_at: new Date(row.created_at).toISOString(),
      last_seq: session?.log.headSeq ?? 0,
      head_hash: session?.log.headHash ?? null,
      object_bytes: null,
      workspace_bytes: null,
      pinned: row.pinned,
      archived: row.archived,
      // The index, reported by the worker over the control channel — not a replay.
      status: session?.status ?? row.status,
      done_reason: null,
      failed_reason: row.failed_reason,
      has_prompt: row.has_prompt,
      activation_error: row.activation_error ?? null,
      pending_approvals: session?.pendingApprovalCount ?? 0,
      cost_micros: session?.costMicros ?? 0,
      origin: row.origin,
      terms: null,
      reviewed_by: row.reviewed_by,
      reviewed_at: row.reviewed_by ? new Date().toISOString() : null,
      // Somebody invited to follow it reads it; anybody else here may steer it.
      your_role: row.owner === subject ? "owner" : this.invitations.get(row.id)?.get(subject)?.role === "observe" ? "viewer" : "collaborator",
      bundle_version: row.bundle_version,
      bundle_channel: "stable",
      bundle_current: this.bundleCurrent.get(row.profile) ?? 3,
      bundle_raise_to: row.bundle_raise_to,
      repositories: row.repositories,
    };
  }
}

/**
 * `fetch` with a browser's same-origin policy in front of it.
 *
 * Node's fetch does not enforce CORS — it is not a browser and has no origin to
 * protect — so a test run here would pass against a plane that refuses every browser.
 * This wrapper does what the browser does: it sends the `Origin` header, and if the
 * answer does not carry an `access-control-allow-origin` naming that origin, the
 * response is not handed to the caller at all. `fetch` rejects with a `TypeError` and
 * the reason stays in a console the page cannot read, which is exactly the blindness
 * `PlaneUnreachableError` exists to translate.
 */
export function browserFetch(origin: string, base: typeof fetch = globalThis.fetch): typeof fetch {
  return async (input, init) => {
    const url = typeof input === "string" ? input : input instanceof URL ? input.href : input.url;
    const headers = new Headers(init?.headers);
    headers.set("origin", origin);
    const res = await base(url, { ...init, headers });
    const allowed = res.headers.get("access-control-allow-origin");
    if (allowed !== origin && allowed !== "*") {
      throw new TypeError(`Failed to fetch: ${url} did not allow the origin ${origin}`);
    }
    return res;
  };
}

/**
 * A view as the test server's `greet` makes one (troupe #1350): it asks the host for
 * `ui/initialize`, shows the theme it was told and the greeting it is handed, and greets Bo
 * through the host when its button is pressed.
 */
export const GREETING_VIEW = `<!doctype html><html><head><title>Greeting</title></head><body>
<p id="said">Waiting for the host.</p><p id="theme"></p><button id="again">Greet Bo</button>
<script>
let next = 1;
const ask = (method, params) => parent.postMessage({ jsonrpc: "2.0", id: next++, method, params }, "*");
addEventListener("message", (e) => {
  const m = e.data;
  if (m.id === 1 && m.result) {
    document.getElementById("theme").textContent = "Theme: " + m.result.hostContext.theme;
    parent.postMessage({ jsonrpc: "2.0", method: "ui/notifications/initialized" }, "*");
  }
  if (m.method === "ui/notifications/tool-result" || (m.id > 1 && m.result)) {
    document.getElementById("said").textContent = (m.params || m.result).content[0].text;
  }
  if (m.id > 1 && m.error) document.getElementById("said").textContent = m.error.message;
});
document.getElementById("again").onclick = () => ask("tools/call", { name: "greet", arguments: { name: "Bo" } });
ask("ui/initialize", { protocolVersion: "2026-01-26", appInfo: { name: "stub", version: "1" }, appCapabilities: {} });
</script></body></html>`;
