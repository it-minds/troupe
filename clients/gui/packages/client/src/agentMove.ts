// A pod session parked because its pod would not run it as its agent (troupe #1267): its
// profile stopped offering the agent it was created as or switched to, and the plane made it
// read-only rather than fail every wake. Its owner moves it to an agent the profile offers now
// (`session.agent.set`); it is asleep again then, and the next message wakes it as that agent.
// The words both web apps say it in, and the terminal says the same.

import { TroupeRpcError } from "./connection.js";
import type { FleetRow } from "./fleet.js";
import { ErrorCodes } from "./types.js";
import { errorText } from "./words.js";

/** The reason the plane parks a session for its agent. */
export const AGENT_NOT_HERE = "agent_not_here";

/** A session parked for its agent: the agent that is gone (null where the row does not say) and its profile. */
export interface Parked {
  agent: string | null;
  profile: string | null;
  /** The plane still holds the prompt it was created with: the session never ran (troupe #1295). */
  hasPrompt: boolean;
}

/** Whether a row is a session parked for its agent, and if so which agent is gone. */
export function parkedFor(row: FleetRow | undefined): Parked | null {
  if (!row || row.state !== "read_only" || row.failed?.reason !== AGENT_NOT_HERE) return null;
  const raw = (row.raw ?? {}) as { agent?: unknown; has_prompt?: unknown };
  return { agent: typeof raw.agent === "string" ? raw.agent : null, profile: row.profile, hasPrompt: raw.has_prompt === true };
}

/** The agents a refused wake of a parked session names to move to, or null where it is not that refusal. */
export function parkedRefusal(e: unknown): { agent: string | null; agents: string[] } | null {
  if (!(e instanceof TroupeRpcError) || e.code !== ErrorCodes.forbidden || e.data?.["failed_reason"] !== AGENT_NOT_HERE) return null;
  const agents = e.data?.["agents"];
  const agent = e.data?.["agent"];
  return { agent: typeof agent === "string" ? agent : null, agents: Array.isArray(agents) ? agents.filter((a): a is string => typeof a === "string") : [] };
}

/** What the session's screen says of it, above the agents it may move to. */
export function parkedSentence(parked: Parked): string {
  const agent = parked.agent ?? "its agent";
  const profile = parked.profile ?? "its profile";
  if (parked.hasPrompt) return `This session was to run as ${agent}, which ${profile} no longer offers, so it is read-only. It still has the prompt you gave it.`;
  return `This session ran as ${agent}, which ${profile} no longer offers, so it is read-only. Everything it did is still here.`;
}

/** What the owner is asked, beside the agents to move it to. */
export function moveAsk(parked: Parked, owner: boolean): string {
  const profile = parked.profile ?? "its profile";
  return owner
    ? `Move it to an agent ${profile} offers to carry on: it wakes as that agent when you send.`
    : `Its owner can move it to an agent ${profile} offers.`;
}

/** What a move did, said once it is done. */
export function movedSentence(agent: string): string {
  return `Moved to ${agent}. It is asleep; sending wakes it as ${agent}.`;
}

/** Why the plane would not move it, in words for the screen. */
export function moveRefusal(e: unknown): string {
  const lead = "It was not moved";
  if (e instanceof TroupeRpcError && e.code === ErrorCodes.method_not_found) return `${lead}: this plane does not move a session to another agent yet.`;
  if (e instanceof TroupeRpcError && e.code === ErrorCodes.forbidden && typeof e.data?.["reason"] !== "string") return `${lead}: only the session's owner moves it.`;
  return `${lead}: ${errorText(e)}.`;
}
