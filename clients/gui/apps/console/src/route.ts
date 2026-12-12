// Where in the console a person is, as the address after `#`: a deep link to every screen
// and every team's tab (`#/teams/core/limits`), that a reload, a bookmark and the back
// button all keep. In the fragment rather than the path so it means the same wherever the
// bundle is mounted, and so the server is never asked for a page that only exists here.

import { useEffect, useState } from "react";

export const TEAM_TABS = ["members", "access", "admins", "limits", "shares", "github", "danger"] as const;
export type TeamTab = (typeof TEAM_TABS)[number];

export interface Route {
  /** A nav entry's id: `teams`, `clients`, `organisation`, and so on. */
  page: string;
  team?: string;
  tab?: TeamTab;
  /**
   * What within the area, for an area other than Teams: a profile (`#/profiles/dev`), a
   * channel and a version (`#/bundles/stable/2`), a team's triggers and one of them
   * (`#/triggers/core/nightly-deps`).
   */
  path?: string[];
}

export function parse(hash: string): Route | null {
  const parts = hash
    .replace(/^#\/?/, "")
    .split("/")
    .filter(Boolean)
    .map((p) => decodeURIComponent(p));
  const [page, team, tab] = parts;
  if (!page) return null;
  if (page === "teams" && team) {
    return { page, team, tab: (TEAM_TABS as readonly string[]).includes(tab ?? "") ? (tab as TeamTab) : "members" };
  }
  if (page !== "teams" && parts.length > 1) return { page, path: parts.slice(1) };
  return { page };
}

export function href(route: Route): string {
  const parts = [route.page, route.team, route.team ? (route.tab ?? "members") : undefined, ...(route.team ? [] : (route.path ?? []))].filter((p): p is string => Boolean(p));
  return `#/${parts.map((p) => encodeURIComponent(p)).join("/")}`;
}

export function go(route: Route): void {
  globalThis.location.hash = href(route);
}

/** The route the address says, or `fallback` where it says none. */
export function useRoute(fallback: Route): Route {
  const [route, setRoute] = useState<Route>(() => parse(globalThis.location?.hash ?? "") ?? fallback);
  useEffect(() => {
    const on = () => setRoute(parse(globalThis.location?.hash ?? "") ?? fallback);
    globalThis.addEventListener("hashchange", on);
    return () => globalThis.removeEventListener("hashchange", on);
  }, [fallback]);
  return route;
}

// -- the access check's address --------------------------------------------------------

/**
 * Which sessions an access check is of: everyone's, a team's, a profile's, a person's (by
 * subject) or a pasted list of ids; which of their states; as of each one's last turn or
 * now; and the server, `built_in` for the harness's own tools.
 */
export interface AccessQuery {
  by: "everyone" | "team" | "profile" | "owner" | "ids";
  /** The team, profile or subject; the ids joined by a comma; empty for everyone. */
  value: string;
  state: "active_asleep" | "all";
  asOf: "last_turn" | "now";
  server: string;
}

export const ACCESS_DEFAULT: AccessQuery = { by: "everyone", value: "", state: "active_asleep", asOf: "last_turn", server: "built_in" };

/**
 * The check's address, as pairs within the area (`#/access/team/core/server/jira/as_of/now`),
 * so a copied link asks the same question: only what differs from the default is written.
 */
export function accessHref(query: AccessQuery): string {
  const path: string[] = [];
  if (query.by !== "everyone" && query.value) path.push(query.by, query.value);
  if (query.state !== ACCESS_DEFAULT.state) path.push("state", query.state);
  if (query.asOf !== ACCESS_DEFAULT.asOf) path.push("as_of", query.asOf);
  if (query.server !== ACCESS_DEFAULT.server) path.push("server", query.server);
  return href({ page: "access", path });
}

/** The question an address asks, the default for a pair it leaves out or misspells. */
export function parseAccess(path: string[]): AccessQuery {
  const query: AccessQuery = { ...ACCESS_DEFAULT };
  for (let i = 0; i + 1 < path.length; i += 2) {
    const [key, value] = [path[i]!, path[i + 1]!];
    if (key === "team" || key === "profile" || key === "owner" || key === "ids") {
      query.by = key;
      query.value = value;
    } else if (key === "state" && (value === "active_asleep" || value === "all")) query.state = value;
    else if (key === "as_of" && (value === "last_turn" || value === "now")) query.asOf = value;
    else if (key === "server" && value) query.server = value;
  }
  return query;
}
