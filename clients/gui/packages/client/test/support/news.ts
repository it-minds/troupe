// Platform news as the plane keeps it (`Troupe.Plane.News`): the messages an administrator
// wrote for everybody, each with a window, and who put each away. One store for the fake
// plane's `me.news` and the fake admin's `admin.news.*`, so a message written in the
// console's fake is the one the desktop app's is shown.

import { randomUUID } from "node:crypto";

export interface FakeNewsMessage {
  id: string;
  title: string;
  body: string;
  tone: "info" | "important";
  show_from: string;
  retire_at: string | null;
  created_by: string;
  created_at: string;
  updated_by: string;
  updated_at: string;
}

type Refused = { refused: { field: string; reason: string } };
type Missing = { missing: true };

const FIELDS = ["title", "body", "tone", "show_from", "retire_at"];
const TIME = "is a time as ISO 8601 with its offset, as 2026-12-24T08:00:00Z";

export class FakeNews {
  readonly messages: FakeNewsMessage[] = [];
  /** Who put each message away, by its id. */
  readonly dismissed = new Map<string, Set<string>>();
  /** People's names, by subject, for a message's `by`. */
  names: Record<string, string> = {};
  /** Told of every change: `everyone` for a message written, changed or retired, a subject for their dismissal. */
  onChange: (to: "everyone" | string) => void = () => undefined;

  /** Put a message there as it stands, for a test or a rig: no checks, nobody told. */
  seed(fields: Partial<FakeNewsMessage> & { title: string }): FakeNewsMessage {
    const now = new Date().toISOString();
    const message: FakeNewsMessage = {
      id: randomUUID(),
      body: "",
      tone: "info",
      show_from: now,
      retire_at: null,
      created_by: "alice@example.com",
      created_at: now,
      updated_by: "alice@example.com",
      updated_at: now,
      ...fields,
    };
    this.messages.push(message);
    return message;
  }

  state(m: FakeNewsMessage, at = Date.now()): "scheduled" | "showing" | "retired" {
    if (m.retire_at && Date.parse(m.retire_at) <= at) return "retired";
    return Date.parse(m.show_from) > at ? "scheduled" : "showing";
  }

  /** What `me.news` answers a person. */
  of(subject: string, at = Date.now()): { news: unknown[]; next_at: string | null } {
    const unread = this.messages.filter((m) => !this.dismissed.get(m.id)?.has(subject));
    const showing = unread.filter((m) => this.state(m, at) === "showing").sort((a, b) => Date.parse(a.show_from) - Date.parse(b.show_from));
    const next = unread
      .filter((m) => this.state(m, at) === "scheduled")
      .map((m) => m.show_from)
      .sort((a, b) => Date.parse(a) - Date.parse(b))[0];
    return {
      news: [...showing.filter((m) => m.tone === "important"), ...showing.filter((m) => m.tone !== "important")].map((m) => ({
        id: m.id,
        title: m.title,
        body: m.body,
        tone: m.tone,
        show_from: m.show_from,
        retire_at: m.retire_at,
        by: this.names[m.created_by] ?? null,
      })),
      next_at: next ?? null,
    };
  }

  /** `me.news.dismiss`: false for a message there is not, or one that has not begun to show. */
  dismiss(subject: string, id: unknown): boolean {
    const m = this.messages.find((x) => x.id === id);
    if (!m || this.state(m) === "scheduled") return false;
    const who = this.dismissed.get(m.id) ?? new Set<string>();
    this.dismissed.set(m.id, who);
    who.add(subject);
    this.onChange(subject);
    return true;
  }

  row(m: FakeNewsMessage): Record<string, unknown> {
    return { ...m, state: this.state(m), dismissed: this.dismissed.get(m.id)?.size ?? 0 };
  }

  /** What `admin.news.list` answers: showing, then scheduled, then retired, each newest first. */
  list(): { news: unknown[]; tones: string[] } {
    const order = { showing: 0, scheduled: 1, retired: 2 };
    const rows = [...this.messages].sort((a, b) => order[this.state(a)] - order[this.state(b)] || Date.parse(b.show_from) - Date.parse(a.show_from));
    return { news: rows.map((m) => this.row(m)), tones: ["info", "important"] };
  }

  /** `admin.news.put`: the message and what it was, or the field the plane would refuse. */
  put(subject: string, id: unknown, attrs: unknown): { message: FakeNewsMessage; before: FakeNewsMessage | null } | Refused | Missing {
    const refused = (field: string, reason: string): Refused => ({ refused: { field, reason } });
    if (typeof attrs !== "object" || attrs === null || Array.isArray(attrs)) return refused("attrs", "is an object of title, body, tone, show_from and retire_at");
    const sent = attrs as Record<string, unknown>;
    const unknown = Object.keys(sent).find((k) => !FIELDS.includes(k));
    if (unknown) return refused(unknown, "is not a field of a message");
    const before = id === undefined || id === null ? null : (this.messages.find((m) => m.id === id) ?? null);
    if (id !== undefined && id !== null && !before) return { missing: true };
    const now = new Date().toISOString();
    const next: FakeNewsMessage = before
      ? { ...before, updated_by: subject, updated_at: now }
      : { id: randomUUID(), title: "", body: "", tone: "info", show_from: now, retire_at: null, created_by: subject, created_at: now, updated_by: subject, updated_at: now };
    if ("title" in sent) {
      const title = typeof sent["title"] === "string" ? sent["title"].trim() : null;
      if (title === null) return refused("title", "is a string");
      if (title === "") return refused("title", "is not empty");
      if (title.length > 120) return refused("title", "is at most 120 characters");
      if (/[\r\n]/.test(title)) return refused("title", "is one line");
      next.title = title;
    } else if (!before) return refused("title", "is needed for a new message");
    if ("body" in sent) {
      if (typeof sent["body"] !== "string") return refused("body", "is a string of Markdown");
      if (Buffer.byteLength(sent["body"]) > 4000) return refused("body", "is at most 4000 bytes");
      next.body = sent["body"].trim();
    }
    if ("tone" in sent) {
      if (sent["tone"] !== "info" && sent["tone"] !== "important") return refused("tone", "is one of info, important");
      next.tone = sent["tone"];
    }
    for (const field of ["show_from", "retire_at"] as const) {
      if (!(field in sent)) continue;
      const value = sent[field];
      if (value === null) next[field] = field === "show_from" ? now : (null as never);
      else if (typeof value !== "string" || Number.isNaN(Date.parse(value))) return refused(field, TIME);
      else next[field] = new Date(value).toISOString() as never;
    }
    if (next.retire_at && Date.parse(next.retire_at) <= Date.parse(next.show_from)) return refused("retire_at", "is after show_from");
    if (before) this.messages[this.messages.indexOf(before)] = next;
    else this.messages.push(next);
    this.onChange("everyone");
    return { message: next, before };
  }

  /** `admin.news.retire`: the message and what it was; one already retired is left as it is. */
  retire(subject: string, id: unknown): { message: FakeNewsMessage; before: FakeNewsMessage } | Missing {
    const before = this.messages.find((m) => m.id === id);
    if (!before) return { missing: true };
    if (this.state(before) === "retired") return { message: before, before };
    const now = new Date().toISOString();
    const message = { ...before, retire_at: now, updated_by: subject, updated_at: now };
    this.messages[this.messages.indexOf(before)] = message;
    this.onChange("everyone");
    return { message, before };
  }
}

/** What the audit trail keeps of a message: never its text. */
export function newsAudited(m: FakeNewsMessage | null): Record<string, unknown> {
  return m ? { title: m.title, tone: m.tone, show_from: m.show_from, retire_at: m.retire_at, body_bytes: Buffer.byteLength(m.body) } : {};
}
