// The rules of the prompt-first new-session screen, apart from any screen: the inline
// tokens a message carries, the title its first line gives, which profile is picked when
// nobody picked one and why, how full a profile is, and who can open what it starts.
//
// The desktop app's screen and its tests read these, and the console can; the terminal
// has its own copy of the same rules in Elixir (`Troupe.UI.NewSession`), and the two are
// held to the same examples by their suites.

import { LINE_ENDS } from "./text.js";

/** Where a session runs: a pod on the platform, or this computer's daemon. */
export type NewSessionWhere = "platform" | "local";

/** What the tokens in a message set, each only where it names something that exists. */
export interface MessageTokens {
  profile?: string;
  agent?: string;
  where?: NewSessionWhere;
}

/** The names a token may name: the profiles the person may use and the agents on offer. */
export interface TokenNames {
  profiles: readonly string[];
  agents: readonly string[];
}

const PROFILE = /(^|\s)@([\w.-]+)/g;
const AGENT = /(^|\s)#([\w.-]+)/g;
const WHERE = /(^|\s)\/(local|platform)(?=\s|$)/g;

function first(re: RegExp, text: string, known: readonly string[] | null): string | undefined {
  for (const m of text.matchAll(re)) {
    const name = m[2]!;
    if (!known || known.includes(name)) return name;
  }
  return undefined;
}

/**
 * The tokens in `text`: `@profile`, `#agent`, `/local` or `/platform`, at the start or
 * after whitespace. A `@` or `#` word that names nothing on offer is not a token and stays
 * in the message, so "#123" and "@someone" are what they were.
 */
export function messageTokens(text: string, names: TokenNames): MessageTokens {
  const out: MessageTokens = {};
  const profile = first(PROFILE, text, names.profiles);
  if (profile) out.profile = profile;
  const agent = first(AGENT, text, names.agents);
  if (agent) out.agent = agent;
  const where = first(WHERE, text, null);
  if (where === "local" || where === "platform") out.where = where;
  return out;
}

function strip(text: string, re: RegExp, known: readonly string[] | null): string {
  return text.replace(re, (whole, lead: string, name: string) => (!known || known.includes(name) ? lead : whole));
}

/** The message with its tokens taken out, spaces closed up: what the agent reads. */
export function cleanMessage(text: string, names: TokenNames): string {
  let t = strip(text, PROFILE, names.profiles);
  t = strip(t, AGENT, names.agents);
  t = strip(t, WHERE, null);
  return blankRuns(t, (_run, start, end) => (t[start - 1] === "\n" || t[end] === "\n" ? "" : " ")).trim();
}

/**
 * The text with every run of spaces and tabs replaced by what `replace` makes of it, given
 * the run and where it starts and ends. One walk, by hand: a pattern for a run that ends a
 * line is slow on a long one that does not.
 */
function blankRuns(text: string, replace: (run: string, start: number, end: number) => string): string {
  let out = "";
  let last = 0;
  for (let i = 0; i < text.length; i++) {
    if (text[i] !== " " && text[i] !== "\t") continue;
    let end = i;
    while (end < text.length && (text[end] === " " || text[end] === "\t")) end++;
    out += text.slice(last, i) + replace(text.slice(i, end), i, end);
    last = end;
    i = end - 1;
  }
  return out + text.slice(last);
}

/**
 * The message with the tokens of the kinds a chip was just picked for taken out, so the
 * chip the person clicked is what holds: the last thing they did wins. Left as typed
 * otherwise, trailing spaces aside.
 */
export function stripTokens(text: string, picked: { profile?: unknown; agent?: unknown; where?: unknown }, names: TokenNames): string {
  let t = text;
  if ("profile" in picked) t = strip(t, PROFILE, names.profiles);
  if ("agent" in picked) t = strip(t, AGENT, names.agents);
  if ("where" in picked) t = strip(t, WHERE, null);
  // A run at the start, or at the end of a line, goes; a longer one inside a line is one space.
  return blankRuns(t, (run, start, end) => (start === 0 || end === t.length || LINE_ENDS.includes(t[end]!) ? "" : run.length > 1 ? " " : run));
}

/** The title the cleaned message gives: its first sentence or line, at most 60 characters. */
export function titleFromMessage(cleaned: string): string {
  return (cleaned.split(/\.\s|\.$|\n/)[0] ?? "").trim().slice(0, 60);
}

/** What a create would meet on a profile, from its `profiles.list` row. */
export interface ProfileRoom {
  free: number;
  capacity: number;
  /** No room now, and below the ceiling: a create waits for the next place. */
  full: boolean;
  /** No pod at all and nothing running: scaled to zero, so a create starts a pod. Not full. */
  idle: boolean;
  /** At the administrator's ceiling: a create is refused. */
  atCeiling: boolean;
  maxSessions: number | null;
}

/** The fields of a `profiles.list` row the room is read from. */
export interface ProfileRoomRow {
  name: string;
  capacity: number;
  active_sessions: number;
  max_sessions?: number | null;
}

export function profileRoom(row: ProfileRoomRow): ProfileRoom {
  const maxSessions = typeof row.max_sessions === "number" ? row.max_sessions : null;
  const free = Math.max(0, row.capacity - row.active_sessions);
  const atCeiling = maxSessions !== null && row.active_sessions >= maxSessions;
  const idle = !atCeiling && row.capacity <= 0 && row.active_sessions <= 0;
  return { free, capacity: row.capacity, full: !atCeiling && !idle && free <= 0, idle, atCeiling, maxSessions };
}

/**
 * The agent a session on a profile starts as when none is named: `build` where the profile
 * offers it, else the first it offers, the plane's own rule. `null` where `profiles.list`
 * offers none: the create then names none, and the plane chooses or says why it cannot.
 */
export function defaultProfileAgent(agents: readonly string[] | null | undefined): string | null {
  const offered = agents ?? [];
  return offered.includes("build") ? "build" : (offered[0] ?? null);
}

/** Which profile is picked when nobody picked one, and the sentence that says why. */
export interface AutoPick {
  name: string | null;
  rule: "last" | "instead" | "first" | "none";
  why: string;
}

/**
 * The last-used profile if it has room, else the first with room, in the order the list
 * gives. With none that has room, the last-used one (or the first) all the same, so the
 * screen can offer to queue on it; with no profiles at all, none.
 */
export function autoPickProfile(rows: readonly ProfileRoomRow[], lastUsed: string | null): AutoPick {
  const last = lastUsed ? rows.find((r) => r.name === lastUsed) : undefined;
  // A profile scaled to zero has room: a create there starts a pod rather than waiting.
  const roomy = (r: ProfileRoomRow): boolean => {
    const room = profileRoom(r);
    return (room.free > 0 || room.idle) && !room.atCeiling;
  };
  if (last && roomy(last)) return { name: last.name, rule: "last", why: `Picked ${last.name} because you used it last.` };
  const any = rows.find(roomy);
  if (any && last) return { name: any.name, rule: "instead", why: `Picked ${any.name}: ${last.name} is full right now.` };
  if (any) return { name: any.name, rule: "first", why: `Picked ${any.name}: the first profile with room right now.` };
  const fallback = last ?? rows[0];
  if (fallback) return { name: fallback.name, rule: "none", why: "Every profile is full right now." };
  return { name: null, rule: "none", why: "There is no profile you may start a session on." };
}

/** "A", "A and B", "A, B and C". */
export function andList(names: readonly string[]): string {
  if (names.length <= 1) return names[0] ?? "";
  return `${names.slice(0, -1).join(", ")} and ${names[names.length - 1]}`;
}

/**
 * Who can open the session, as the sentence ends: it follows from where it runs. On the
 * platform it is the team's unless `onlyMe`, a session on the team's profile that only its
 * owner and the people they invite by name can open.
 */
export function whoCanOpen(where: NewSessionWhere, opts: { teams?: readonly string[] | null; private?: boolean; onlyMe?: boolean } = {}): string {
  if (where === "local" || opts.private) return "only you can open it";
  if (opts.onlyMe) return "only you can open it until you invite people";
  const teams = (opts.teams ?? []).filter((t) => typeof t === "string" && t);
  return teams.length > 0 ? `everyone on ${andList(teams)} can open it` : "your team can open it";
}

/** The tick on the platform path, off by default: the session is its owner's until they invite people. */
export const ONLY_ME_TICK = "Only me, until I invite people";

/**
 * What a platform create sends as `visibility`: `team`, everyone on the session's team, or
 * `private`, its owner and the people invited by name. Either runs on the team's profile,
 * pods and budget; "private" here is the plane's word, never a sealed session.
 */
export function platformVisibility(onlyMe: boolean): "team" | "private" {
  return onlyMe ? "private" : "team";
}

/** The line under the tick: who can open the session either way. */
export function onlyMeSentence(onlyMe: boolean, teams: readonly string[] | null = null): string {
  if (onlyMe) return "Only you can open it until you invite people; administrators oversee it as any session.";
  const named = (teams ?? []).filter((t) => typeof t === "string" && t);
  return named.length > 0 ? `Everyone on ${andList(named)} can open it.` : "Everyone on your team can open it.";
}

/** "Set from your message: /local @dev #plan." */
export function tokensSentence(tokens: MessageTokens): string | null {
  const said = [tokens.where && `/${tokens.where}`, tokens.profile && `@${tokens.profile}`, tokens.agent && `#${tokens.agent}`].filter(Boolean);
  return said.length > 0 ? `Set from your message: ${said.join(" ")}.` : null;
}

/** The line under the sentence for a full profile. */
export function fullHouseSentence(name: string, capacity: number): string {
  return `Full house: ${name} has ${capacity} of ${capacity} running. Pick another, or queue it for the next free place.`;
}

/** The line for a profile at its ceiling, until the plane's own sentence is known. */
export function ceilingSentence(name: string, maxSessions: number): string {
  return `${name} allows ${maxSessions} session${maxSessions === 1 ? "" : "s"} at once.`;
}

/** The line while this computer's daemon is not there. */
export const LOCAL_DOWN_SENTENCE = "This computer’s Troupe app isn’t running yet. Start it, and this switches on by itself.";

/**
 * The teams a refused `session.create` asks the person to choose between: the plane's
 * `invalid_params` with `reason: "choose a team"` and `teams`, sent when more than one of
 * their teams may use the profile and the create named none. Whose budget pays and who can
 * open the session follow from the answer, so the plane asks rather than guess. Null for
 * any other refusal.
 */
export function teamsToChoose(e: unknown): string[] | null {
  const data = (e as { data?: unknown } | null)?.data;
  if (!data || typeof data !== "object") return null;
  const { reason, teams } = data as { reason?: unknown; teams?: unknown };
  if (reason !== "choose a team" || !Array.isArray(teams)) return null;
  const names = teams.filter((t): t is string => typeof t === "string" && t !== "");
  return names.length > 1 ? names : null;
}

/**
 * The team a session on a profile is for, where that is a choice: the one picked on the
 * screen, else the one this client remembers for the profile, whichever is still one of
 * `candidates`; null where there is none yet and the person is asked. With one candidate
 * or none it is null as well, and the create names no team: the plane takes the only one.
 */
export function chosenTeam(candidates: readonly string[] | null | undefined, picked: string | null | undefined, remembered: string | null | undefined): string | null {
  const names = candidates ?? [];
  if (names.length < 2) return null;
  if (picked && names.includes(picked)) return picked;
  if (remembered && names.includes(remembered)) return remembered;
  return null;
}

/** The question, when more than one of the person's teams may use the profile. */
export function teamQuestion(profile: string, teams: readonly string[]): string {
  return `${andList(teams)} can ${teams.length === 2 ? "both" : "all"} use ${profile}. Choose the team it is for: its budget pays, and everyone on it can open it.`;
}
