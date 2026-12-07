// A pod session its pods could not wake (troupe #1459): the plane keeps what failed on its
// row (`activation_error`), waits longer before each try, and parks the session read-only
// after three tries where another could not go differently. The words both web apps say it
// in, and the terminal says the same; Try again is `session.retry`.

import type { FleetRow } from "./fleet.js";
import { countWords, inWords } from "./words.js";

/** What the plane keeps on a session's row while its pods cannot wake it. */
export interface ActivationError {
  /** `restore_refused`, `decrypt_failed`, `object_missing`, `workspace_unwritable` or `other`. */
  class: string;
  /** What failed, as the pod said it. */
  message: string;
  /** Tries in a row that failed. */
  attempts: number;
  last_at: string | null;
  /** When the next try is due; null once a person asked for it now. */
  next_at: string | null;
}

/** The failure a row carries, or null for one that woke, or from a plane before it. */
export function activationErrorOf(raw: unknown): ActivationError | null {
  const e = (raw as { activation_error?: unknown } | null | undefined)?.activation_error;
  if (!e || typeof e !== "object") return null;
  const error = e as Record<string, unknown>;
  if (typeof error["message"] !== "string") return null;
  return {
    class: typeof error["class"] === "string" ? error["class"] : "other",
    message: error["message"],
    attempts: typeof error["attempts"] === "number" ? error["attempts"] : 1,
    last_at: typeof error["last_at"] === "string" ? error["last_at"] : null,
    next_at: typeof error["next_at"] === "string" ? error["next_at"] : null,
  };
}

/** A session that could not be woken, as the session's screen says it: what failed, how often, what next. */
export interface NotWoken {
  error: ActivationError;
  /** Parked read-only for it: nothing tries it again, and there is no Try again. */
  parked: boolean;
}

/** Whether a row is a session its pods could not wake. */
export function notWokenFor(row: Pick<FleetRow, "state" | "raw"> | undefined): NotWoken | null {
  if (!row) return null;
  const error = activationErrorOf(row.raw);
  return error ? { error, parked: row.state === "read_only" } : null;
}

/** The text without its trailing full stops and whitespace, by hand: a pattern on a message from the plane could be made slow. */
function withoutTrailingStops(text: string): string {
  let end = text.length;
  while (end > 0 && (text[end - 1] === "." || text[end - 1]!.trim() === "")) end--;
  return text.slice(0, end);
}

/** The line under the session's head; Try again goes after it where the session is not parked. */
export function notWokenWords(notWoken: NotWoken, now: number = Date.now()): string {
  const { error } = notWoken;
  const what = withoutTrailingStops(error.message);
  const tried = `Tried ${countWords(error.attempts, "time")}`;
  if (notWoken.parked) return `Could not wake: ${what}. ${tried}, and it is read-only now.`;
  return `Could not wake: ${what}. ${tried}, next ${error.next_at ? inWords(error.next_at, now) : "now"}.`;
}
