// Connections: who has connected a personal credential to which MCP server, and whose
// identity each session's calls go out as.
//
// A person-mode server is one each person connects their own credential to, in a slot of
// their own. Everybody sees theirs at the top, with when it was made and which of their
// triggers use it, and removes it there; the plane answers that to them alone. Below, for a
// platform admin, whether each person's slot is filled and since when, which triggers name it
// and nothing of what is in it. A session has one identity: whoever owns it, whoever is
// driving.

import { useState } from "react";
import type { JSX } from "react";
import { NO_CONNECTIONS, connectionRefusal, connectionRows, connectionState, connectionUse, nameOrSubject, planeKnowsConnections, removeConnectionConfirm, serverTitle } from "@troupe/client";
import type { Connections as ConnectionsAnswer, ConnectionRow } from "@troupe/client";
import { useConsole, useLoad } from "../console";
import { href } from "../route";
import { Empty, Loaded, Region, SessionState, Status, when } from "./bits";

export function Connections(): JSX.Element {
  const { role } = useConsole();
  return (
    <div className="page">
      <p className="lead">The MCP servers that act as the person who owns a session: yours, and for a platform admin who has connected and which identity each session's calls go out as.</p>
      <YourConnections />
      {role === "platform_admin" && <Everybody />}
    </div>
  );
}

/** The person's own, or a line where the plane lists none. */
function YourConnections(): JSX.Element {
  const { auth } = useConsole();
  const [load, reload] = useLoad(async () => {
    if (!(await planeKnowsConnections(auth))) return null;
    return connectionRows((await auth.withToken((plane, token) => plane.listConnections(token))).connections);
  }, [auth]);
  return (
    <section aria-label="Yours">
      <Region>Yours</Region>
      <Loaded load={load} what="your connections" retry={reload}>
        {(rows: ConnectionRow[] | null) =>
          rows === null ? (
            <Empty title="This plane does not list your connections yet">An administrator can update it.</Empty>
          ) : rows.length === 0 ? (
            <Empty title="Nothing to connect">{NO_CONNECTIONS}</Empty>
          ) : (
            <div className="scroll">
              <table>
                <thead>
                  <tr>
                    <th>Server</th>
                    <th>State</th>
                    <th>Used by</th>
                    <th />
                  </tr>
                </thead>
                <tbody>
                  {rows.map((row) => (
                    <tr key={`${row.server}/${row.slot}`}>
                      <td>
                        {serverTitle(row.server)} <span className="mono muted">{row.host}</span>
                        <br />
                        <span className="muted">On {row.profiles.join(", ")}.</span>
                      </td>
                      <td>{connectionState(row)}</td>
                      <td>{connectionUse(row)}</td>
                      <td>{row.connected && <RemoveConnection row={row} onRemoved={reload} />}</td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          )
        }
      </Loaded>
    </section>
  );
}

function RemoveConnection({ row, onRemoved }: { row: ConnectionRow; onRemoved: () => void }): JSX.Element {
  const { auth, notify } = useConsole();
  const [asking, setAsking] = useState(false);
  const [busy, setBusy] = useState(false);
  const [refused, setRefused] = useState<string | null>(null);
  const remove = async (): Promise<void> => {
    setBusy(true);
    setRefused(null);
    try {
      await auth.withToken((plane, token) => plane.removeConnection(token, row.slot));
      notify(`Your ${serverTitle(row.server)} connection is removed.`);
      onRemoved();
    } catch (e) {
      setRefused(connectionRefusal(e));
    } finally {
      setBusy(false);
    }
  };
  return asking ? (
    <span role="group" aria-label={`Remove ${serverTitle(row.server)}?`}>
      {removeConnectionConfirm(row)}{" "}
      <button type="button" className="link" disabled={busy} onClick={() => void remove()}>
        Remove
      </button>
      {" · "}
      <button type="button" className="link" disabled={busy} onClick={() => setAsking(false)}>
        Keep it
      </button>
      {refused && (
        <span className="hint" role="alert">
          {" "}
          {refused}
        </span>
      )}
    </span>
  ) : (
    <button type="button" className="link" onClick={() => setAsking(true)}>
      Remove
    </button>
  );
}

function Everybody(): JSX.Element {
  const { admin } = useConsole();
  const [load, reload] = useLoad(() => admin.connections(), [admin]);
  return (
    <>
      <Region>Everybody's</Region>
      <Loaded load={load} what="the connections" retry={reload}>
        {(answer: ConnectionsAnswer) => (
          <>
            {answer.servers.length === 0 ? (
              <Empty title="No person-mode server">No server here asks for a person's own credential: a person-mode server is one a toolkit names with credential_mode person.</Empty>
            ) : (
              answer.servers.map((s) => {
                const connected = s.people.filter((p) => p.connected).length;
                return (
                  <section key={`${s.name}/${s.slot}`} aria-label={s.name}>
                    <Region>
                      {s.name} · slot {s.slot ?? "—"}
                    </Region>
                    <p className="note">
                      On {s.profiles.join(", ")}. {connected} of {s.people.length} {s.people.length === 1 ? "person has" : "people have"} connected.
                      {s.triggers && (s.triggers.count === 0 ? " No team trigger names it." : ` ${s.triggers.count === 1 ? "Trigger" : "Triggers"} naming it: ${s.triggers.names.join(", ")}.`)}
                    </p>
                    {s.people.length === 0 ? (
                      <Empty title="Nobody may use it yet">No team granted these profiles has anybody in it.</Empty>
                    ) : (
                      <div className="scroll">
                        <table>
                          <thead>
                            <tr>
                              <th>Person</th>
                              <th>Their credential</th>
                              <th>Since</th>
                            </tr>
                          </thead>
                          <tbody>
                            {s.people.map((p) => (
                              <tr key={p.subject}>
                                <td>
                                  {p.display_name ?? p.subject} <span className="mono muted">{p.subject}</span>
                                </td>
                                <td>
                                  {p.connected ? (
                                    <Status kind="running" glyph="●">
                                      connected
                                    </Status>
                                  ) : (
                                    <Status kind="muted" glyph="○">
                                      not connected
                                    </Status>
                                  )}
                                </td>
                                <td>{p.updated_at ? when(p.updated_at) : <span className="muted">—</span>}</td>
                              </tr>
                            ))}
                          </tbody>
                        </table>
                      </div>
                    )}
                  </section>
                );
              })
            )}
            <Region>Whose identity each session carries</Region>
            <p className="note">A session has one identity: every call to a person-mode server goes out as the session's owner, whoever is driving it.</p>
            {answer.sessions.length === 0 ? (
              <Empty title="No session carries one" />
            ) : (
              <div className="scroll">
                <table>
                  <thead>
                    <tr>
                      <th>Session</th>
                      <th>Team</th>
                      <th>Profile</th>
                      <th>Calls go out as</th>
                      <th>State</th>
                    </tr>
                  </thead>
                  <tbody>
                    {answer.sessions.map((x) => (
                      <tr key={x.id}>
                        <td className="mono">{x.id}</td>
                        <td>
                          <a href={href({ page: "teams", team: x.team, tab: "members" })}>{x.team}</a>
                        </td>
                        <td>{x.profile}</td>
                        <td title={x.owner} className={x.owner_name ? undefined : "mono"}>
                          {nameOrSubject(x.owner, x.owner_name)}
                        </td>
                        <td><SessionState state={x.state} /></td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            )}
            <p className="note">
              Nobody here can read or remove a person's credential: the plane holds none, and there is no method for either. A person disconnects their own, from
              their own client.
            </p>
          </>
        )}
      </Loaded>
    </>
  );
}
