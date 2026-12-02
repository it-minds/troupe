// Platform news: what the organisation tells everybody, in the client they have open.
//
// A platform admin writes a message with a time it shows from and, where it has one, a
// time it is retired at; the plane works its state out from the two (`admin.news.list`,
// `admin.news.put`, `admin.news.retire`). Everybody with Troupe open is shown a message
// while it shows, one at a time, and puts it away for themselves: the list says how many
// did, never who. It is written here on every plane, a gitops one too: a message is not
// configuration, and no repository holds it.
//
// The form asks its times in the administrator's own zone, as a clock on the wall says
// them, and sends them with their offset; the list says them in UTC, as the audit does.

import { useState } from "react";
import type { JSX } from "react";
import type { NewsFields, NewsRow, NewsState, NewsTone } from "@troupe/client";
import { useConsole, useLoad } from "../console";
import { AuditNote, Empty, Field, Loaded, Preview, Region, Status, changed, count, when } from "./bits";
import type { StatusKind } from "./bits";

const STATE: Record<NewsState, { kind: StatusKind; glyph: string; word: string }> = {
  showing: { kind: "running", glyph: "●", word: "showing" },
  scheduled: { kind: "dormant", glyph: "◷", word: "scheduled" },
  retired: { kind: "muted", glyph: "○", word: "retired" },
};

const TONE: Record<NewsTone, { label: string; says: string }> = {
  info: { label: "A card", says: "A card at the corner of the app, which a person may leave open while they work." },
  important: { label: "Important", says: "Over the app, so it is answered before anything else. For what nobody may miss." },
};

interface Draft {
  /** The message being changed; null for a new one. */
  id: string | null;
  title: string;
  body: string;
  tone: NewsTone;
  /** As a `datetime-local` field holds a time; blank is now. */
  showFrom: string;
  /** Blank is until somebody retires it. */
  retireAt: string;
}

/** A time as a `datetime-local` field holds it: the administrator's own zone, to the minute. */
function toField(iso: string | null): string {
  if (!iso) return "";
  const at = new Date(iso);
  if (Number.isNaN(at.getTime())) return "";
  const local = new Date(at.getTime() - at.getTimezoneOffset() * 60_000);
  return local.toISOString().slice(0, 16);
}

/** A field's time as the plane takes it: with its offset, as UTC. Null for a blank one. */
function fromField(value: string): string | null {
  if (value.trim() === "") return null;
  const at = new Date(value);
  return Number.isNaN(at.getTime()) ? null : at.toISOString();
}

const blank: Draft = { id: null, title: "", body: "", tone: "info", showFrom: "", retireAt: "" };

/** The fields a draft changes against the message it edits, as `admin.news.put` takes them; every one for a new message. */
function fieldsOf(draft: Draft, before: NewsRow | null): NewsFields {
  const fields: NewsFields = {};
  const title = draft.title.trim();
  const body = draft.body.trim();
  if (!before || title !== before.title) fields.title = title;
  if (!before || body !== before.body) fields.body = body;
  if (!before || draft.tone !== before.tone) fields.tone = draft.tone;
  // A new message's blank start is now, which is the plane's to say; an edit left as it was sends nothing.
  if (before ? draft.showFrom !== toField(before.show_from) : draft.showFrom !== "") fields.show_from = fromField(draft.showFrom);
  if (before ? draft.retireAt !== toField(before.retire_at) : draft.retireAt !== "") fields.retire_at = fromField(draft.retireAt);
  return fields;
}

/** What publishing does, in words, for the preview. */
function effectsOf(draft: Draft, fields: NewsFields, before: NewsRow | null): string[] {
  const from = draft.showFrom === "" ? null : fromField(draft.showFrom);
  const later = from !== null && Date.parse(from) > Date.now();
  const effects: string[] = [];
  if (later) effects.push(`Nobody is shown it before ${when(from)}.`);
  else effects.push(before ? "Everybody it shows to sees the change at once, in the app they have open." : "Everybody with Troupe open is shown it at once, and everybody else when they next open it.");
  effects.push(draft.tone === "important" ? "It is shown over the app, to be answered before anything else." : "It is a card at the corner of the app, which a person may leave open.");
  effects.push(draft.retireAt === "" ? "It shows until somebody retires it here." : `It stops showing at ${when(fromField(draft.retireAt))}.`);
  if (before && Object.keys(fields).length > 0) effects.push("People who already put it away are not shown it again.");
  return effects;
}

/** A change to make and show as recorded: the audit's action, the write, and what to say of it. */
type Write = (action: string, write: () => Promise<{ news: NewsRow; changes: Record<string, unknown> }>, said: string) => Promise<void>;

function Editor({ before, onDone, onCancel }: { before: NewsRow | null; onDone: Write; onCancel: () => void }): JSX.Element {
  const { admin } = useConsole();
  const [draft, setDraft] = useState<Draft>(() =>
    before ? { id: before.id, title: before.title, body: before.body, tone: before.tone, showFrom: toField(before.show_from), retireAt: toField(before.retire_at) } : blank,
  );
  const [previewing, setPreviewing] = useState(false);
  const fields = fieldsOf(draft, before);
  const title = draft.title.trim();
  const titleError = title.length > 120 ? "At most 120 characters." : null;
  const bodyError = new TextEncoder().encode(draft.body).length > 4000 ? "At most 4000 bytes." : null;
  const from = fromField(draft.showFrom) ?? (before ? before.show_from : new Date().toISOString());
  const retire = fromField(draft.retireAt);
  const retireError = retire !== null && Date.parse(retire) <= Date.parse(from) ? "After the time it shows from." : null;
  const lines = changed(
    before ? { title: before.title, body: before.body, tone: before.tone, show_from: when(before.show_from), retire_at: before.retire_at ? when(before.retire_at) : null } : {},
    {
      ...("title" in fields ? { title } : {}),
      ...("body" in fields ? { body: draft.body.trim() } : {}),
      ...("tone" in fields ? { tone: draft.tone } : {}),
      ...("show_from" in fields || !before ? { show_from: draft.showFrom === "" ? "now" : when(fromField(draft.showFrom)) } : {}),
      ...("retire_at" in fields ? { retire_at: retire ? when(retire) : null } : {}),
    },
  );
  const ready = title !== "" && !titleError && !bodyError && !retireError && Object.keys(fields).length > 0;

  if (previewing) {
    return (
      <Preview
        title={`news/${title}`}
        lines={lines}
        effects={effectsOf(draft, fields, before)}
        verb={before ? "Apply" : "Publish"}
        cancel="Back to editing"
        onCancel={() => setPreviewing(false)}
        onConfirm={() => onDone("news.put", () => admin.putNews(fields, before?.id), before ? `“${title}” is changed.` : `“${title}” is published.`)}
      />
    );
  }

  return (
    <form
      className="edit news-form"
      aria-label={before ? `Change ${before.title}` : "Write a message"}
      onSubmit={(e) => {
        e.preventDefault();
        if (ready) setPreviewing(true);
      }}
    >
      <Field label="Title" hint="One line: what a person reads first." error={titleError}>
        {(p) => <input {...p} value={draft.title} maxLength={160} onChange={(e) => setDraft({ ...draft, title: e.target.value })} />}
      </Field>
      <Field label="Message" hint="Markdown: paragraphs, lists, bold, links. The app draws it and loads nothing from it." error={bodyError}>
        {(p) => <textarea {...p} rows={6} value={draft.body} onChange={(e) => setDraft({ ...draft, body: e.target.value })} />}
      </Field>
      <Field label="How it is shown" hint={TONE[draft.tone].says}>
        {(p) => (
          <select {...p} value={draft.tone} onChange={(e) => setDraft({ ...draft, tone: e.target.value as NewsTone })}>
            {(Object.keys(TONE) as NewsTone[]).map((tone) => (
              <option key={tone} value={tone}>
                {TONE[tone].label}
              </option>
            ))}
          </select>
        )}
      </Field>
      <div className="news-window">
        <Field label="Show from" hint="In your own time zone. Blank is now.">
          {(p) => <input {...p} type="datetime-local" value={draft.showFrom} onChange={(e) => setDraft({ ...draft, showFrom: e.target.value })} />}
        </Field>
        <Field label="Retire at" hint="Blank is until somebody retires it here." error={retireError}>
          {(p) => <input {...p} type="datetime-local" value={draft.retireAt} onChange={(e) => setDraft({ ...draft, retireAt: e.target.value })} />}
        </Field>
      </div>
      <div className="actions">
        <button type="submit" className="primary" disabled={!ready}>
          Preview
        </button>
        <button type="button" onClick={onCancel}>
          Cancel
        </button>
      </div>
    </form>
  );
}

export function News(): JSX.Element {
  const { admin, notify } = useConsole();
  const [load, reload] = useLoad(() => admin.news(), [admin]);
  // The audit names a message by its id, which a new one has only once it is written.
  const [done, setDone] = useState<{ action: string; subject: string; detail: Record<string, unknown> } | null>(null);
  // What is being written: a new message, one being changed, or nothing.
  const [editing, setEditing] = useState<"new" | string | null>(null);
  const [retiring, setRetiring] = useState<string | null>(null);

  return (
    <div className="page news">
      {done && <AuditNote action={done.action} subject={done.subject} detail={done.detail} />}
      <p className="lead">
        What the organisation tells everybody. A message appears in the app people have open, one at a time, from the time you set until it is retired; each person puts it away for
        themselves, and it stays away on their other machines.
      </p>
      <Loaded load={load} what="the news" retry={reload}>
        {(listing) => {
          const row = (id: string): NewsRow | null => listing.news.find((n) => n.id === id) ?? null;
          const written: Write = async (action, write, said) => {
            const answer = await write();
            setDone({ action, subject: answer.news.id, detail: answer.changes });
            notify(said);
            setEditing(null);
            setRetiring(null);
            reload();
          };
          return (
            <>
              {editing === null && (
                <div className="actions start">
                  <button type="button" className="primary" onClick={() => setEditing("new")}>
                    Write a message
                  </button>
                </div>
              )}
              {editing === "new" && (
                <section className="card" aria-label="A new message">
                  <header>
                    <h2>A new message</h2>
                  </header>
                  <Editor before={null} onDone={written} onCancel={() => setEditing(null)} />
                </section>
              )}
              <Region>Messages · {count(listing.news.length, "message")}</Region>
              {listing.news.length === 0 ? (
                <Empty title="No news yet">Write a message and everybody with Troupe open reads it there.</Empty>
              ) : (
                <div className="rows">
                  {listing.news.map((n) => (
                    <div key={n.id} className="row news-row" aria-label={n.title}>
                      <div className="what">
                        <span className="name">{n.title}</span>
                        {n.body && <p className="news-text">{n.body}</p>}
                        <p className="news-facts mono">
                          {n.tone === "important" ? "important · " : ""}from {when(n.show_from)} · {n.retire_at ? `${n.state === "retired" ? "retired" : "until"} ${when(n.retire_at)}` : "no end"} ·{" "}
                          {count(n.dismissed, "person", "people")} put it away · by {n.created_by}
                        </p>
                      </div>
                      <Status kind={STATE[n.state].kind} glyph={STATE[n.state].glyph}>
                        {STATE[n.state].word}
                      </Status>
                      {editing === null && retiring === null && (
                        <div className="row-actions">
                          <button type="button" onClick={() => setEditing(n.id)}>
                            Change
                          </button>
                          {n.state !== "retired" && (
                            <button type="button" onClick={() => setRetiring(n.id)}>
                              Retire
                            </button>
                          )}
                        </div>
                      )}
                      {editing === n.id && (
                        <div className="wide">
                          <Editor before={row(n.id)} onDone={written} onCancel={() => setEditing(null)} />
                        </div>
                      )}
                      {retiring === n.id && (
                        <div className="wide">
                          <Preview
                            title={`news/${n.title}`}
                            lines={[{ field: "state", from: n.state, to: "retired" }]}
                            effects={[
                              n.state === "scheduled" ? "It is never shown." : "It leaves the app of everybody who has it open, now.",
                              "It stays in this list. Change it with a later end, or none, to show it again.",
                            ]}
                            verb="Retire"
                            onCancel={() => setRetiring(null)}
                            onConfirm={() => written("news.retire", () => admin.retireNews(n.id), `“${n.title}” is retired.`)}
                          />
                        </div>
                      )}
                    </div>
                  ))}
                </div>
              )}
            </>
          );
        }}
      </Loaded>
    </div>
  );
}
