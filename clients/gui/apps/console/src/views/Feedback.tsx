// Feedback: what people sent from their app, general or about a session they were in, for
// their team's administrators and the platform's (`admin.feedback.list`, `.get`, `.mark`,
// `.raised`). New first; a row opens to the person's words, the facts their client filled
// in, the session where it is a report, and what to do with it.
//
// Raising one is the administrator's own act: the console builds a prefilled new-issue link
// on the repository below and the administrator opens it, in their own browser, signed in to
// GitHub as themselves; then pastes the issue's address back, which marks the row raised and
// tells the person. The plane sends nothing to GitHub and holds no credential for it. The
// whole text that would go is shown and edited here before the link is opened, since what
// leaves is the administrator's to cut.

import { useEffect, useRef, useState } from "react";
import type { JSX } from "react";
import { ISSUE_LINK_LIMIT, factLines, issueDraft, issueLink } from "@troupe/client";
import type { FeedbackFilters, FeedbackKind, FeedbackRow, FeedbackState } from "@troupe/client";
import { useConsole, useLoad } from "../console";
import { href } from "../route";
import { AuditNote, Empty, Field, Fields, Loaded, Preview, Region, Status, count, when } from "./bits";
import type { StatusKind } from "./bits";

/**
 * Where an issue is raised: this project's own repository, fixed when the console is built.
 * Not a setting, so no plane can point its administrators' reports somewhere else.
 */
export const ISSUE_REPOSITORY = "https://github.com/it-minds/troupe";

const STATE: Record<FeedbackState, { kind: StatusKind; glyph: string; word: string }> = {
  new: { kind: "waiting", glyph: "●", word: "new" },
  read: { kind: "dormant", glyph: "◐", word: "read" },
  raised: { kind: "running", glyph: "↗", word: "raised" },
  closed: { kind: "muted", glyph: "○", word: "closed" },
};

const KIND: Record<FeedbackKind, string> = { general: "General", session: "A session" };

/** The first line of the person's words, for the list. */
function firstLine(text: string): string {
  return text.split("\n").find((l) => l.trim() !== "")?.trim() ?? "";
}

function who(row: FeedbackRow): string {
  return row.person_name ?? row.person;
}

export function Feedback(): JSX.Element {
  const { admin } = useConsole();
  const [filters, setFilters] = useState<FeedbackFilters>({});
  const [load, reload] = useLoad(() => admin.feedback(filters), [admin, filters]);
  const pick = <K extends keyof FeedbackFilters>(key: K, value: string): void => {
    const next = { ...filters };
    if (value === "") delete next[key];
    else next[key] = value as FeedbackFilters[K];
    setFilters(next);
  };

  return (
    <div className="page feedback">
      <p className="lead">
        What people sent from their app: general feedback, or a report of a session they were in. Open one to read it, raise it as an issue you open yourself, or close it; the person
        is told when it is raised and when it is closed.
      </p>
      <Loaded load={load} what="the feedback" retry={reload}>
        {(listing) => (
          <>
            <div className="toolbar filters" role="group" aria-label="Filters">
              {listing.teams.length > 1 && (
                <Field label="Team">
                  {(p) => (
                    <select {...p} value={filters.team ?? ""} onChange={(e) => pick("team", e.target.value)}>
                      <option value="">Every team</option>
                      {listing.teams.map((t) => (
                        <option key={t} value={t}>
                          {t}
                        </option>
                      ))}
                    </select>
                  )}
                </Field>
              )}
              <Field label="Kind">
                {(p) => (
                  <select {...p} value={filters.kind ?? ""} onChange={(e) => pick("kind", e.target.value)}>
                    <option value="">Both</option>
                    {listing.kinds.map((k) => (
                      <option key={k} value={k}>
                        {KIND[k]}
                      </option>
                    ))}
                  </select>
                )}
              </Field>
              <Field label="State">
                {(p) => (
                  <select {...p} value={filters.state ?? ""} onChange={(e) => pick("state", e.target.value)}>
                    <option value="">Any</option>
                    {listing.states.map((s) => (
                      <option key={s} value={s}>
                        {STATE[s].word}
                      </option>
                    ))}
                  </select>
                )}
              </Field>
            </div>
            <Region>Feedback · {count(listing.feedback.length, "row")}</Region>
            {listing.feedback.length === 0 ? (
              <Empty title="No feedback">{Object.keys(filters).length > 0 ? "Nothing matches these filters." : "What people send from the app's Send feedback and Report this session is listed here."}</Empty>
            ) : (
              <div className="rows">
                {listing.feedback.map((row) => (
                  <a key={row.id} className="row feedback-row" href={href({ page: "feedback", path: [row.id] })} aria-label={`${KIND[row.kind]} from ${who(row)}`}>
                    <div className="what">
                      <span className="name">{firstLine(row.text)}</span>
                      <p className="feedback-facts mono">
                        {KIND[row.kind]} · {who(row)}
                        {row.team ? ` · ${row.team}` : ""} · {when(row.at)}
                      </p>
                    </div>
                    <Status kind={STATE[row.state].kind} glyph={STATE[row.state].glyph}>
                      {STATE[row.state].word}
                    </Status>
                  </a>
                ))}
              </div>
            )}
          </>
        )}
      </Loaded>
    </div>
  );
}

/** One row: the words, the facts, the session, and what to do with it. Opening a new one marks it read. */
export function FeedbackPage({ id }: { id: string }): JSX.Element {
  const { admin, notify } = useConsole();
  const [load, reload] = useLoad(() => admin.feedbackRow(id), [admin, id]);
  const [done, setDone] = useState<{ action: string; detail: Record<string, unknown> } | null>(null);
  const [acting, setActing] = useState<"raise" | "close" | null>(null);
  const opened = useRef(false);

  // Somebody has looked at it: a new row is read from here on, once, audited.
  useEffect(() => {
    if (load.state !== "ready" || opened.current || load.data.feedback.state !== "new") return;
    opened.current = true;
    void admin.markFeedback(id, "read").then(
      (answer) => {
        setDone({ action: "feedback.read", detail: answer.changes });
        reload();
      },
      () => undefined,
    );
  }, [load, admin, id, reload]);

  return (
    <div className="page feedback-one">
      <p>
        <a href={href({ page: "feedback" })}>← Feedback</a>
      </p>
      {done && <AuditNote action={done.action} subject={id} detail={done.detail} />}
      <Loaded load={load} what="this feedback" retry={reload}>
        {({ feedback: row }) => {
          const marked = async (action: string, write: () => Promise<{ changes: Record<string, unknown> }>, said: string): Promise<void> => {
            const answer = await write();
            setDone({ action, detail: answer.changes });
            notify(said);
            setActing(null);
            reload();
          };
          const facts = factLines(row.facts);
          return (
            <>
              <section className="card" aria-label="What was sent">
                <header>
                  <h2>{KIND[row.kind]}</h2>
                  <Status kind={STATE[row.state].kind} glyph={STATE[row.state].glyph}>
                    {STATE[row.state].word}
                  </Status>
                </header>
                <p className="feedback-text">{row.text}</p>
                <Fields
                  rows={[
                    ["From", who(row)],
                    ["Team", row.team ?? "none"],
                    ["Sent", when(row.at)],
                    ...(row.kind === "session" ? ([["Session", <SessionOf key="s" row={row} />]] as Array<[string, JSX.Element]>) : []),
                    ["Facts", facts.length > 0 ? facts.join(" · ") : "none sent"],
                    ...(row.issue_url
                      ? ([
                          [
                            "Issue",
                            <a key="i" href={row.issue_url} target="_blank" rel="noopener noreferrer">
                              {row.issue_url}
                            </a>,
                          ],
                        ] as Array<[string, JSX.Element]>)
                      : []),
                    ...(row.handled_by ? ([["Handled", `${row.handled_by}, ${when(row.handled_at)}`]] as Array<[string, string]>) : []),
                  ]}
                />
                {acting === null && (
                  <div className="actions start">
                    {row.state !== "closed" && (
                      <button type="button" className="primary" onClick={() => setActing("raise")}>
                        {row.state === "raised" ? "Raise again" : "Raise on GitHub"}
                      </button>
                    )}
                    {row.state !== "closed" && (
                      <button type="button" onClick={() => setActing("close")}>
                        Close
                      </button>
                    )}
                  </div>
                )}
              </section>
              {acting === "raise" && <Raise row={row} onCancel={() => setActing(null)} onRaised={(url) => marked("feedback.raised", () => admin.feedbackRaised(row.id, url), "Raised; the person is told.")} />}
              {acting === "close" && (
                <Preview
                  title={`feedback/${row.id}`}
                  lines={[{ field: "state", from: row.state, to: "closed" }]}
                  effects={[`${who(row)} is told it is closed.`, "It stays in this list, closed."]}
                  verb="Close"
                  onCancel={() => setActing(null)}
                  onConfirm={() => marked("feedback.closed", () => admin.markFeedback(row.id, "closed"), "Closed; the person is told.")}
                />
              )}
            </>
          );
        }}
      </Loaded>
    </div>
  );
}

/** The session a report names: a link to it among the sessions, or greyed where it was erased. */
function SessionOf({ row }: { row: FeedbackRow }): JSX.Element {
  if (!row.session_id) return <span>none</span>;
  const turn = typeof row.seq === "number" ? `, at turn ${row.seq}` : "";
  if (row.session_erased) {
    return (
      <span className="muted">
        <span className="mono">{row.session_id}</span> · erased{turn}
      </span>
    );
  }
  return (
    <span>
      <a className="mono" href={href({ page: "sessions", path: [row.session_id] })}>
        {row.session_id}
      </a>
      {turn}
    </span>
  );
}

/**
 * The issue as it will go: its title, its body and its labels, the whole text shown and
 * edited here; the link that opens it prefilled on GitHub, in a tab of the administrator's
 * own; Copy for a body too long for the link; and the issue's address pasted back.
 */
function Raise({ row, onCancel, onRaised }: { row: FeedbackRow; onCancel: () => void; onRaised: (url: string) => Promise<void> }): JSX.Element {
  const { openTab } = useConsole();
  const first = issueDraft(row);
  const [title, setTitle] = useState(first.title);
  const [body, setBody] = useState(first.body);
  const [labels, setLabels] = useState(first.labels.join(", "));
  const [address, setAddress] = useState("");
  const [copied, setCopied] = useState<"yes" | "no" | null>(null);
  const [error, setError] = useState<string | null>(null);
  const link = issueLink(ISSUE_REPOSITORY, { title, body, labels: labels.split(",") });

  const copy = async (): Promise<void> => {
    try {
      const clipboard = globalThis.navigator?.clipboard;
      if (!clipboard) throw new Error("no clipboard");
      await clipboard.writeText(body);
      setCopied("yes");
    } catch {
      setCopied("no");
    }
  };

  return (
    <section className="card" aria-label="Raise on GitHub">
      <header>
        <h2>Raise on GitHub</h2>
      </header>
      <p className="note">
        This is the whole text that goes, and only when you open the link yourself. Cut anything that names a person, a team or a system of yours, and keep to what reproduces the
        fault.
      </p>
      <Field label="Title" hint="One line, what went wrong.">
        {(p) => <input {...p} value={title} onChange={(e) => setTitle(e.target.value)} />}
      </Field>
      <Field label="Body" hint="Markdown. The person's words are quoted; fill in what was expected and the steps.">
        {(p) => <textarea {...p} rows={16} value={body} onChange={(e) => setBody(e.target.value)} />}
      </Field>
      <Field label="Labels" hint="Separated by commas. GitHub puts on only the ones that exist and that you may set.">
        {(p) => <input {...p} value={labels} onChange={(e) => setLabels(e.target.value)} />}
      </Field>
      <div className="actions start">
        <button type="button" className="primary" disabled={title.trim() === ""} onClick={() => openTab(link.url)}>
          Open the new issue on GitHub
        </button>
        <button type="button" onClick={() => void copy()}>
          {copied === "yes" ? "Body copied" : "Copy the body"}
        </button>
      </div>
      {!link.bodyInLink && (
        <p className="hint" role="status">
          The body is too long for a link ({count(ISSUE_LINK_LIMIT, "character")} at most, past which GitHub refuses the address), so the link carries the title and labels: copy the
          body and paste it into the issue.
        </p>
      )}
      {copied === "no" && (
        <p className="hint" role="status">
          This browser would not copy it; select the body above and copy it by hand.
        </p>
      )}
      <form
        className="edit"
        aria-label="The issue's address"
        onSubmit={(e) => {
          e.preventDefault();
          setError(null);
          onRaised(address.trim()).catch((err: unknown) => setError(err instanceof Error ? err.message : "The plane did not take that address."));
        }}
      >
        <Field label="The issue's address" hint="Once you opened it: https://github.com/<owner>/<repo>/issues/<number>. The person is told, with it." error={error}>
          {(p) => <input {...p} value={address} placeholder={`${ISSUE_REPOSITORY}/issues/`} onChange={(e) => setAddress(e.target.value)} />}
        </Field>
        <div className="actions">
          <button type="submit" disabled={address.trim() === ""}>
            Mark raised
          </button>
          <button type="button" onClick={onCancel}>
            Cancel
          </button>
        </div>
      </form>
    </section>
  );
}
