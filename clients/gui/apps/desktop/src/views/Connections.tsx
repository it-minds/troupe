// Connections: every server on the person's profiles that acts as them, what it is, whether a
// value is in place and since when, and which of their triggers use it. Remove deletes every
// version of what they gave, asked once more, naming the triggers that then run without it.
// A value is never read back here or anywhere; a plane from before this offers nothing.

import { useCallback, useEffect, useState } from "react";
import type { JSX } from "react";
import {
  LOCAL_CONNECTIONS_LINE,
  NO_CONNECTIONS,
  connectionRefusal,
  connectionRows,
  connectionState,
  connectionUse,
  countWords,
  errorText,
  knowsConnections,
  planeCapabilities,
  removeConnectionConfirm,
  serverTitle,
} from "@troupe/client";
import type { AuthSession, Connection, ConnectionRow } from "@troupe/client";
import { Loading } from "./bits";

/** Asking the plane, as the person, about their own connections. */
export interface ConnectionSource {
  list: () => Promise<Connection[]>;
  remove: (slot: string) => Promise<void>;
}

export function connectionSource(auth: AuthSession): ConnectionSource {
  return {
    list: async () => (await auth.plane.listConnections(await auth.token())).connections,
    remove: async (slot) => {
      await auth.plane.removeConnection(await auth.token(), slot);
    },
  };
}

/** The source through the sign-in, and whether the plane has connections: false until it said so. */
export function useConnectionSource(auth: AuthSession | null): { source: ConnectionSource | undefined; known: boolean } {
  const [source, setSource] = useState<{ source: ConnectionSource | undefined; known: boolean }>({ source: undefined, known: false });
  useEffect(() => {
    let alive = true;
    if (!auth) {
      setSource({ source: undefined, known: false });
      return;
    }
    const mine = connectionSource(auth);
    setSource({ source: mine, known: false });
    planeCapabilities(auth).then(
      (capabilities) => alive && setSource({ source: mine, known: knowsConnections(capabilities) }),
      () => {},
    );
    return () => {
      alive = false;
    };
  }, [auth]);
  return source;
}

function Remove({ row, source, onRemoved }: { row: ConnectionRow; source: ConnectionSource; onRemoved: () => Promise<void> }): JSX.Element {
  const [asking, setAsking] = useState(false);
  const [busy, setBusy] = useState(false);
  const [refused, setRefused] = useState<string | null>(null);
  const remove = async (): Promise<void> => {
    if (busy) return;
    setBusy(true);
    setRefused(null);
    try {
      await source.remove(row.slot);
      setAsking(false);
      await onRemoved();
    } catch (e) {
      setRefused(connectionRefusal(e));
    } finally {
      setBusy(false);
    }
  };
  return (
    <>
      {asking ? (
        <p className="micro" role="group" aria-label={`Remove ${serverTitle(row.server)}?`}>
          {removeConnectionConfirm(row)}{" "}
          <button type="button" className="danger" disabled={busy} onClick={() => void remove()}>
            {busy ? "Removing…" : "Remove"}
          </button>{" "}
          <button type="button" className="link" disabled={busy} onClick={() => setAsking(false)}>
            Keep it
          </button>
        </p>
      ) : (
        <p className="micro">
          <button type="button" className="link" onClick={() => setAsking(true)}>
            Remove
          </button>
        </p>
      )}
      {refused && (
        <p className="also error" role="alert">
          {refused}
        </p>
      )}
    </>
  );
}

export function Connections({ source, known }: { source: ConnectionSource; known: boolean }): JSX.Element {
  const [rows, setRows] = useState<ConnectionRow[] | null>(null);
  const [error, setError] = useState<string | null>(null);
  const reload = useCallback(async () => {
    try {
      setRows(connectionRows(await source.list()));
      setError(null);
    } catch (e) {
      setError(errorText(e));
    }
  }, [source]);
  useEffect(() => {
    if (known) void reload();
  }, [known, reload]);
  return (
    <>
      <header className="screen-head">
        <span className="count">{known && rows ? countWords(rows.length, "server") : "Yours"}</span>
        <h1>Connections</h1>
      </header>
      <div className="listing own-triggers">
        <p className="note">The servers on your profiles that act as you. {LOCAL_CONNECTIONS_LINE}</p>
        {!known ? (
          <div className="empty">
            <h2>This plane does not list your connections yet</h2>
            <p>An administrator can update it.</p>
          </div>
        ) : error && !rows ? (
          <div className="banner error" role="alert">
            <p>Your connections could not be listed: {error}.</p>
            <button type="button" onClick={() => void reload()}>
              Try again
            </button>
          </div>
        ) : !rows ? (
          <Loading what="your connections" />
        ) : rows.length === 0 ? (
          <div className="empty">
            <h2>Nothing to connect</h2>
            <p>{NO_CONNECTIONS}</p>
          </div>
        ) : (
          <ul className="own-trigger-list">
            {rows.map((row) => (
              <li key={`${row.server}/${row.slot}`} className="own-trigger connection">
                <h2>
                  {serverTitle(row.server)} {row.host && <span className="muted micro">{row.host}</span>}
                </h2>
                {row.summary && <p className="note">{row.summary}</p>}
                <p className="note">{connectionState(row)}.</p>
                <p className="note">
                  On {row.profiles.join(", ")}. {connectionUse(row)}.
                </p>
                {row.connected && <Remove row={row} source={source} onRemoved={reload} />}
              </li>
            ))}
          </ul>
        )}
      </div>
    </>
  );
}
