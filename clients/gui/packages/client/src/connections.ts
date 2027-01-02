// What a person has connected for the servers that act as them, in the words both web apps
// and the terminal say it: each server, what it is, whether a value is in place and since
// when, and which of their own triggers may use it. The plane lists them
// (`me.connections.list`) and removes one (`me.connections.delete`), and says it does in
// `initialize`'s `connections`; a client offers the page only then. A value is never read
// back, by the plane or by anybody.
//
// A trigger that names a connection is said yes to by its owner: the sentence under Save is
// what they agree to, and the yes holds for that version of the trigger, its server's slot
// and its host.

import { TroupeRpcError } from "./connection.js";
import { planeCapabilities } from "./lifespan.js";
import type { PlaneAsker } from "./lifespan.js";
import { ErrorCodes } from "./types.js";
import { errorText } from "./words.js";

/** One server on one of the person's profiles, as `me.connections.list` answers it. */
export interface Connection {
  profile: string;
  server: string;
  slot: string;
  connected: boolean;
  /** `value`: something the person put in the key manager. */
  kind?: "value" | (string & {});
  updated_at?: string | null;
  summary?: string | null;
  host?: string | null;
  /** Their own triggers whose runs may use it. */
  triggers?: Array<{ team: string; name: string }>;
}

/** One server a person connects once, whichever of their profiles ask for it. */
export interface ConnectionRow {
  server: string;
  slot: string;
  connected: boolean;
  updated_at: string | null;
  summary: string | null;
  host: string | null;
  profiles: string[];
  triggers: Array<{ team: string; name: string }>;
}

/** One server a trigger names, as the plane answers it on the trigger. */
export interface TriggerConnection {
  server: string;
  host: string | null;
  /** Whether the owner's yes covers this version of the trigger and this server. */
  approved: boolean;
  by?: string | null;
  at?: string | null;
}

/** Whether a plane's `initialize` capabilities say it lists and removes connections. */
export function knowsConnections(capabilities: Record<string, unknown> | null | undefined): boolean {
  return capabilities?.["connections"] === true;
}

export function planeKnowsConnections(auth: PlaneAsker): Promise<boolean> {
  return planeCapabilities(auth).then(knowsConnections);
}

/** The rows of the list, one per server and slot, by name. */
export function connectionRows(connections: Connection[]): ConnectionRow[] {
  const rows = new Map<string, ConnectionRow>();
  for (const c of connections) {
    const key = `${c.server}\n${c.slot}`;
    const row = rows.get(key) ?? { server: c.server, slot: c.slot, connected: c.connected, updated_at: c.updated_at ?? null, summary: c.summary ?? null, host: c.host ?? null, profiles: [], triggers: [] };
    if (!row.profiles.includes(c.profile)) row.profiles.push(c.profile);
    for (const t of c.triggers ?? []) {
      if (!row.triggers.some((x) => x.team === t.team && x.name === t.name)) row.triggers.push(t);
    }
    rows.set(key, row);
  }
  return [...rows.values()].sort((a, b) => a.server.localeCompare(b.server));
}

/** A server's name as a sentence says it: `Mail`. */
export function serverTitle(server: string): string {
  return server.charAt(0).toUpperCase() + server.slice(1);
}

/** Whether it is connected, and since when. */
export function connectionState(row: Pick<ConnectionRow, "connected" | "updated_at">): string {
  if (!row.connected) return "Not connected";
  const at = row.updated_at ? new Date(row.updated_at) : null;
  if (!at || !Number.isFinite(at.getTime())) return "Connected";
  return `Connected since ${at.toLocaleDateString("en-GB", { day: "numeric", month: "short", year: "numeric", timeZone: "UTC" })}`;
}

/** Which of their triggers use it, or that none do. */
export function connectionUse(row: Pick<ConnectionRow, "triggers">): string {
  const names = row.triggers.map((t) => `${t.team}/${t.name}`);
  return names.length ? `Used by ${names.join(", ")}` : "No trigger of yours uses it";
}

/** What Remove asks once more: the triggers that will have no credential. */
export function removeConnectionConfirm(row: Pick<ConnectionRow, "server" | "triggers">): string {
  const lose = row.triggers.length
    ? ` These triggers of yours will run without it: ${row.triggers.map((t) => `${t.team}/${t.name}`).join(", ")}.`
    : "";
  return `Remove your ${serverTitle(row.server)} connection? Every version of what you gave is deleted.${lose}`;
}

/** Why a removal did not go through. */
export function connectionRefusal(e: unknown): string {
  if (e instanceof TroupeRpcError && e.code === ErrorCodes.method_not_found) return "It was not removed: this plane does not remove a connection yet.";
  return `It was not removed: ${errorText(e)}.`;
}

/** What the page says of a person's own computer, whose servers keep their values there. */
export const LOCAL_CONNECTIONS_LINE = "Servers you run on this computer keep their own values in its keychain, under Tools and skills.";

/** What the page says where nothing on a profile acts as the person. */
export const NO_CONNECTIONS = "No server on your profiles acts as you, so there is nothing to connect.";

/** What a person agrees to when they name connections on a trigger, above Save. */
export function connectionsYes(servers: Array<{ server: string; host: string | null }>): string {
  const at = servers.map((s) => (s.host ? `${serverTitle(s.server)} (${s.host})` : serverTitle(s.server)));
  const list = at.length > 1 ? `${at.slice(0, -1).join(", ")} and ${at[at.length - 1]}` : at[0];
  return `Runs of this trigger will act as you at ${list}, with nobody watching. Only you can open them.`;
}

/** A trigger's line about its connections; null where it names none. */
export function triggerConnectionsLine(connections: TriggerConnection[] | null | undefined): string | null {
  if (!connections?.length) return null;
  const names = connections.map((c) => serverTitle(c.server) + (c.approved ? "" : " (needs your yes)"));
  return `Its runs act as you at ${names.join(", ")}.`;
}

/** When the owner said yes to what it names: `You said yes on 1 Jan 2027.`; null where none is in force. */
export function connectionsSaidWords(connections: TriggerConnection[] | null | undefined): string | null {
  const said = (connections ?? []).find((c) => c.approved && c.at);
  const at = said?.at ? new Date(said.at) : null;
  if (!at || !Number.isFinite(at.getTime())) return null;
  return `You said yes on ${at.toLocaleDateString("en-GB", { day: "numeric", month: "short", year: "numeric", timeZone: "UTC" })}.`;
}

/** Whether a yes of the owner's is wanted before the next run may use all it names. */
export function needsYes(connections: TriggerConnection[] | null | undefined): boolean {
  return (connections ?? []).some((c) => !c.approved);
}
