// The console's map, ordered by the administrator's task rather than by where the plane
// stores things. Above the groups sit what support reaches for first: a search over the
// map, Check access, and the Overview, where the console opens. Then five groups: Look up
// (a session, a team, a person), Set up (what a session is given: profiles, toolkits,
// integrations, triggers), Run (what carries the sessions: pods, hosts, budgets,
// connections), Oversee (what the plane holds and what it did: artifacts, memory, runs,
// feedback) and Govern (who may do what, and the record of it).
//
// Oversee is the administrator's whole view, every artifact and every memory document, a
// person's own among them for a platform admin: what is a person's own is a filter on the
// page where everybody's of that kind is, Mine on Artifacts and on Sessions, their own
// memory on Memory, their clients on Client versions. It sits fourth because support starts
// from a person or a session and ends at the record, not because it matters less.
//
// Every area has a screen here, its id is its address (`#/sessions`), and a group's name
// is in no address, so a renamed group moves no link. The plane's own pages under `/admin`
// are its break-glass page and nothing else, so no area here points at them. An area a
// team admin cannot use is not shown to one: the brief hides what a role cannot do rather
// than showing it disabled. Everybody the plane knows signs in; somebody who administers
// nothing, a member, is shown the areas that hold something of their own, each
// showing them that alone.
//
// The plane holds this map too, in `Troupe.Plane.Admin.Console`, where every
// administrative method is placed on one of these areas; `test/coverage.test.ts` holds the
// two to the same areas, in the same groups and the same order.

/** A person who administers nothing is a `member`: the console is theirs too, for what is theirs. */
export type Role = "platform_admin" | "team_admin" | "member";

export interface Area {
  id: string;
  label: string;
  /** Shown to a team admin as well as a platform admin. */
  teamAdmin: boolean;
  /** Shown to a member too, for what is theirs there. */
  member?: boolean;
  /** One sentence on the entry, shown as its tooltip: what the area holds, which its name alone does not say. */
  about: string;
  /** A question asked across the whole map, drawn as a button above the groups rather than as a place in it. */
  ask?: boolean;
}

/**
 * The console's word for a `ConfigBundle`, the versioned content a profile's pods load; the
 * protocol, the resource, the audit's actions and the desktop app keep "bundle", so the
 * area's id, its route and the methods it calls do not change with the word.
 */
export const TOOLKIT_ABOUT = "A toolkit: the agents, skills and MCP servers a profile's pods load, published on a channel as versions.";

export interface Group {
  label: string;
  areas: Area[];
}

/**
 * Above the groups: a question asked across the whole map rather than a place in it, and
 * where the console opens. Check access answers which tools a set of sessions can reach,
 * against one server, as the plane composes it (`admin.access.check`); a team admin's answer
 * is their teams' sessions. The plane's map has the same slot (`Troupe.Plane.Admin.Console.top/0`).
 */
export const TOP: Area[] = [
  {
    id: "access",
    label: "Check access",
    teamAdmin: true,
    ask: true,
    about: "Which tools can these sessions reach? Pick the sessions and a server: the answer is what each session got at its last turn, with the exceptions first.",
  },
  { id: "overview", label: "Overview", teamAdmin: true, about: "What needs you, what is running, what changed, and what was spent this month." },
];

export const NAV: Group[] = [
  {
    label: "Look up",
    areas: [
      { id: "sessions", label: "Sessions", teamAdmin: true, member: true, about: "Every session you may see, one line each, with what it can reach and why." },
      { id: "teams", label: "Teams", teamAdmin: true, about: "The teams you administer: their people, groups, the profiles granted them, their limits and spend." },
      { id: "identity", label: "Identity", teamAdmin: true, about: "Who administers the platform, the groups the plane has seen, people held twice, and each team's service principals." },
    ],
  },
  {
    label: "Set up",
    areas: [
      { id: "profiles", label: "Profiles", teamAdmin: true, about: "A profile is a kind of worker: its model, its reach, who it is at MCP servers, its rules, its limits and the toolkit channel it follows." },
      { id: "bundles", label: "Toolkits", teamAdmin: true, about: TOOLKIT_ABOUT },
      { id: "integrations", label: "Integrations", teamAdmin: true, about: "The plane's GitHub App, the MCP servers more than one profile carries, and every host anything dials." },
      { id: "triggers", label: "Triggers", teamAdmin: true, about: "What starts a session with nobody watching: a schedule, a webhook or an issue, and what it runs as." },
    ],
  },
  {
    label: "Run",
    areas: [
      { id: "pods", label: "Pods", teamAdmin: false, about: "A pod is a running worker of one profile: whether it is up, which toolkit version it loaded, and what it holds." },
      { id: "hosts", label: "Provisioners and hosts", teamAdmin: false, about: "What each substrate guarantees and does not, and the machines registered to a profile." },
      { id: "budgets", label: "Budgets", teamAdmin: true, about: "Every team's spend against its ceiling, and what its artifacts hold against its quota." },
      { id: "connections", label: "Connections", teamAdmin: true, member: true, about: "The MCP servers that act as a session's owner: yours, and for a platform admin who has connected one, whether and never what." },
    ],
  },
  {
    label: "Oversee",
    areas: [
      { id: "artifacts", label: "Artifacts", teamAdmin: true, member: true, about: "The pages, documents and files people and agents published, every one for a platform admin." },
      { id: "memory", label: "Memory", teamAdmin: true, member: true, about: "Every memory document the plane holds: the organisation's, each team's, each profile's, and people's own." },
      { id: "runs", label: "Runs and review", teamAdmin: true, about: "Every run a trigger started with nobody watching, and whether somebody has read it." },
      { id: "feedback", label: "Feedback", teamAdmin: true, about: "What people sent from their app: read, raised as an issue by hand, and closed." },
    ],
  },
  {
    label: "Govern",
    areas: [
      { id: "signin", label: "Sign-in", teamAdmin: false, about: "The identity provider the plane signs in with, and the SCIM connector it takes people and groups from." },
      { id: "policy", label: "Policy and settings", teamAdmin: true, about: "Every platform setting, in its unit, with where its value came from." },
      { id: "clients", label: "Client versions", teamAdmin: true, member: true, about: "The recommended, minimum and blocked versions of each kind of client, and which versions the plane last saw." },
      { id: "organisation", label: "Organisation", teamAdmin: true, about: "The organisation's document for people's own machines: its defaults, its enforced set and its permission rules." },
      { id: "news", label: "News", teamAdmin: false, about: "What the organisation tells everybody in the app they have open." },
      { id: "audit", label: "Audit", teamAdmin: true, about: "Who changed what and when, newest first, with every field that moved." },
    ],
  },
];

export const AREAS: Area[] = [...TOP, ...NAV.flatMap((g) => g.areas)];

export function area(id: string): Area | null {
  return AREAS.find((a) => a.id === id) ?? null;
}

export function groupOf(id: string): string {
  return NAV.find((g) => g.areas.some((a) => a.id === id))?.label ?? "";
}

function shown(role: Role, a: Area): boolean {
  if (role === "platform_admin") return true;
  return role === "team_admin" ? a.teamAdmin : a.member === true;
}

/** The areas above the groups this role is shown: Check access and the Overview for an administrator, none for a member. */
export function topFor(role: Role): Area[] {
  return TOP.filter((a) => shown(role, a));
}

/** The groups and areas this role is shown: every one for a platform admin, fewer for a team admin, a member's own for a member. */
export function navFor(role: Role): Group[] {
  return NAV.map((g) => ({ label: g.label, areas: g.areas.filter((a) => shown(role, a)) })).filter((g) => g.areas.length > 0);
}

/**
 * The areas `query` names, for the search above the map: one whose name or sentence holds
 * the words, case aside; every one where the query is empty. A group with nothing left is
 * not shown. The search reads the map and nothing else: it asks the plane for nothing.
 */
export function found<T extends { areas: Area[] }>(groups: T[], query: string): T[] {
  const q = query.trim().toLowerCase();
  if (!q) return groups;
  const hit = (a: Area) => a.label.toLowerCase().includes(q) || a.about.toLowerCase().includes(q);
  return groups.map((g) => ({ ...g, areas: g.areas.filter(hit) })).filter((g) => g.areas.length > 0);
}

/** Where a role starts: an administrator at the Overview, a member at their sessions. */
export function startFor(role: Role): string {
  return role === "member" ? "sessions" : "overview";
}
