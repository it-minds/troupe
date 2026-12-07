// Sessions, as metadata: who owns each, where it runs, what state it is in, what it holds,
// whether somebody pinned it, the branch and draft pull request it left on GitHub, and
// whether a running one's last turn read an older version of its memory than the one in force.
// Never what it said: no administrative method returns
// that, so there is nothing here that could show it. Every session for a platform admin,
// their teams' for a team admin, as `admin.sessions.list` answers each.
//
// Filtered by state, profile and agent at the plane, searched here over what came back, and paged.
// Each row says the agent it runs as, and one parked because its pod would not run it as that
// agent (troupe #1267) says the agent is gone and is moved to another from its row; narrowed
// to a profile and an agent, the page moves every session there at once, as a rename needs.
// A session is erased behind `admin.session.erase.preview`: what goes, that its key goes
// with it, and the forks that survive because each has its own; then typed by its id.
//
// Beside every session, Mine: the signed-in person's own and the laptops' sessions offered
// to them, which is the whole of a member's Sessions.

import { useState } from "react";
import type { JSX } from "react";
import { AGENT_NOT_HERE, activationErrorOf, askedAnswer, askedLine, bytes, movedSentence, notWokenWords, lifespanMark, lifespanOf, nameOrSubject, repositoriesOf, repositoryName, sensitiveMark, sensitiveOf } from "@troupe/client";
import type { AdminSessionRow, AgentMoved, SessionErasePreview, SessionErased, SessionGitHub, SessionRepository } from "@troupe/client";
import { describeError, recorded, useConsole, useLoad } from "../console";
import { href } from "../route";
import { AuditNote, Empty, Field, Loaded, Preview, Status, count, sessionState, when } from "./bits";
import { MySessions } from "./Yours";

const PAGE = 25;

/**
 * An administrator's two tabs: every session their role may see, and Mine, their own and
 * those offered to them. A member's Sessions is Mine alone, so it has none.
 */
function SessionTabs({ mine }: { mine: boolean }): JSX.Element | null {
  const { role } = useConsole();
  if (role === "member") return null;
  return (
    <nav className="tabs" aria-label="Whose sessions">
      <a href={href({ page: "sessions" })} aria-current={mine ? undefined : "page"}>
        Every session
      </a>
      <a href={href({ page: "sessions", path: ["mine"] })} aria-current={mine ? "page" : undefined}>
        Mine
      </a>
    </nav>
  );
}

/** Sessions' Mine: what is the signed-in person's own, steered from here as themselves. */
export function SessionsMine(): JSX.Element {
  const { me, plane } = useConsole();
  return (
    <div className="page">
      <SessionTabs mine />
      <p className="lead">
        Yours on {plane.name}, {me.display_name ?? me.subject}: the sessions offered to you from laptops and those you were invited into, to follow and steer from here, your
        sessions on the plane, and the triggers you turned on from them.
      </p>
      <MySessions />
    </div>
  );
}

/** What the plane answers at most, newest activity first, when asked for no fewer. */
const PLANE_LIMIT = 200;

/** `query` is what the search starts with: a run's page links to its session by id. */
export function Sessions({ query: initial = "" }: { query?: string } = {}): JSX.Element {
  const { admin, me, notify } = useConsole();
  const [state, setState] = useState("");
  const [profile, setProfile] = useState("");
  const [agent, setAgent] = useState("");
  const [moved, setMoved] = useState<AgentMoved | null>(null);
  const [movingOne, setMovingOne] = useState<AdminSessionRow | null>(null);
  const [query, setQuery] = useState(initial);
  const [page, setPage] = useState(0);
  const [erasing, setErasing] = useState<AdminSessionRow | null>(null);
  const [done, setDone] = useState<{ id: string; answer: SessionErased; detail: Record<string, unknown> | null } | null>(null);
  const [load, reload] = useLoad(() => admin.sessions({ ...(state ? { state } : {}), ...(profile ? { profile } : {}), ...(agent ? { agent } : {}) }), [admin, state, profile, agent]);
  // The agents the rows came back running as, for the filter, with the one chosen.
  const agents = [...new Set([...(load.state === "ready" ? load.data.flatMap((s) => (s.agent ? [s.agent] : [])) : []), ...(agent ? [agent] : [])])].sort();
  const [profiles] = useLoad(() => admin.profiles().catch(() => []), [admin]);

  const q = query.trim().toLowerCase();
  const narrow = (f: () => void) => {
    f();
    setPage(0);
  };

  return (
    <div className="page">
      <SessionTabs mine={false} />
      <p className="lead">
        Who owns each session, where it runs, what state it is in and what it holds. Metadata only: no administrative role can read what a session
        said.
      </p>
      {done && (
        <>
          <AuditNote action="session.erase" subject={done.id} detail={done.detail} />
          {done.answer.state === "erasure_pending" && (
            <p className="note">Its key was not destroyed, so the erasure is pending: erase it again to try again.</p>
          )}
        </>
      )}
      <div className="toolbar">
        <input aria-label="Search sessions" placeholder="search an id, an owner, a profile…" value={query} onChange={(e) => narrow(() => setQuery(e.target.value))} />
        <Field label="State">
          {(p) => (
            <select {...p} value={state} onChange={(e) => narrow(() => setState(e.target.value))}>
              <option value="">any</option>
              <option value="active">active</option>
              <option value="dormant">asleep</option>
              <option value="read_only">read-only</option>
            </select>
          )}
        </Field>
        <Field label="Profile">
          {(p) => (
            <select {...p} value={profile} onChange={(e) => narrow(() => setProfile(e.target.value))}>
              <option value="">any</option>
              {(profiles.state === "ready" ? profiles.data : []).map((o) => (
                <option key={o.name} value={o.name}>
                  {o.name}
                </option>
              ))}
              {profile && profiles.state === "ready" && !profiles.data.some((o) => o.name === profile) && <option value={profile}>{profile}</option>}
            </select>
          )}
        </Field>
        <Field label="Agent">
          {(p) => (
            <select {...p} value={agent} onChange={(e) => narrow(() => setAgent(e.target.value))}>
              <option value="">any</option>
              {agents.map((a) => (
                <option key={a} value={a}>
                  {a}
                </option>
              ))}
            </select>
          )}
        </Field>
      </div>
      {moved && (
        <p className="note" role="status">
          {movedWords(moved)} Each moved session is its own <code>session.agent.set</code> row in the audit.
        </p>
      )}
      {movingOne && movingOne.profile && movingOne.agent && (
        <MoveCard
          label={`Move ${movingOne.id} to another agent`}
          lead={
            <>
              <code>{movingOne.id}</code> ran as <code>{movingOne.agent}</code>, which {movingOne.profile} no longer offers, so it is read-only. Moved to another agent{" "}
              {movingOne.profile} offers, it is asleep again and its next open wakes it as that agent.
            </>
          }
          profile={movingOne.profile}
          from={movingOne.agent}
          verb={(to) => (to ? `Move ${movingOne.id} to ${to}` : `Move ${movingOne.id}`)}
          onCancel={() => setMovingOne(null)}
          onMove={async (to) => {
            await admin.setSessionAgent(movingOne.id, to);
            notify(movedSentence(to));
            setMovingOne(null);
            reload();
          }}
        />
      )}
      {profile && agent && (
        <MoveCard
          label={`Move ${profile}'s sessions off ${agent}`}
          lead={
            <>
              Move every session on {profile} running as <code>{agent}</code> to another agent {profile} offers. Asleep or waiting, each starts as that agent next;
              read-only because <code>{agent}</code> is gone, each is asleep again and wakes as it; running, each is left as it is.
            </>
          }
          profile={profile}
          from={agent}
          verb={(to) => (to ? `Move them to ${to}` : "Move them")}
          onMove={async (to) => {
            const answer = await admin.moveSessionsAgent(profile, agent, to);
            setMoved(answer);
            notify(movedWords(answer));
            reload();
          }}
        />
      )}
      {erasing !== null && (
        <Erase
          session={erasing}
          onCancel={() => setErasing(null)}
          onConfirm={async () => {
            const id = erasing.id;
            const answer = await admin.eraseSession(id);
            setDone({ id, answer, detail: await recorded(admin, me.subject, "session.erase", id) });
            notify(answer.state === "erasure_pending" ? `The erasure of ${id} is pending.` : `${id} is erased.`);
            setErasing(null);
            reload();
          }}
        />
      )}
      <Loaded load={load} what="the sessions" retry={reload}>
        {(sessions) => {
          const shown = sessions.filter((s) => !q || [s.id, s.owner, s.owner_name ?? "", s.profile ?? ""].some((v) => v.toLowerCase().includes(q)));
          if (sessions.length === 0) {
            return (
              <Empty title={state || profile || agent ? "No session matches these filters" : "No sessions yet"}>
                {state || profile || agent ? "Widen the filters above." : "A session appears here once somebody in a team you administer starts one."}
              </Empty>
            );
          }
          if (shown.length === 0) return <Empty title={<>No session matches <code>"{query.trim()}"</code></>}>Search by a session's id, its owner or its profile.</Empty>;
          const pages = Math.ceil(shown.length / PAGE);
          const at = Math.min(page, pages - 1);
          const rows = shown.slice(at * PAGE, at * PAGE + PAGE);
          return (
            <>
              <div className="scroll">
                <table className="sessions">
                  <thead>
                    <tr>
                      <th>Session</th>
                      <th>Owner</th>
                      <th>Profile</th>
                      <th>State</th>
                      <th>Agent</th>
                      <th className="num">Objects</th>
                      <th className="num">Workspace</th>
                      <th>Pinned</th>
                      <th>Lasts</th>
                      <th>Sensitive</th>
                      <th>Rerun asked</th>
                      <th>On GitHub</th>
                      <th>Last active</th>
                      <th className="row-actions" aria-label="Actions" />
                    </tr>
                  </thead>
                  <tbody>
                    {rows.map((s) => (
                      <SessionRow
                        key={s.id}
                        session={s}
                        busy={erasing !== null}
                        onErase={() => setErasing(s)}
                        onMove={() => setMovingOne(s)}
                      />
                    ))}
                  </tbody>
                </table>
              </div>
              <div className="pager">
                <span className="meta">
                  {at * PAGE + 1}–{at * PAGE + rows.length} of {shown.length}
                </span>
                {pages > 1 && (
                  <>
                    <button type="button" disabled={at === 0} onClick={() => setPage(at - 1)}>
                      Previous
                    </button>
                    <button type="button" disabled={at >= pages - 1} onClick={() => setPage(at + 1)}>
                      Next
                    </button>
                  </>
                )}
              </div>
              {sessions.length >= PLANE_LIMIT && (
                <p className="note">The plane answers the {PLANE_LIMIT} most recently active; narrow by state or profile to reach older ones.</p>
              )}
            </>
          );
        }}
      </Loaded>
    </div>
  );
}

function SessionRow({ session: s, busy, onErase, onMove }: { session: AdminSessionRow; busy: boolean; onErase: () => void; onMove: () => void }): JSX.Element {
  const st = sessionState(s.state);
  const parked = s.state === "read_only" && s.failed_reason === AGENT_NOT_HERE;
  // Its pods could not wake it (troupe #1459): the line its page says, on hover.
  const unwoken = activationErrorOf(s);
  return (
    <tr>
      <td className="mono">{s.id}</td>
      <td title={s.owner} className={s.owner_name ? undefined : "mono"}>{nameOrSubject(s.owner, s.owner_name)}</td>
      <td>{s.profile ?? "—"}</td>
      <td>
        <Status kind={st.kind} glyph={st.glyph}>
          {st.word}
        </Status>
        {s.memory === "behind" && (
          <span className="memory-mark" title="Its last turn read an older version of its memory than the one in force; it reads the new one at its next turn.">
            {" "}
            · memory: behind
          </span>
        )}
        {s.failed_reason && <span className="muted" title={failedTitle(s.failed_reason, s.agent ?? null)}> · {failedWord(s.failed_reason)}</span>}
        {unwoken && (
          <span className="muted" title={notWokenWords({ error: unwoken, parked: s.state === "read_only" })}>
            {" "}
            · could not wake ({unwoken.class.replace(/_/g, " ")})
          </span>
        )}
      </td>
      {/* A plane from before it does not say; a row with none runs its profile's default. */}
      <td className="mono">{s.agent === undefined ? <span className="muted">—</span> : (s.agent ?? <span className="muted">its default</span>)}</td>
      <td className="num">{bytes(s.object_bytes)}</td>
      <td className="num">{bytes(s.workspace_bytes)}</td>
      <td>{s.pinned ? (s.pinned_by ? `pinned by ${s.pinned_by}` : "pinned") : <span className="muted">no</span>}</td>
      <td>{lifespanMark({ lifespan: lifespanOf(s.lifespan), erasesAt: s.erases_at ?? null }) ?? <span className="muted">normal</span>}</td>
      <td>
        <SensitiveCell row={s} />
      </td>
      <td>
        <AskedCell row={s} />
      </td>
      <td>
        <OnGitHub repositories={repositoriesOf(s)} />
      </td>
      <td>{when(s.last_active_at)}</td>
      <td className="row-actions">
        {!busy && parked && s.agent && s.profile && (
          <button type="button" onClick={onMove} title={`Move it to an agent ${s.profile} offers; narrow by profile and agent to move every session running as ${s.agent}`}>
            Move
          </button>
        )}
        {!busy && (
          <button type="button" onClick={onErase}>
            Erase
          </button>
        )}
      </td>
    </tr>
  );
}

/** What erasing one session takes, read from the plane first, then typed by its id. */
// What the session did on GitHub, per repository it holds (troupe #1207): the first, and
// every other one under "+N more", opened in place.
/** Whether a session is sensitive (troupe #1239), its title since when and by what; a dash from a plane that does not say. */
function SensitiveCell({ row }: { row: AdminSessionRow }): JSX.Element {
  if (row.sensitive === undefined) return <span className="muted">—</span>;
  const mark = sensitiveMark({ sensitive: sensitiveOf(row.sensitive) }, { nameOf: (s) => (s === row.owner ? row.owner_name : null) });
  return mark ? <span title={mark.title}>{mark.word}</span> : <span className="muted">no</span>;
}

/**
 * Whether the harness offered a session a rerun (troupe #1355): the last time, by rule or
 * asked for, and the answer; every time on hover; a dash from a plane that does not say.
 */
function AskedCell({ row }: { row: AdminSessionRow }): JSX.Element {
  if (row.proposals === undefined) return <span className="muted">—</span>;
  const line = askedLine(row.proposals);
  if (!line) return <span className="muted">no</span>;
  const title = row.proposals
    .map((p) => `${p.by === "request" ? "Asked for" : "Asked"} ${when(p.at)} about ${p.key.replace(/^artifact:/, "")}: ${askedAnswer(p.answer)}${p.answered_at ? ` (${when(p.answered_at)})` : ""}`)
    .join("\n");
  return <span title={title}>{line}</span>;
}

function OnGitHub({ repositories }: { repositories: SessionRepository[] }): JSX.Element {
  const [first, ...rest] = repositories;
  if (!first) return <span className="muted">—</span>;
  const one = (r: SessionRepository): JSX.Element => (
    <span>
      <span className="mono">{repositoryName(r)}</span> <OnRepository github={(r.github ?? null) as SessionGitHub | null} />
    </span>
  );
  if (rest.length === 0) return one(first);
  return (
    <details>
      <summary>
        {one(first)} <span className="muted">+{rest.length} more</span>
      </summary>
      {rest.map((r) => (
        <div key={repositoryName(r)}>{one(r)}</div>
      ))}
    </details>
  );
}

// What the session did on one repository, as its pod reported it: its draft pull request as
// a link, or its branch and last commit before it has opened one, and that it stopped after
// its red CI rounds and left the draft for a person.
function OnRepository({ github }: { github: SessionGitHub | null }): JSX.Element {
  if (!github?.branch) return <span className="muted">nothing pushed</span>;
  const pr = github.pull_request;
  return (
    <span>
      {pr ? (
        <a href={pr.url} target="_blank" rel="noreferrer">
          #{pr.number}
        </a>
      ) : (
        <span className="mono">{(github.commit ?? "").slice(0, 7)}</span>
      )}{" "}
      <span className="mono muted">{github.branch}</span>
      {github.stopped && <span className="muted"> · stopped after its red CI rounds</span>}
    </span>
  );
}

function Erase({ session, onCancel, onConfirm }: { session: AdminSessionRow; onCancel: () => void; onConfirm: () => Promise<void> }): JSX.Element {
  const { admin } = useConsole();
  const id = session.id;
  const [load, reload] = useLoad(() => admin.eraseSessionPreview(id), [admin, id]);
  return (
    <Loaded load={load} what={`what erasing ${id} would take`} retry={reload}>
      {(effect) => (
        <Preview
          title={`session/${id}`}
          lines={[{ field: "state", from: session.state, to: "erased" }]}
          effects={eraseWords(effect, nameOrSubject(effect.owner, effect.owner_name ?? session.owner_name))}
          verb={`Erase ${id}`}
          typeToConfirm={effect.confirm || id}
          onCancel={onCancel}
          onConfirm={onConfirm}
        />
      )}
    </Loaded>
  );
}

function eraseWords(e: SessionErasePreview, owner: string): string[] {
  return [
    `Its key is destroyed, every version of it: no backup of object storage, the database or a volume can recover what ${owner}'s session said.`,
    `Every object version under it goes: ${bytes(e.object_bytes)} of objects and ${bytes(e.workspace_bytes)} of workspace.`,
    e.survivor_count === 0
      ? "No fork of it survives, because it has none."
      : `${count(e.survivor_count, "fork survives", "forks survive")}: ${e.survivors.join(", ")}. A fork has its own key; erase each one on its own if that is what you meant.`,
    "Its owner is not told; what it spent stays in the month's total; the audit keeps the erasure, with your name on it.",
  ];
}

/**
 * Sessions moved off an agent their profile no longer offers to one it does (troupe #1267):
 * one parked session, or every session on a profile recorded as running as one agent, which a
 * renamed agent needs. `lead` says which and what happens; `verb` names the button.
 */
function MoveCard({
  label,
  lead,
  profile,
  from,
  verb,
  onMove,
  onCancel,
}: {
  label: string;
  lead: JSX.Element;
  profile: string;
  from: string;
  verb: (to: string | null) => string;
  /** Move to this agent; rejects with the plane's refusal, said here. */
  onMove: (to: string) => Promise<void>;
  onCancel?: () => void;
}): JSX.Element {
  const { admin } = useConsole();
  // The primaries the profile offers, where this administrator may read them; else a name typed.
  const [targets] = useLoad(
    () =>
      admin
        .profileAgents(profile)
        .then((a) => a.agents.filter((x) => x.mode === "primary" && x.offered && x.name !== from).map((x) => x.name))
        .catch(() => null),
    [admin, profile, from],
  );
  const [to, setTo] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const choices = targets.state === "ready" ? targets.data : null;
  const move = async (): Promise<void> => {
    setBusy(true);
    setError(null);
    try {
      await onMove(to);
      setTo("");
    } catch (e) {
      setError(describeError(e));
    } finally {
      setBusy(false);
    }
  };
  return (
    <section className="card" aria-label={label}>
      <p>{lead}</p>
      <div className="toolbar">
        <Field label="To">
          {(p) =>
            choices ? (
              <select {...p} value={to} onChange={(e) => setTo(e.target.value)}>
                <option value="">choose an agent</option>
                {choices.map((a) => (
                  <option key={a} value={a}>
                    {a}
                  </option>
                ))}
              </select>
            ) : (
              <input {...p} value={to} placeholder="an agent's name" onChange={(e) => setTo(e.target.value.trim())} />
            )
          }
        </Field>
        <button type="button" className="primary" disabled={!to || busy} onClick={() => void move()}>
          {busy ? "Moving…" : verb(to || null)}
        </button>
        {onCancel && (
          <button type="button" disabled={busy} onClick={onCancel}>
            Cancel
          </button>
        )}
      </div>
      {error && (
        <p className="field-error" role="alert">
          {error}
        </p>
      )}
    </section>
  );
}

/** What a move of a profile's sessions did, in a line. */
function movedWords(m: AgentMoved): string {
  const moved = `${count(m.moved, "session")} on ${m.profile} moved from ${m.from} to ${m.to}`;
  const running = m.running ? `; ${count(m.running, "running session was", "running sessions were")} left as ${m.from}` : "";
  const refused = m.refused.length ? `; ${count(m.refused.length, "session was", "sessions were")} not moved, their team's grant not allowing ${m.to}` : "";
  return `${moved}${running}${refused}.`;
}

/** Why a session stopped, in a word for its row. */
function failedWord(reason: string): string {
  return reason === AGENT_NOT_HERE ? "its agent is gone" : `stopped: ${reason.replace(/_/g, " ")}`;
}

function failedTitle(reason: string, agent: string | null): string {
  return reason === AGENT_NOT_HERE
    ? `${agent ?? "Its agent"} is not on its profile any more, so it is read-only. Move it to another agent to wake it again.`
    : `Its last turn stopped: ${reason.replace(/_/g, " ")}.`;
}
