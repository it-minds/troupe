// Small pieces every screen shares.
//
// Two rules from DESIGN.md are enforced here rather than repeated everywhere: a status
// is always a glyph *and* a word, never colour on its own; and the reserved colour
// belongs to one state — work that has stopped and is waiting for a person — so
// `waiting` is the only status that ever returns it. Which hue that is depends on the
// theme; that it means exactly one thing does not.

import { useEffect, useRef, useState } from "react";
import type { JSX, ReactNode } from "react";
import { createPortal } from "react-dom";
import { ONLY_YOU_MARK, ago, firstLine, hasUnseen, moneyWords, onlyYou, sessionStateWords, syncWords, unseenSummary } from "@troupe/client";
import type { FleetRow, LineKind, SessionKind, SyncState } from "@troupe/client";
import { Eye } from "./brand";

/**
 * The states a session can be in, as the design names them. `idle` is the one without a
 * colour of its own: doing nothing is the absence of a state, drawn in the chrome's grey,
 * so that `queued` — accepted, not started — can keep the comp's amber for a held message.
 */
export type Status = "running" | "waiting" | "queued" | "idle" | "allowed" | "denied" | "dormant" | "readonly" | "error" | "offline" | "private";

// A session's own states are the library's words, which the console says too.
const WORDS: Record<Status, string> = {
  running: sessionStateWords("working"),
  waiting: sessionStateWords("waiting"),
  queued: "Queued",
  idle: sessionStateWords("idle"),
  allowed: "Allowed",
  denied: "Denied",
  dormant: sessionStateWords("dormant"),
  readonly: sessionStateWords("read_only"),
  error: sessionStateWords("failed"),
  offline: "Offline",
  private: "Private",
};

export function Pill({ status, children, title }: { status: Status; children?: string | undefined; title?: string | undefined }): JSX.Element {
  return (
    <span className={`pill ${status}`} title={title}>
      <Eye status={status} />
      {children ?? WORDS[status]}
    </span>
  );
}

/**
 * What a row's state is, in the design's words rather than the protocol's.
 *
 * An approval or a question waiting on somebody outranks everything else — that is the
 * one state the whole colour scheme is built around, and it holds from the first second:
 * a session whose only open question is the workspace's trust question, asked before
 * the agent has done anything, is waiting on a person like any other — and a session
 * that stopped on an error outranks the fact that it is technically idle, or asleep: one
 * whose root kept crashing stopped on its failed turn (Decision 727), and a plane says so
 * of a turn the harness stopped as well (Decision 750). What is left is idle or stopped,
 * which is not a state so much as the absence of one.
 */
export function statusOf(row: Pick<FleetRow, "state" | "status" | "pendingApprovals" | "pendingQuestions" | "doneReason" | "failed">): Status {
  if (row.pendingApprovals > 0 || row.pendingQuestions > 0 || row.status === "waiting") return "waiting";
  if (row.state === "read_only") return "readonly";
  if (row.doneReason === "budget_exhausted" || row.doneReason === "llm_error" || row.status === "interrupted" || row.failed) return "error";
  if (row.status && ["thinking", "acting", "compacting"].includes(row.status)) return "running";
  if (row.state === "dormant") return "dormant";
  return "idle";
}

export function RowStatus({ row }: { row: FleetRow }): JSX.Element | null {
  // Nothing runs and nothing will: its sync pill says what it is waiting for.
  if (row.state === "erasure_pending") return null;
  const status = statusOf(row);
  const detail = row.doneReason ?? row.status ?? row.state;
  return <Pill status={status} title={failedTitle(row) ?? `${row.state}${row.status ? ` · ${row.status}` : ""}`}>{status === "idle" ? sessionStateWords(detail) : undefined}</Pill>;
}

/** Each way the harness ends a turn as a failure, in words (Decisions 727 and 750). */
const FAILED: Record<string, string> = {
  agent_failed: "The agent kept crashing and the session stopped",
  tool_failures: "A tool kept failing and the harness stopped the turn",
  // Parked because its pod would not run it as its agent (troupe #1267).
  agent_not_here: "Its agent is not on its profile any more, so it is read-only until its owner moves it to another",
};

/** What a row whose last turn failed says on hover: why, and what the agent raised where the source says. */
export function failedTitle(row: Pick<FleetRow, "failed">): string | undefined {
  if (!row.failed) return undefined;
  const why = FAILED[row.failed.reason] ?? `The turn failed (${row.failed.reason.replace(/_/g, " ")})`;
  return `${why}${row.failed.detail ? `: ${row.failed.detail}` : ""}`;
}

/**
 * Where a session runs. Private is a status colour; this computer has a colour of its
 * own (`--local-*`, amber in Afterglow); the platform is plain.
 *
 * No glyph on the plain two: an eye means a state, and where a session runs is not one.
 */
export function Where({ kind, row }: { kind: SessionKind; row?: Pick<FleetRow, "kind" | "visibility" | "yourRole"> }): JSX.Element {
  // A pod session of the person's own the team cannot open is not the team's: "only you"
  // in the place of "Team", which would say everyone on it can open it.
  if (row && onlyYou(row))
    return (
      <span className="pill team" title={`Runs on the platform. ${ONLY_YOU_MARK.detail}`}>
        {ONLY_YOU_MARK.label}
      </span>
    );
  if (kind === "private") return <Pill status="private">Private</Pill>;
  // Somebody else's private session they invited this person into, read here from the
  // plane's sealed copy with this person's own keys (troupe #765).
  if (kind === "invited")
    return (
      <Pill status="private" title="Somebody's private session shared with you, read on this computer from its sealed copy">
        Shared with you
      </Pill>
    );
  // A laptop's session offered to the plane, steered from here: plain, as
  // the platform's is, since the plane is what it is reached through.
  if (kind === "remote")
    return (
      <span className="pill" title="Runs on a laptop, steered from here through the plane">
        Remote
      </span>
    );
  return (
    <span className={`pill ${kind}`} title={kind === "team" ? "Runs on the platform" : "Runs on this computer"}>
      {kind === "team" ? "Team" : "This computer"}
    </span>
  );
}

/**
 * What happened while nobody was reading the session (issue #119), as a marker: how many
 * things, and the sentence behind them. The list's rows and the launcher's carry it. It
 * goes when the session is opened, which is what clears it at the daemon; a listing never
 * does.
 */
export function Unread({ row }: { row: FleetRow }): JSX.Element | null {
  const summary = unseenSummary(row);
  if (!summary || !hasUnseen(row.unseen)) return null;
  const n = row.unseen.turns + row.unseen.approvals + row.unseen.questions;
  return (
    <span className="pill new" title={`While you were away: ${summary}`} aria-label={`While you were away: ${summary}`}>
      {n} new
    </span>
  );
}

/**
 * How a private session's sealing stands here (troupe Decision 785), in the words
 * `@troupe/client` keeps, which the terminal client says too.
 *
 * Only private sessions have one, because only they are stored anywhere but the machine
 * that ran them. `elsewhere` is the one a person acts on: another device sealed it last,
 * nothing is merged, and the row names that device and offers Claim beside it.
 */
export function Sync({ state, device }: { state: SyncState | null; device?: string | null | undefined }): JSX.Element | null {
  if (!state) return null;
  const { label, detail } = syncWords(state, device);
  return (
    <Pill status={SYNC_STATUS[state]} title={detail}>
      {label}
    </Pill>
  );
}

const SYNC_STATUS: Record<SyncState, Status> = {
  current: "allowed",
  behind: "queued",
  paused: "offline",
  elsewhere: "readonly",
  local_only: "offline",
  erasure_pending: "denied",
};

/** Micros as money. Nothing reported is "—", which is not the same as free. */
export function Cost({ micros }: { micros: number | null | undefined }): JSX.Element {
  // Nothing reported is not the same as nothing spent, so the two read differently.
  if (micros === null || micros === undefined) return <span className="when" title="No cost has been reported">—</span>;
  if (micros === 0) return <span className="when">{moneyWords(0)}</span>;
  return (
    <span className="when" title={`${micros} micros`}>
      {moneyWords(micros)}
    </span>
  );
}

export function When({ iso }: { iso: string | null }): JSX.Element {
  const [, tick] = useState(0);
  useEffect(() => {
    const t = setInterval(() => tick((n) => n + 1), 30_000);
    return () => clearInterval(t);
  }, []);
  if (!iso) return <span className="when">never</span>;
  return (
    <time className="when" dateTime={iso} title={new Date(iso).toLocaleString()}>
      {ago(Date.parse(iso))}
    </time>
  );
}

/**
 * A person's colour, by a stable hash of their subject. Amber is not in the set — it
 * belongs to approvals — and it is never the only signal: a name and initials go with
 * it everywhere.
 */
export function personColour(subject: string | undefined, self: string | undefined): string {
  if (!subject || subject === self) return "var(--p-self)";
  let h = 0;
  for (let i = 0; i < subject.length; i++) h = (h * 31 + subject.charCodeAt(i)) >>> 0;
  return `var(--p${(h % 6) + 1})`;
}

/** Two letters for a person's ring, from their name, or their subject's local part where there is none. */
export { initials } from "@troupe/client";

/**
 * Loading says what is coming and in what order. No fake percentage. A status line from
 * docs/design/lines.json goes in front, as frames.md section 7 has every loading state say
 * one, taken for what is loading so the same wait opens the same way; the facts follow it.
 * A wait of its own kind (the first run's) names its list and the seed it is taken for.
 */
export function Loading({ what, line = "loading", seed = what }: { what: string; line?: LineKind; seed?: string }): JSX.Element {
  return (
    <p className="note" aria-busy="true">
      <span className="flourish">{firstLine(line, seed)}</span> — {what}
    </p>
  );
}

/**
 * Why a screen of the person's own things on the plane has nothing to read them through:
 * the app is not signed in to a plane, and this computer's daemon is as its status says.
 * `null` while the daemon is still being looked for, or is between two dials, which is a
 * wait rather than an absence.
 */
export function unreachedWords(daemon: { status: "unsupported" | "searching" | "absent" | "connected" | "error"; error: string | null }, what: string): string | null {
  switch (daemon.status) {
    case "absent":
      return `You are not signed in here, and this computer's daemon is not running, so ${what} cannot be read. Sign in, or start the daemon on This computer.`;
    case "error":
      return `You are not signed in here, and this computer's daemon did not answer${daemon.error ? ` (${daemon.error})` : ""}, so ${what} cannot be read. Sign in, or find the daemon again on This computer.`;
    case "unsupported":
      return `You are not signed in here, and a browser cannot find this computer's daemon by itself, so ${what} cannot be read. Sign in, or connect the daemon on Setup.`;
    default:
      return null;
  }
}

/** A plain data table. Scrolls on its own so the page never does, sideways. */
export function Table({ head, children }: { head: string[]; children: ReactNode }): JSX.Element {
  return (
    <div className="table-scroll">
      <table className="table">
        <thead>
          <tr>
            {head.map((h) => (
              <th key={h} scope="col">
                {h}
              </th>
            ))}
          </tr>
        </thead>
        <tbody>{children}</tbody>
      </table>
    </div>
  );
}

/**
 * A form a person opened on purpose, drawn on the hard shadow over the screen rather than
 * inside the row that holds its button, so the row keeps its height while it is open.
 * Escape and a click on the scrim close it; it opens on its first field, or on whatever
 * inside it asked for the focus, and gives the focus back to what had it when it closes.
 */
export function Dialog({
  label,
  onClose,
  role = "dialog",
  className,
  scrimClassName,
  children,
}: {
  label: string;
  onClose: () => void;
  role?: "dialog" | "alertdialog";
  className?: string | undefined;
  /** Where on the screen it stands, where not in the middle. */
  scrimClassName?: string | undefined;
  children: ReactNode;
}): JSX.Element {
  const box = useRef<HTMLDivElement>(null);

  useEffect(() => {
    const before = document.activeElement instanceof HTMLElement ? document.activeElement : null;
    const el = box.current;
    if (el && !el.contains(document.activeElement)) {
      const first =
        el.querySelector<HTMLElement>("input:not([disabled]), select:not([disabled]), textarea:not([disabled])") ??
        el.querySelector<HTMLElement>("button:not([disabled]), [href], [tabindex]:not([tabindex='-1'])");
      (first ?? el).focus();
    }
    return () => {
      if (before && before.isConnected) before.focus();
    };
  }, []);

  // Drawn at the document's end, so nothing of the row it opened from (its wrapping, its
  // type, its overflow) reaches it.
  return createPortal(
    <div
      className={scrimClassName ? `scrim ${scrimClassName}` : "scrim"}
      onClick={onClose}
      onKeyDown={(e) => {
        if (e.key !== "Escape") return;
        e.stopPropagation();
        onClose();
      }}
    >
      <div
        ref={box}
        className={className ? `dialog ${className}` : "dialog"}
        role={role}
        aria-modal="true"
        aria-label={label}
        tabIndex={-1}
        onClick={(e) => e.stopPropagation()}
      >
        {children}
      </div>
    </div>,
    document.body,
  );
}

/**
 * An irreversible action, gated on typing the thing's own identifier.
 *
 * Not a checkbox and not a second button. The identifier is what the person has to
 * produce, so the action cannot be completed by muscle memory on the wrong row.
 */
export function Confirm({
  what,
  identifier,
  consequence,
  busy,
  onCancel,
  onConfirm,
}: {
  what: string;
  identifier: string;
  consequence: string;
  busy: boolean;
  onCancel: () => void;
  onConfirm: () => void;
}): JSX.Element {
  const [typed, setTyped] = useState("");

  return (
    <div className="scrim" onClick={onCancel}>
      <div className="dialog" role="dialog" aria-modal="true" aria-label={what} onClick={(e) => e.stopPropagation()}>
        <h1>{what}</h1>
        <p className="copy">{consequence}</p>
        <label>
          Type <code className="mono">{identifier}</code> to confirm
          <input value={typed} onChange={(e) => setTyped(e.target.value)} autoFocus spellCheck={false} />
        </label>
        <div className="actions">
          <button onClick={onCancel}>Cancel</button>
          <button className="primary danger" disabled={busy || typed !== identifier} onClick={onConfirm}>
            {busy ? "Working…" : what}
          </button>
        </div>
      </div>
    </div>
  );
}

/**
 * The archive item's words, one for each way, in a session's ⋯ and in a row's: the same
 * act from both, so the same name and the same line under it.
 */
export function archiveItem(archived: boolean): { title: string; line: string } {
  return archived
    ? { title: "Unarchive session", line: "Put it back in the session list" }
    : { title: "Archive session", line: "Hide it from the session list, for everyone who sees it" };
}

/** A read that failed, said once and in the same place on every screen. */
export function Failed({ error }: { error: string | null }): JSX.Element | null {
  if (!error) return null;
  return (
    <div className="banner error">
      <p>{error}</p>
    </div>
  );
}
