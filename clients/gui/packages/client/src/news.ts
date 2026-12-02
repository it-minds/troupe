// Platform news: what an administrator tells everybody in the organisation, in a client
// they have open. The plane keeps the messages and who put each away (`me.news`,
// `me.news.dismiss`) where its `initialize` says `news`, and tells open clients of a change
// on their watch (`news.changed`). A message shows inside a window of time and nothing is
// sent when a time passes, so what the plane answered is held to the clock here: a message
// whose end has come is not shown, and `next_at` says when to ask again.

import { planeCapabilities } from "./lifespan.js";
import type { PlaneAsker } from "./lifespan.js";

/** How a message is shown: a card the person may leave open, or one answered before anything else. */
export type NewsTone = "info" | "important";

/** One message, as the person it is shown to reads it. */
export interface NewsItem {
  id: string;
  title: string;
  /** Markdown. */
  body: string;
  tone: NewsTone;
  show_from: string;
  /** When it stops showing; null for one with no end. */
  retire_at: string | null;
  /** Who wrote it, by name; null where the plane knows none. */
  by: string | null;
}

/** What `me.news` answers and `news.changed` carries. */
export interface NewsNow {
  news: NewsItem[];
  /** When the next message begins to show; null for none. */
  next_at: string | null;
}

/** Where a message stands, worked out from its two times. */
export type NewsState = "scheduled" | "showing" | "retired";

/** A message as an administrator's list has it. */
export interface NewsRow {
  id: string;
  title: string;
  body: string;
  tone: NewsTone;
  show_from: string;
  retire_at: string | null;
  state: NewsState;
  /** How many people put it away; never who. */
  dismissed: number;
  created_by: string;
  created_at: string;
  updated_by: string;
  updated_at: string;
}

/** What `admin.news.list` answers. */
export interface NewsListing {
  news: NewsRow[];
  tones: NewsTone[];
}

/** The fields of a message `admin.news.put` takes; only those sent change. */
export interface NewsFields {
  title?: string;
  body?: string;
  tone?: NewsTone;
  /** ISO 8601 with its offset; null is now. */
  show_from?: string | null;
  /** ISO 8601 with its offset; null is no end. */
  retire_at?: string | null;
}

const str = (v: unknown): string | null => (typeof v === "string" ? v : null);

/**
 * The messages in what `me.news` answered or `news.changed` carried. A row without an id
 * or a title is left out, a tone this client does not know is `info`, and anything that is
 * not an answer is no news.
 */
export function newsFrom(answer: unknown): NewsNow {
  const rows = (answer as { news?: unknown } | null)?.news;
  const news: NewsItem[] = [];
  if (Array.isArray(rows)) {
    for (const row of rows as Array<Record<string, unknown> | null>) {
      const id = str(row?.["id"]);
      const title = str(row?.["title"]);
      if (!row || !id || !title) continue;
      news.push({
        id,
        title,
        body: str(row["body"]) ?? "",
        tone: row["tone"] === "important" ? "important" : "info",
        show_from: str(row["show_from"]) ?? "",
        retire_at: str(row["retire_at"]),
        by: str(row["by"]),
      });
    }
  }
  return { news, next_at: str((answer as { next_at?: unknown } | null)?.next_at) };
}

/** The messages of `now` that still show at `at`: one whose end has come is gone. */
export function showingNews(now: NewsNow, at: number = Date.now()): NewsItem[] {
  return now.news.filter((n) => !n.retire_at || !(Date.parse(n.retire_at) <= at));
}

/**
 * When what shows next changes without the plane saying so: the earliest end among the
 * messages showing, or the next one's beginning. Null when nothing is due.
 */
export function nextNewsChange(now: NewsNow, at: number = Date.now()): number | null {
  const times = [...showingNews(now, at).map((n) => n.retire_at), now.next_at]
    .map((t) => (t ? Date.parse(t) : NaN))
    .filter((t) => Number.isFinite(t) && t > at);
  return times.length ? Math.min(...times) : null;
}

/** Where a message stands at `at`, from its two times, as the plane works it out. */
export function newsState(row: Pick<NewsRow, "show_from" | "retire_at">, at: number = Date.now()): NewsState {
  if (row.retire_at && Date.parse(row.retire_at) <= at) return "retired";
  return Date.parse(row.show_from) > at ? "scheduled" : "showing";
}

/** Whether a plane's `initialize` capabilities say it keeps news. */
export function knowsNews(capabilities: Record<string, unknown> | null | undefined): boolean {
  return capabilities?.["news"] === true;
}

/** Whether the plane keeps news, from its `initialize`, asked once a sign-in. */
export function planeKnowsNews(auth: PlaneAsker): Promise<boolean> {
  return planeCapabilities(auth).then(knowsNews);
}

/** What shows to the person now. Only where the plane's `initialize` says `news`. */
export function planeNews(auth: PlaneAsker): Promise<NewsNow> {
  return auth.rpc<unknown>("me.news").then(newsFrom);
}

/** Put one message away, on the plane; what shows after. */
export function dismissNews(auth: PlaneAsker, id: string): Promise<NewsNow> {
  return auth.rpc<unknown>("me.news.dismiss", { id }).then(newsFrom);
}
