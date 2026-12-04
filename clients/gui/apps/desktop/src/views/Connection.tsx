// A connection's details: what the rail's row for a side opens. A panel beside the rail's
// foot, over the screen on the dialog's scrim, that reads as the row opened: the row's dot
// and word at its top, then the connection's facts, label then value, then the actions
// that already exist for that side as buttons at its foot. Escape, a click outside and
// Close shut it, and the focus goes back to the row.
//
// Nothing here is fetched for the panel. This computer's facts are what the daemon said at
// its `initialize` and what this window holds of the socket; the platform's are the sign-in
// (who, teams, the token's end), the version the plane gave at the `initialize` the app
// already sends it, and the list's last failed ask. The daemon does not say when it
// started, so the panel says when this window last reached it, and calls it that.

import { useEffect, useState } from "react";
import type { JSX, ReactNode } from "react";
import { ago, durationWords } from "@troupe/client";
import type { PlaneCredential } from "@troupe/client";
import { Dialog } from "./bits";
import type { DaemonState } from "./Local";
import { daemonAddress } from "./Local";
import type { SideState } from "./Rail";

/** Which side's details are open. */
export type ConnectionSide = "local" | "plane";

/** A sentence that starts in lower case, as the rows' titles do, started with a capital. */
function sentence(s: string): string {
  return s.length > 0 ? s[0]!.toUpperCase() + s.slice(1) : s;
}

/** Ticks every half minute, so a relative time does not stand still while the panel is open. */
function useTick(): void {
  const [, tick] = useState(0);
  useEffect(() => {
    const t = setInterval(() => tick((n) => n + 1), 30_000);
    return () => clearInterval(t);
  }, []);
}

/** How far off a time in the future is, to the minute: `in 14 min`, `in 1 h 5 min`; `ended` once it is past. */
export function untilWords(at: number, now: number = Date.now()): string {
  const left = at - now;
  if (left <= 0) return "ended";
  return `in ${durationWords(Math.max(60_000, Math.ceil(left / 60_000) * 60_000))}`;
}

function Fact({ label, children, wrap = false }: { label: string; children: ReactNode; wrap?: boolean }): JSX.Element {
  return (
    <>
      <dt>{label}</dt>
      <dd className={wrap ? "said" : undefined}>{children}</dd>
    </>
  );
}

function Panel({ where, side, onClose, facts, actions }: { where: string; side: SideState; onClose: () => void; facts: ReactNode; actions: ReactNode }): JSX.Element {
  return (
    <Dialog label={`${where}: details`} onClose={onClose} className="conn-panel" scrimClassName="beside-rail">
      <div className="conn-panel-head">
        <div className={`conn-side ${side.mood}`}>
          <span className="dot" aria-hidden="true" />
          <span className="where">{where}</span>
          <span className="state">{side.word}</span>
        </div>
        <button type="button" className="link" onClick={onClose}>
          Close
        </button>
      </div>
      <dl className="facts wide">{facts}</dl>
      <div className="actions">{actions}</div>
    </Dialog>
  );
}

/** This computer's daemon: its version, where it is reached, who it runs as, since when, and why it is down. */
export function LocalConnection({
  side,
  daemon,
  onOpenLocal,
  onClose,
}: {
  side: SideState;
  daemon: Pick<DaemonState, "status" | "endpoint" | "user" | "error" | "version" | "since" | "canFind" | "find" | "forget">;
  /** Open This computer, as the row did before. */
  onOpenLocal: () => void;
  onClose: () => void;
}): JSX.Element {
  useTick();
  const connected = daemon.status === "connected";
  const facts = (
    <>
      {daemon.version && <Fact label="Version">{daemon.version}</Fact>}
      {daemon.endpoint && (
        <Fact label="Reached at">
          <span className="mono">{daemonAddress(daemon.endpoint)}</span>
        </Fact>
      )}
      {connected && daemon.user && (
        <Fact label="Runs as">
          {daemon.user.name}
          {daemon.user.subject !== daemon.user.name && <span className="mono muted"> {daemon.user.subject}</span>}
        </Fact>
      )}
      {daemon.since != null && (
        <Fact label="Reached">
          <time dateTime={new Date(daemon.since).toISOString()} title={new Date(daemon.since).toLocaleString()}>
            {ago(daemon.since)}
          </time>
        </Fact>
      )}
      {!connected &&
        (daemon.error ? (
          <Fact label="Last error" wrap>
            {daemon.error}
          </Fact>
        ) : (
          <Fact label="Why" wrap>
            {sentence(side.why)}.
          </Fact>
        ))}
    </>
  );
  const actions = (
    <>
      {connected && <button onClick={daemon.forget}>Disconnect</button>}
      {!connected && daemon.canFind && (
        <button className="primary" onClick={daemon.find} disabled={daemon.status === "searching"}>
          {daemon.status === "searching" ? "Looking…" : "Find it, and start it if it is not running"}
        </button>
      )}
      <button
        onClick={() => {
          onClose();
          onOpenLocal();
        }}
      >
        Open This computer
      </button>
    </>
  );
  return <Panel where="This computer" side={side} onClose={onClose} facts={facts} actions={actions} />;
}

/** The platform: its address and version, who is signed in and in which teams, the token's end, and the last failed ask. */
export function PlaneConnection({
  side,
  planeUrl,
  version,
  me,
  listError,
  onSignIn,
  onSignOut,
  onLocalOnly,
  onClose,
}: {
  side: SideState;
  planeUrl: string | null;
  version: string | null;
  /** The sign-in's word on the person; null while not signed in. */
  me: PlaneCredential | null;
  /** The list's last failed ask of the plane, in full. */
  listError: string | null;
  /** Sign in again, where the app is not signed in; null where it is. */
  onSignIn: (() => void) | null;
  /** Sign out, where the app is signed in; null where it is not. */
  onSignOut: (() => void) | null;
  onLocalOnly: () => void;
  onClose: () => void;
}): JSX.Element {
  useTick();
  const ends = me ? me.expires_at * 1000 : null;
  const facts = (
    <>
      {planeUrl && (
        <Fact label="Address">
          <span className="mono">{planeUrl}</span>
        </Fact>
      )}
      {version && <Fact label="Version">{version}</Fact>}
      {me && (
        <Fact label="Signed in as">
          {me.display_name ?? me.subject}
          {me.display_name && me.display_name !== me.subject && <span className="mono muted"> {me.subject}</span>}
        </Fact>
      )}
      {me && <Fact label="Teams">{me.teams.join(", ") || "no team"}</Fact>}
      {ends !== null && Number.isFinite(ends) && (
        <Fact label="Token ends">
          <time dateTime={new Date(ends).toISOString()} title={new Date(ends).toLocaleString()}>
            {untilWords(ends)}
          </time>
        </Fact>
      )}
      {listError ? (
        <Fact label="Last failed ask" wrap>
          {listError}
        </Fact>
      ) : (
        side.mood !== "ok" && (
          <Fact label="Why" wrap>
            {sentence(side.why)}.
          </Fact>
        )
      )}
    </>
  );
  const act = (f: () => void) => () => {
    onClose();
    f();
  };
  const actions = (
    <>
      {onSignIn && (
        <button className="primary" onClick={act(onSignIn)}>
          Sign in
        </button>
      )}
      {onSignOut && <button onClick={act(onSignOut)}>Sign out</button>}
      <button onClick={act(onLocalOnly)}>Turn on Local only</button>
    </>
  );
  return <Panel where="Platform" side={side} onClose={onClose} facts={facts} actions={actions} />;
}
