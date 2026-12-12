// Check access (troupe #1567): which tools can these sessions reach? One page, above the
// map's groups, for the question an administrator is asked and could answer nowhere: pick
// the sessions (everyone's, a team's, a profile's, a person's, or a pasted list of ids), a
// state and a reading (each session's last turn, or now, if they woke), then a server, and
// read what the plane composes for them (`admin.access.check`): one sentence, the
// exceptions first, and the sessions × tools grid with a verdict a cell.
//
// Nothing here is composed by the console. The plane judges each tool as the pod's gate
// does and says so in its own words; the page draws them. A session answered as of now
// where its last turn was asked is marked, with the plane's reason, and never shown as
// its last turn. The export is the answer verbatim (JSON) or the grid with the toolkit
// version and hash per row and what was read as header lines (CSV); the link is the
// address, which carries the filter and the server.
//
// A session on the platform reads no file of its owner's, so no person's own rules narrow
// what is shown; the plane's sixth layer says so in words on the session's own sheet.

import { useState } from "react";
import type { JSX, ReactNode } from "react";
import { nameOrSubject } from "@troupe/client";
import type { AccessCheck as Answer, AccessCheckFilter, BundleChannel } from "@troupe/client";

type AccessCheckRow = Answer["sessions"][number];
type AccessException = Answer["exceptions"][number];
import { useConsole, useLoad } from "../console";
import { accessHref, href, parseAccess } from "../route";
import type { AccessQuery } from "../route";
import { VerdictChip } from "./access";
import { Empty, Field, Loaded, Region, Status, count } from "./bits";

/** The word for the harness's own tools where a server's name goes, as the plane spells it. */
const BUILT_IN = "built_in";

/** The server's name as the page says it. */
export function serverWords(server: string): string {
  return server === BUILT_IN ? "built-in tools" : server;
}

/** The ids a person pasted, one per line or separated by commas, each once. */
export function idsOf(text: string): string[] {
  return [...new Set(text.split(/[\s,]+/).filter(Boolean))];
}

/** The plane's filter for the question asked. */
export function filterOf(query: AccessQuery): AccessCheckFilter {
  const filter: AccessCheckFilter = { state: query.state };
  if (query.by === "team" && query.value) filter.team = query.value;
  if (query.by === "profile" && query.value) filter.profile = query.value;
  if (query.by === "owner" && query.value) filter.owner = query.value;
  if (query.by === "ids" && query.value) filter.session_ids = idsOf(query.value);
  return filter;
}

/**
 * The servers to pick from: the harness's own, then every MCP server the toolkits of the
 * chosen sessions' profiles carry, by their channels' current versions; every channel's
 * until an answer names the profiles. The server asked for stays, so a copied link whose
 * server no toolkit carries any more still shows what it asked.
 */
export function serversOffered(channels: BundleChannel[], profiles: Array<{ name: string; channel: string | null }> | null, asked: string): string[] {
  const names = new Set(profiles?.map((p) => p.name));
  const followed = new Set(profiles?.flatMap((p) => (p.channel ? [p.channel] : [])));
  const mine = profiles === null ? channels : channels.filter((c) => followed.has(c.channel) || c.followers.some((f) => names.has(f)));
  const servers = [...new Set(mine.flatMap((c) => c.current?.summary?.mcp_servers ?? []))].sort();
  return [BUILT_IN, ...servers, ...(asked !== BUILT_IN && !servers.includes(asked) ? [asked] : [])];
}

const KIND_WORDS: Record<AccessException["kind"], { word: string; tone: string }> = {
  behind: { word: "Behind", tone: "queued" },
  sensitive: { word: "Sensitive", tone: "denied" },
  differs: { word: "Differs", tone: "" },
};

/** The answer verbatim, as the plane gave it. */
export function evidenceJson(answer: Answer): string {
  return `${JSON.stringify(answer, null, 2)}\n`;
}

/**
 * The grid as rows, each with its toolkit version and hash, under header lines that say
 * what was read: the server, the reading, when the plane read it, and each profile with its
 * generation and its channel's current version and hash.
 */
export function evidenceCsv(answer: Answer): string {
  const read: unknown[][] = [
    ["# server", answer.server],
    ["# as_of", answer.as_of],
    ["# read_at", answer.read.at],
    ...answer.read.profiles.map((p) => ["# profile", p.name, "generation", p.generation, "updated_at", p.updated_at, "channel", p.channel, "current_version", p.current_version, "current_hash", p.current_hash]),
  ];
  const columns = ["session_id", "title", "owner", "profile", "agent", "as_of", "reason", "toolkit_version", "toolkit_hash", "toolkit_standing", "sensitive", ...answer.tools];
  const rows = answer.sessions.map((r) => [r.session_id, r.title, r.owner, r.profile, r.agent, r.as_of, r.reason, r.toolkit?.version, r.toolkit?.hash, r.toolkit?.standing, r.sensitive, ...r.verdicts]);
  return `${[...read, columns, ...rows].map((line) => line.map(cell).join(",")).join("\n")}\n`;
}

/** One CSV cell: quoted where it holds a comma, a quote or a line break; nothing for null. */
function cell(value: unknown): string {
  if (value === null || value === undefined) return "";
  const text = typeof value === "object" ? JSON.stringify(value) : String(value);
  return /[",\n\r]/.test(text) ? `"${text.replace(/"/g, '""')}"` : text;
}

/** The export's file name: what was checked and when the plane read it. */
export function evidenceName(answer: Answer, extension: "json" | "csv"): string {
  return `access-check-${answer.server}-${answer.read.at.slice(0, 16).replace(/[-:T]/g, "")}.${extension}`;
}

/** Hand the browser a file to save. */
function download(name: string, type: string, text: string): void {
  const url = URL.createObjectURL(new Blob([text], { type }));
  const a = document.createElement("a");
  a.href = url;
  a.download = name;
  document.body.appendChild(a);
  a.click();
  a.remove();
  setTimeout(() => URL.revokeObjectURL(url), 0);
}

export function AccessCheck({ path }: { path: string[] }): JSX.Element {
  const { admin, role } = useConsole();
  const asked = parseAccess(path);
  // The address is the question: the same words for the same question, whatever order a link wrote them in.
  const key = accessHref(asked);
  // The form and the narrowing belong to the address they were made under: a new address (a
  // link followed, the back button) asks its own question, so the form says it and nothing is
  // narrowed yet. Reset while rendering, not in an effect after it: an effect that lands after a
  // person's first pick would put the address's question back over the pick.
  const [state, setState] = useState<{ key: string; form: AccessQuery; only: string[] | null }>({ key, form: asked, only: null });
  if (state.key !== key) setState({ key, form: asked, only: null });
  const { form, only } = state.key === key ? state : { form: asked, only: null };
  const setForm = (next: (f: AccessQuery) => AccessQuery) => setState((now) => ({ ...now, form: next(now.form) }));
  const setOnly = (ids: string[] | null) => setState((now) => ({ ...now, only: ids }));
  // The answer carries the question it answers, so a render between a new address and its read
  // starting never draws the old answer as the new question's.
  const [load, reload] = useLoad(() => admin.accessCheck({ filter: filterOf(asked), server: asked.server, as_of: asked.asOf }).then((answer) => ({ key, answer })), [admin, key]);
  const [channels] = useLoad(() => admin.bundleChannels().catch(() => [] as BundleChannel[]), [admin]);
  const [teams] = useLoad(() => admin.teams().then((ts) => ts.map((t) => t.name).sort()), [admin]);
  const [profiles] = useLoad(() => admin.profiles().then((ps) => ps.map((p) => p.name).sort()), [admin]);

  const answered = load.state === "ready" && load.data.key === key ? load.data.answer : null;
  const read = answered ? answered.read.profiles : null;
  // Whole: every read is in, so the pickers offer their lists, the server tabs are every server, and the answer is this question's.
  const busy = answered === null || [channels, teams, profiles].some((l) => l.state === "loading");
  const servers = serversOffered(channels.state === "ready" ? channels.data : [], asked.by === "profile" ? [{ name: asked.value, channel: null }] : read, asked.server);
  const ask = (query: AccessQuery) => {
    globalThis.location.hash = accessHref(query);
  };
  const set = <K extends keyof AccessQuery>(field: K, value: AccessQuery[K]) => setForm((f) => ({ ...f, [field]: value }));
  // A list still loading offers nothing to pick: the select is disabled until the names are
  // here, so a choice is never made from an empty list and the value never silently stays empty.
  const options = (names: string[] | null, chosen: string) =>
    names === null ? (
      <option value="">loading…</option>
    ) : (
      <>
        <option value="">choose…</option>
        {names.map((n) => (
          <option key={n} value={n}>
            {n}
          </option>
        ))}
        {chosen && !names.includes(chosen) && <option value={chosen}>{chosen}</option>}
      </>
    );
  // The question is whole when the picker it needs has its value, from a list that has loaded.
  const listLoading = (form.by === "team" && teams.state !== "ready") || (form.by === "profile" && profiles.state !== "ready");
  const whole = !listLoading && (form.by === "everyone" || form.value.trim() !== "");

  return (
    <div className="page access-check" aria-busy={busy} data-question={key}>
      <p className="lead">
        Pick the sessions and a server. The answer is what each session got at its last turn, layer by layer, with the exceptions first; asked as of now,
        it is what each would get if it woke. Nothing of what a session said is read.
      </p>
      <form
        className="toolbar filters"
        aria-label="Which sessions"
        onSubmit={(e) => {
          e.preventDefault();
          if (!whole) return;
          ask({ ...form, value: form.by === "everyone" ? "" : form.by === "ids" ? idsOf(form.value).join(",") : form.value.trim() });
        }}
      >
        <Field label="Sessions of">
          {(p) => (
            <select
              {...p}
              value={form.by}
              onChange={(e) => {
                set("by", e.target.value as AccessQuery["by"]);
                set("value", "");
              }}
            >
              <option value="everyone">everyone</option>
              <option value="team">a team</option>
              <option value="profile">a profile</option>
              <option value="owner">a person</option>
              <option value="ids">a list of session ids</option>
            </select>
          )}
        </Field>
        {form.by === "team" && (
          <Field label="Team">
            {(p) => (
              <select {...p} value={form.value} disabled={teams.state !== "ready"} onChange={(e) => set("value", e.target.value)}>
                {options(teams.state === "ready" ? teams.data : null, form.value)}
              </select>
            )}
          </Field>
        )}
        {form.by === "profile" && (
          <Field label="Profile">
            {(p) => (
              <select {...p} value={form.value} disabled={profiles.state !== "ready"} onChange={(e) => set("value", e.target.value)}>
                {options(profiles.state === "ready" ? profiles.data : null, form.value)}
              </select>
            )}
          </Field>
        )}
        {form.by === "owner" && (
          <Field label="Person" hint="Their subject, as Sessions lists the owner.">
            {(p) => <input {...p} value={form.value} onChange={(e) => set("value", e.target.value)} autoComplete="off" spellCheck={false} />}
          </Field>
        )}
        {form.by === "ids" && (
          <Field label="Session ids" hint="Pasted: one a line, or separated by commas.">
            {(p) => <textarea {...p} rows={2} value={form.value} onChange={(e) => set("value", e.target.value)} spellCheck={false} />}
          </Field>
        )}
        <Field label="State">
          {(p) => (
            <select {...p} value={form.state} onChange={(e) => set("state", e.target.value as AccessQuery["state"])}>
              <option value="active_asleep">active and asleep</option>
              <option value="all">all, read-only too</option>
            </select>
          )}
        </Field>
        <Field label="As of">
          {(p) => (
            <select {...p} value={form.asOf} onChange={(e) => set("asOf", e.target.value as AccessQuery["asOf"])}>
              <option value="last_turn">each session's last turn</option>
              <option value="now">now, if they woke</option>
            </select>
          )}
        </Field>
        <div className="actions">
          <button type="submit" className="primary" disabled={!whole}>
            Check
          </button>
        </div>
      </form>
      <div className="server-tabs" role="tablist" aria-label="Server">
        <span className="meta">Server</span>
        {servers.map((s) => (
          <button key={s} type="button" role="tab" className="chip" aria-selected={s === asked.server} onClick={() => ask({ ...asked, server: s })}>
            {serverWords(s)}
          </button>
        ))}
      </div>
      <Loaded load={answered ? { state: "ready", data: answered } : load.state === "error" ? load : { state: "loading" }} what="the access check" retry={reload} slow>
        {(answer) => <Result answer={answer} asked={asked} only={only} setOnly={setOnly} platformAdmin={role === "platform_admin"} />}
      </Loaded>
    </div>
  );
}

function Result({ answer, asked, only, setOnly, platformAdmin }: { answer: Answer; asked: AccessQuery; only: string[] | null; setOnly: (ids: string[] | null) => void; platformAdmin: boolean }): JSX.Element {
  const { notify } = useConsole();
  const [copied, setCopied] = useState<"yes" | "no" | null>(null);
  const shown = only ? answer.sessions.filter((r) => only.includes(r.session_id)) : answer.sessions;
  // Answered as of now where the last turn was asked: the plane says why for each.
  const asNow = asked.asOf === "last_turn" ? answer.sessions.filter((r) => r.as_of === "now") : [];
  const reasons = [...new Set(asNow.map((r) => r.reason).filter((r): r is string => Boolean(r)))];
  const sheet = (id: string) => href({ page: "sessions", path: [id] });
  const copy = async (): Promise<void> => {
    try {
      const clipboard = globalThis.navigator?.clipboard;
      if (!clipboard) throw new Error("no clipboard");
      await clipboard.writeText(globalThis.location.href);
      setCopied("yes");
      notify("Link copied.");
    } catch {
      setCopied("no");
    }
  };

  return (
    <>
      <section className="card answer" aria-label="The answer">
        <span className="meta">The answer{answer.as_of === "now" ? " · as of now, if they woke" : " · as of each session's last turn"}</span>
        <p className="answer-line">{answer.answer}</p>
        {!answer.tools_listed && (
          <p className="note" role="status">
            The toolkit does not list every tool of {serverWords(answer.server)} by name, so the columns are the tools a rule or an agent names outright. A test call
            from a pod lists the rest
            {platformAdmin && answer.read.profiles.length > 0 ? (
              <>
                :{" "}
                {answer.read.profiles.map((p, i) => (
                  <span key={p.name}>
                    {i > 0 ? ", " : ""}
                    <a href={href({ page: "profiles", path: [p.name] })}>Test a call on {p.name}</a>
                  </span>
                ))}
                .
              </>
            ) : (
              ", which a platform admin makes from the profile's page."
            )}
          </p>
        )}
        {asNow.length > 0 && (
          <p className="note" role="status">
            {count(asNow.length, "session")} answered as of now, not as of a last turn, and marked <em>now</em> in the Toolkit column: {reasons.join("; ")}.
          </p>
        )}
        {answer.unread.length > 0 && (
          <div className="note" role="status">
            {count(answer.unread.length, "session")} the plane could not answer for:
            <ul className="plain">
              {answer.unread.map((u) => (
                <li key={u.session_id}>
                  <code>{u.session_id}</code>: {u.reason}
                </li>
              ))}
            </ul>
          </div>
        )}
      </section>

      <Region>Exceptions · {answer.exceptions.length === 0 ? "none" : String(answer.exceptions.length)}</Region>
      {answer.exceptions.length === 0 ? (
        <p className="muted">Every session answers as its profile's plain answer does, on the current toolkit, none sensitive.</p>
      ) : (
        <ul className="plain exceptions">
          {answer.exceptions.map((e, i) => (
            <li key={`${e.kind}-${i}`}>
              <span className={`chip ${KIND_WORDS[e.kind].tone}`}>{KIND_WORDS[e.kind].word}</span>
              <span>{e.text}</span>
              {e.session_ids.length === 1 ? (
                <a href={sheet(e.session_ids[0]!)}>Open session</a>
              ) : (
                <button type="button" className="link" onClick={() => setOnly(e.session_ids)}>
                  Show the {e.session_ids.length}
                </button>
              )}
            </li>
          ))}
        </ul>
      )}

      <Region>Sessions × tools</Region>
      {only && (
        <p className="note" role="status">
          Showing {count(shown.length, "session")} of {answer.sessions.length}, those the exception names.{" "}
          <button type="button" className="link" onClick={() => setOnly(null)}>
            Show every session
          </button>
        </p>
      )}
      {answer.sessions.length === 0 ? (
        <Empty title="No session matches">Widen the filter: every state, another team, profile or person.</Empty>
      ) : (
        <div className="scroll">
          <table className="access-grid">
            <thead>
              <tr>
                <th>Session</th>
                <th>Agent</th>
                <th>Toolkit</th>
                {answer.tools.map((t) => (
                  <th key={t}>{t}</th>
                ))}
              </tr>
            </thead>
            <tbody>
              {shown.map((r) => (
                <GridRow key={r.session_id} row={r} askedLastTurn={asked.asOf === "last_turn"} to={sheet(r.session_id)} />
              ))}
            </tbody>
          </table>
        </div>
      )}
      <p className="note">
        Click a session for its trace, layer by layer. A session on the platform reads no file of its owner's, so no person's own rules narrow this: the
        toolkit, the agent and the profile's rules decide.
      </p>

      <div className="actions evidence">
        <button type="button" className="primary" onClick={() => download(evidenceName(answer, "json"), "application/json", evidenceJson(answer))}>
          Export JSON
        </button>
        <button type="button" onClick={() => download(evidenceName(answer, "csv"), "text/csv", evidenceCsv(answer))}>
          Export CSV
        </button>
        <button type="button" onClick={() => void copy()}>
          {copied === "yes" ? "Link copied" : "Copy link to this check"}
        </button>
        <span className="hint">
          The export carries each session's toolkit version and hash, each profile's generation and its channel's current version, and the time the plane read
          them; the link carries the filter and the server.
        </span>
      </div>
      {copied === "no" && (
        <p className="note" role="status">
          This browser would not copy it; the link is <code>{globalThis.location.href}</code>.
        </p>
      )}
    </>
  );
}

/** One session's row: who and what it runs as, the toolkit it was judged on, and a verdict a tool. A click opens its sheet. */
function GridRow({ row: r, askedLastTurn, to }: { row: AccessCheckRow; askedLastTurn: boolean; to: string }): JSX.Element {
  const open = () => {
    globalThis.location.hash = to;
  };
  return (
    <tr className="clickable" onClick={open}>
      <td>
        <a href={to} className="session-title">
          {r.title ?? <span className="muted">Untitled</span>}
        </a>
        <div className="meta who-line">
          <span className="who" title={r.owner}>
            {nameOrSubject(r.owner, r.owner_name)}
          </span>
          {r.sensitive && <span className="sensitive"> · sensitive</span>}
          <span className="mono"> · {r.session_id}</span>
        </div>
      </td>
      <td className="mono">{r.agent ?? <span className="muted">its default</span>}</td>
      <td>
        <ToolkitCell row={r} askedLastTurn={askedLastTurn} />
      </td>
      {r.verdicts.map((v, i) => (
        <td key={i}>
          <VerdictChip verdict={v} />
        </td>
      ))}
    </tr>
  );
}

/** The toolkit a row was judged on: its version, `behind` marked, and `now` where the last turn was asked and not given. */
function ToolkitCell({ row: r, askedLastTurn }: { row: AccessCheckRow; askedLastTurn: boolean }): JSX.Element {
  const now: ReactNode = askedLastTurn && r.as_of === "now" && (
    <span className="muted now" title={r.reason ?? undefined}>
      {" "}
      · now
    </span>
  );
  if (!r.toolkit) {
    return (
      <>
        <span className="muted">none published</span>
        {now}
      </>
    );
  }
  return (
    <>
      <span className="mono" title={r.toolkit.hash}>
        v{r.toolkit.version}
      </span>
      {r.toolkit.standing === "behind" && (
        <>
          {" "}
          <Status kind="waiting" glyph="◆">
            behind
          </Status>
        </>
      )}
      {r.toolkit.standing === "unknown" && <span className="muted"> · nothing current to compare with</span>}
      {now}
    </>
  );
}
