// One session, opened from its row while the list stays put: what the row knows of it, the
// chain it runs on, and four tabs. Summary is the row's metadata in words; Access is the
// plane's answer to "what can this session call, and why" (`admin.session.access`): one
// sentence, the sensitive note, the tools with a verdict each, and for the tool picked the
// seven layers that decided it, read as of the last turn or as of now; Activity is the
// audit's rows about the session (`admin.audit.list` by subject), its MCP calls among them
// in words; Cost is what the plane says of its spend, which today is nothing per session.
//
// Never what the session said: nothing here reaches a method that returns content. The
// plane's answer is shown in the plane's words (its `value`, `source`, `decided_by`,
// `reason`), and where it answered `now` though the last turn was asked, the sheet says so
// rather than labelling now as the turn. Export evidence hands over the answer verbatim as
// JSON and a printable page of the same table. Erase moved here from the row, behind its
// preview, in a modal.

import { useState } from "react";
import type { JSX } from "react";
import {
  AGENT_NOT_HERE,
  activationErrorOf,
  appLink,
  askedAnswer,
  askedLine,
  bytes,
  lifespanMark,
  lifespanOf,
  moneyWords,
  nameOrSubject,
  notWokenWords,
  repositoriesOf,
  repositoryName,
  sensitiveMark,
  sensitiveOf,
} from "@troupe/client";
import type { AccessLayer, AccessTool, AdminProfile, AdminSessionRow, AuditRow, SessionAccess, SessionErasePreview, SessionErased, SessionGitHub, SessionRepository } from "@troupe/client";
import { recorded, useConsole, useLoad } from "../console";
import { TOOLKIT_ABOUT } from "../nav";
import { href } from "../route";
import { ChainStrip, LayerTrace, VerdictChip, provenanceLine } from "./access";
import type { ChainStep } from "./access";
import { DetailList, Empty, Fields, Loaded, Preview, Region, SessionState, count, when } from "./bits";
import { OpenInApp } from "./OpenInApp";
import { ToolCall } from "./ToolCall";

type Tab = "summary" | "access" | "activity" | "cost";

const TABS: Array<[Tab, string]> = [
  ["summary", "Summary"],
  ["access", "Access"],
  ["activity", "Activity"],
  ["cost", "Cost"],
];

/** What an erasure made, for the list to say as the audit recorded it. */
export interface Erased {
  id: string;
  answer: SessionErased;
  detail: Record<string, unknown> | null;
}

/** A session's title before its id; `admin.sessions.list` carries none today, so a plane that adds one is shown by it and the rest by their id. */
export function titleOf(s: AdminSessionRow): string {
  const title = s["title"];
  return typeof title === "string" && title.trim() !== "" ? title : s.id;
}

export function SessionSheet({
  session: s,
  profile,
  onClose,
  onErased,
  onMove,
}: {
  session: AdminSessionRow;
  /** The row's profile as `admin.profiles.list` has it, for its channel and provisioner; null where the list lacks it. */
  profile: AdminProfile | null;
  onClose: () => void;
  onErased: (done: Erased) => void;
  /** Move it to another agent its profile offers, for one parked because its agent is gone; null where the list cannot. */
  onMove: (() => void) | null;
}): JSX.Element {
  const { admin, me, role, plane, notify } = useConsole();
  const [tab, setTab] = useState<Tab>("summary");
  const [menu, setMenu] = useState(false);
  const [erasing, setErasing] = useState(false);
  const [copied, setCopied] = useState<"yes" | "no" | null>(null);
  const title = titleOf(s);
  const platform = role === "platform_admin";
  const parked = s.state === "read_only" && s.failed_reason === AGENT_NOT_HERE;
  const mark = s.sensitive === undefined ? null : sensitiveMark({ sensitive: sensitiveOf(s.sensitive) }, { nameOf: (x) => (x === s.owner ? s.owner_name : null) });
  const copy = async (): Promise<void> => {
    try {
      await globalThis.navigator.clipboard.writeText(s.id);
      setCopied("yes");
    } catch {
      setCopied("no");
    }
  };
  return (
    <aside className="sheet" aria-label={`Session ${title}`}>
      <header className="sheet-head">
        <div className="who">
          <div className="micro">
            Session · <code>{s.id}</code>{" "}
            <button type="button" className="link" onClick={() => void copy()}>
              {copied === "yes" ? "Copied" : copied === "no" ? "Could not copy" : "Copy id"}
            </button>{" "}
            · <SessionState state={s.state} /> · {lifespanMark({ lifespan: lifespanOf(s.lifespan), erasesAt: s.erases_at ?? null }) ?? "normal"}
            {mark && (
              <>
                {" "}
                · <span title={mark.title}>{mark.word}</span>
              </>
            )}
          </div>
          <h2>{title}</h2>
          <p className="meta">
            <span title={s.owner}>{nameOrSubject(s.owner, s.owner_name)}</span>
            {typeof s["team"] === "string" && <> · team {s["team"]}</>} · last turn {when(s.last_active_at)}
          </p>
        </div>
        <div className="actions">
          <div className="sheet-menu">
            <button type="button" aria-haspopup="menu" aria-expanded={menu} onClick={() => setMenu(!menu)}>
              <span className="visually-hidden">More actions</span>
              <span aria-hidden="true">⋯</span>
            </button>
            {menu && (
              <div role="menu" aria-label="More actions">
                {onMove && parked && (
                  <button
                    type="button"
                    role="menuitem"
                    onClick={() => {
                      setMenu(false);
                      onMove();
                    }}
                  >
                    Move to another agent
                  </button>
                )}
                <button
                  type="button"
                  role="menuitem"
                  onClick={() => {
                    setMenu(false);
                    setErasing(true);
                  }}
                >
                  Erase
                </button>
                <div className="menu-link" role="menuitem">
                  <OpenInApp link={appLink({ kind: "session", id: s.id, plane: plane.url })} label="Open in the app" />
                </div>
              </div>
            )}
          </div>
          <button type="button" onClick={onClose}>
            <span className="visually-hidden">Close</span>
            <span aria-hidden="true">✕</span>
          </button>
        </div>
      </header>
      <ChainStrip steps={chainOf(s, profile, platform)} />
      <div role="tablist" className="sheet-tabs" aria-label="About this session">
        {TABS.map(([id, label]) => (
          <button key={id} type="button" role="tab" aria-selected={tab === id} onClick={() => setTab(id)}>
            {label}
          </button>
        ))}
      </div>
      <div role="tabpanel" className="sheet-body" aria-label={TABS.find(([id]) => id === tab)?.[1]}>
        {tab === "summary" && <Summary session={s} mark={mark} />}
        {tab === "access" && <Access session={s} profile={profile} platform={platform} />}
        {tab === "activity" && <Activity session={s} />}
        {tab === "cost" && <Cost session={s} />}
      </div>
      {erasing && (
        <div className="modal-scrim" role="presentation">
          <div className="modal" role="dialog" aria-modal="true" aria-label={`Erase ${s.id}`}>
            <Erase
              session={s}
              onCancel={() => setErasing(false)}
              onConfirm={async () => {
                const answer = await admin.eraseSession(s.id);
                const detail = await recorded(admin, me.subject, "session.erase", s.id);
                notify(answer.state === "erasure_pending" ? `The erasure of ${s.id} is pending.` : `${s.id} is erased.`);
                setErasing(false);
                onErased({ id: s.id, answer, detail });
              }}
            />
          </div>
        </div>
      )}
    </aside>
  );
}

// -- the chain --------------------------------------------------------------------------

/** Agent, profile, toolkit at the last turn, pod, host: what the row and the profile list say, each linked to its page where the role has one. */
export function chainOf(s: AdminSessionRow, profile: AdminProfile | null, platform: boolean): ChainStep[] {
  const channel = profile?.channel ?? "stable";
  const profileHref = s.profile ? href({ page: "profiles", path: [s.profile] }) : null;
  return [
    {
      label: "Agent",
      value: s.agent === undefined ? "—" : (s.agent ?? "its default"),
      href: profileHref,
      title: "The agent this session runs as; its profile's page lists the agents it offers.",
    },
    { label: "Profile", value: s.profile ?? "—", href: profileHref, title: "Profile: a kind of worker. Model, reach, identity, rules, limits." },
    toolkitStep(s, channel),
    {
      label: "Pod",
      value: s.pod === undefined ? "—" : s.pod ? <span className="mono">{s.pod}</span> : "no pod holds it",
      href: platform ? href({ page: "pods" }) : null,
      title: "The pod that holds it now; a session asleep is on none.",
    },
    {
      label: "Host",
      value: !profile ? "—" : profile.provisioner === "kubernetes" ? "a cluster node" : profile.provisioner === "ssh" ? `a registered host of ${profile.name}` : (profile.provisioner ?? "—"),
      href: platform && profile ? href({ page: profile.provisioner === "ssh" ? "hosts" : "pods" }) : null,
      title: "The machine the pod runs on, as the profile's provisioner places it.",
    },
  ];
}

// The toolkit the last turn ran with, from the row's per-turn record; where the row has
// none, the strip says "as of now" with why, and never calls now the turn's.
function toolkitStep(s: AdminSessionRow, channel: string): ChainStep {
  const t = s.toolkit;
  if (t === undefined) return { label: "Toolkit at last turn", value: "—", note: "the plane does not say", title: TOOLKIT_ABOUT };
  if (t === null) {
    return {
      label: "Toolkit",
      value: "as of now",
      note: "no turn on a pod recorded; its next turn loads the channel's current version",
      href: href({ page: "bundles", path: [channel] }),
      title: TOOLKIT_ABOUT,
    };
  }
  return {
    label: "Toolkit at last turn",
    value: `v${t.version}`,
    note: t.standing === "current" ? "current" : "behind the channel's current",
    href: href({ page: "bundles", path: [channel, String(t.version)] }),
    title: `${TOOLKIT_ABOUT} Hash ${t.hash}, as the turn of ${when(t.at)} named it.`,
  };
}

// -- Summary ---------------------------------------------------------------------------

function Summary({ session: s, mark }: { session: AdminSessionRow; mark: { word: string; title: string } | null }): JSX.Element {
  const unwoken = activationErrorOf(s);
  return (
    <>
      <Fields
        rows={[
          [
            "State",
            <>
              <SessionState state={s.state} />
              {s.failed_reason && <span className="muted"> · {failedWords(s.failed_reason, s.agent ?? null)}</span>}
            </>,
          ],
          ["Last active", when(s.last_active_at)],
          ["Lasts", lifespanMark({ lifespan: lifespanOf(s.lifespan), erasesAt: s.erases_at ?? null }) ?? "normal"],
          ["Sensitive", s.sensitive === undefined ? "—" : mark ? <span title={mark.title}>{mark.word}</span> : "no"],
          ["Objects", bytes(s.object_bytes)],
          ["Workspace", bytes(s.workspace_bytes)],
          ["Pinned", s.pinned ? (s.pinned_by ? `pinned by ${s.pinned_by}` : "pinned") : "no"],
          ["Visibility", s.visibility ?? "—"],
          ["Prompt held", s.has_prompt === undefined ? "—" : s.has_prompt ? "the plane holds the prompt it waited with; it is never shown" : "no"],
          ["Memory", s.memory === undefined || s.memory === null ? "—" : s.memory === "behind" ? "behind: its last turn read an older version than the one in force" : "current"],
          ["Rerun asked", <Asked row={s} />],
          ["On GitHub", <OnGitHub repositories={repositoriesOf(s)} />],
        ]}
      />
      {unwoken && (
        <p className="note" role="status">
          Could not wake: {notWokenWords({ error: unwoken, parked: s.state === "read_only" })}
        </p>
      )}
    </>
  );
}

/** Why a session stopped, in words. */
function failedWords(reason: string, agent: string | null): string {
  return reason === AGENT_NOT_HERE ? `${agent ?? "its agent"} is not on its profile any more, so it is read-only` : `stopped: ${reason.replace(/_/g, " ")}`;
}

/** Whether the harness offered a session a rerun (troupe #1355): each time, by rule or asked for, and the answer. */
function Asked({ row }: { row: AdminSessionRow }): JSX.Element {
  if (row.proposals === undefined) return <span className="muted">—</span>;
  const line = askedLine(row.proposals);
  if (!line) return <span className="muted">no</span>;
  return (
    <ul className="plain">
      {row.proposals.map((p) => (
        <li key={p.id}>
          {p.by === "request" ? "Asked for" : "Asked"} {when(p.at)} about {p.key.replace(/^artifact:/, "")}: {askedAnswer(p.answer)}
          {p.answered_at ? ` (${when(p.answered_at)})` : ""}
        </li>
      ))}
    </ul>
  );
}

/** What the session did on GitHub, per repository it holds (troupe #1207), each with its branch, last commit or draft pull request. */
export function OnGitHub({ repositories }: { repositories: SessionRepository[] }): JSX.Element {
  if (repositories.length === 0) return <span className="muted">—</span>;
  return (
    <ul className="plain">
      {repositories.map((r) => (
        <li key={repositoryName(r)}>
          <span className="mono">{repositoryName(r)}</span> <OnRepository github={(r.github ?? null) as SessionGitHub | null} />
        </li>
      ))}
    </ul>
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

// -- Access ----------------------------------------------------------------------------

const toolKey = (t: { server: string; tool: string }): string => `${t.server}.${t.tool}`;

/** The answer in one sentence: the agent, how many servers, and the verdicts' counts. */
export function accessSentence(a: SessionAccess): string {
  const agent = a.agent ?? "its default agent";
  return `As ${agent}, this session can call ${count(a.summary.servers, "MCP server")}: ${count(a.summary.allowed, "tool")} allowed, ${a.summary.ask} ask first, ${a.summary.refused} refused.`;
}

/** The sensitive state and what it changes, in a sentence; `by` and `how` as the plane wrote them. */
export function sensitiveSentence(a: SessionAccess["sensitive"]): string {
  const once = a.refused_once;
  if (a.now) {
    const since = a.since ? ` since ${when(a.since)}` : "";
    const by = a.by ? `, marked by ${a.by}` : "";
    return `Sensitive${since}${by}. ${once.length ? `Refused for it: ${once.join(", ")}.` : "No tool is refused for it."}`;
  }
  return `Not sensitive. ${once.length ? `If it turns sensitive, ${once.join(", ")} ${once.length === 1 ? "becomes" : "become"} refused.` : "No tool is refused once it turns sensitive."}`;
}

function Access({ session: s, profile, platform }: { session: AdminSessionRow; profile: AdminProfile | null; platform: boolean }): JSX.Element {
  const { admin } = useConsole();
  const [asOf, setAsOf] = useState<"last_turn" | "now">("last_turn");
  const [picked, setPicked] = useState<string | null>(null);
  const [testing, setTesting] = useState(false);
  const [load, reload] = useLoad(() => admin.sessionAccess({ session_id: s.id, as_of: asOf }), [admin, s.id, asOf]);
  const channel = profile?.channel ?? "stable";
  // A layer's source as the page it names, where the console has one.
  const sourceHref = (l: AccessLayer): string | null => {
    const toolkit = /^toolkit v(\d+)$/.exec(l.source);
    if (toolkit) return href({ page: "bundles", path: [channel, toolkit[1]!] });
    const named = /^(profile|team|agent) (\S+)$/.exec(l.source);
    if (!named) return null;
    if (named[1] === "team") return href({ page: "teams", team: named[2]! });
    return s.profile ? href({ page: "profiles", path: [named[1] === "profile" ? named[2]! : s.profile] }) : null;
  };
  return (
    <>
      <div className="as-of" role="group" aria-label="As of">
        <button type="button" aria-pressed={asOf === "last_turn"} onClick={() => setAsOf("last_turn")}>
          As of last turn
        </button>
        <button type="button" aria-pressed={asOf === "now"} onClick={() => setAsOf("now")}>
          As of now
        </button>
      </div>
      <Loaded load={load} what="what this session can call" retry={reload}>
        {(a) => {
          const tool = a.tools.find((t) => toolKey(t) === picked) ?? null;
          // The servers in the plane's order, the picked one first, for the call form.
          const servers = [...new Set([...(tool && tool.server !== "built_in" ? [tool.server] : []), ...a.servers.map((x) => x.server)])];
          return (
            <>
              {a.as_of === "now" ? (
                <p className="note" role="status">
                  {asOf === "last_turn" ? `Read as of now, not as of the last turn: ${a.reason ?? "the plane answered for now"}.` : "Read as of now: what the session would get at its next turn."}
                </p>
              ) : (
                <p className="note">Read as of the last turn{a.read.toolkit?.at ? `, ${when(a.read.toolkit.at)}` : ""}.</p>
              )}
              <div className="access-head">
                <p className="lead">{accessSentence(a)}</p>
                <div className="actions">
                  {platform && s.profile && (
                    <button type="button" aria-pressed={testing} onClick={() => setTesting(!testing)}>
                      Test a call
                    </button>
                  )}
                  <button type="button" className="primary" onClick={() => exportEvidence(a, s)}>
                    Export evidence
                  </button>
                </div>
              </div>
              <p className="note">{sensitiveSentence(a.sensitive)} No person's own rules apply on a pod: the layers below are the whole of it.</p>
              {a.servers.length > 0 && <p className="hint">{serversLine(a)}</p>}
              {a.tools.length === 0 ? (
                <Empty title="No tool to judge">The toolkit lists no tool by name and no rule names one; a call lists a server's tools.</Empty>
              ) : (
                <div className="scroll">
                <table className="tools">
                  <thead>
                    <tr>
                      <th>Tool</th>
                      <th>Verdict</th>
                      <th>Decided by</th>
                    </tr>
                  </thead>
                  <tbody>
                    {a.tools.map((t) => (
                      <tr key={toolKey(t)} aria-selected={picked === toolKey(t)} onClick={() => setPicked(toolKey(t))}>
                        <td>
                          <button type="button" className="link tool" onClick={() => setPicked(toolKey(t))}>
                            <span className="muted">{t.server === "built_in" ? "built in" : t.server} · </span>
                            {t.tool}
                          </button>
                        </td>
                        <td>
                          <VerdictChip verdict={t.verdict} />
                        </td>
                        <td className="muted">{t.decided_by}</td>
                      </tr>
                    ))}
                  </tbody>
                </table>
                </div>
              )}
              {tool && (
                <section className="why" aria-label={`Why ${toolKey(tool)}`}>
                  <header>
                    <Region>
                      Why: {tool.server === "built_in" ? "built in" : tool.server} · {tool.tool}
                    </Region>
                    <VerdictChip verdict={tool.verdict} /> <span className="muted">{tool.decided_by}</span>
                  </header>
                  <LayerTrace layers={tool.layers} read={a.read} sourceHref={sourceHref} />
                </section>
              )}
              {testing && platform && s.profile && (
                <section className="test-call">
                  <Region>Test a call</Region>
                  <ToolCall profile={s.profile} servers={servers} {...(tool && tool.server !== "built_in" ? { tool: tool.tool } : {})} />
                </section>
              )}
            </>
          );
        }}
      </Loaded>
    </>
  );
}

/** The servers the toolkit carries, each with how many tools it lists, or that it lists none by name. */
function serversLine(a: SessionAccess): string {
  const each = a.servers.map((x) => {
    const tools = x.tools === "all" ? "lists none by name, so its tools are learnt by a call" : count(x.tools.length, "tool listed", "tools listed");
    const grant = x.offered ? "" : "; withheld by the team's grant";
    return `${x.server} (${tools}${grant})`;
  });
  return `${count(a.servers.length, "server")}: ${each.join(", ")}.`;
}

/** The evidence's file name: the session, the reading. */
export function evidenceName(a: SessionAccess): string {
  return `session-${a.session_id}-access-${a.as_of}.json`;
}

// The plane's answer verbatim, as a file the browser saves, and the same table on a page of
// its own to print. Nothing is sent anywhere: the data address holds the JSON, and the
// page is written into a window this click opened.
function exportEvidence(a: SessionAccess, s: AdminSessionRow): void {
  const link = document.createElement("a");
  link.href = `data:application/json;charset=utf-8,${encodeURIComponent(JSON.stringify(a, null, 2))}`;
  link.download = evidenceName(a);
  document.body.appendChild(link);
  link.click();
  link.remove();
  const page = globalThis.open?.("", "_blank");
  if (page) {
    page.document.write(printable(a, s));
    page.document.close();
  }
}

const escape = (text: unknown): string => String(text).replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c] ?? c);

/** The Access tab as a page to print: the sentence, the table, every tool's layers, the provenance line. */
export function printable(a: SessionAccess, s: AdminSessionRow): string {
  const rows = a.tools.map((t) => `<tr><td>${escape(t.server)} · ${escape(t.tool)}</td><td>${escape(t.verdict)}</td><td>${escape(t.decided_by)}</td></tr>`).join("");
  const traces = a.tools
    .map(
      (t: AccessTool) =>
        `<h3>${escape(t.server)} · ${escape(t.tool)}: ${escape(t.verdict)}</h3><ol>${t.layers.map((l) => `<li><b>${escape(l.n)} ${escape(l.layer)}</b> ${escape(l.mark)}: ${escape(l.value)} <i>(${escape(l.source)})</i></li>`).join("")}</ol>`,
    )
    .join("");
  return `<!doctype html><html lang="en"><head><meta charset="utf-8"><title>${escape(titleOf(s))}: access as of ${escape(a.as_of)}</title><style>body{font:14px/1.5 system-ui,sans-serif;margin:32px;color:#000;background:#fff}table{border-collapse:collapse;width:100%}td,th{text-align:left;padding:4px 8px;border-bottom:1px solid #999;vertical-align:top}h1{font-size:20px}h3{font-size:14px;margin:16px 0 4px}ol{margin:0;padding-left:20px}@media print{body{margin:0}}</style></head><body><h1>${escape(titleOf(s))} <small>${escape(s.id)}</small></h1><p>${escape(accessSentence(a))}${a.reason ? ` Read as of now: ${escape(a.reason)}.` : ""}</p><p>${escape(sensitiveSentence(a.sensitive))}</p><table><thead><tr><th>Tool</th><th>Verdict</th><th>Decided by</th></tr></thead><tbody>${rows}</tbody></table>${traces}<p>${escape(provenanceLine(a.read))}</p></body></html>`;
}

// -- Activity --------------------------------------------------------------------------

function Activity({ session: s }: { session: AdminSessionRow }): JSX.Element {
  const { admin } = useConsole();
  const [load, reload] = useLoad(() => admin.audit({ subject_id: s.id, limit: 100 }), [admin, s.id]);
  return (
    <Loaded load={load} what="what the audit holds of it" retry={reload}>
      {(rows) =>
        rows.length === 0 ? (
          <Empty title="Nothing recorded about this session yet">Its agent changes, its erasure and its MCP calls land here as the plane records them, never a word it said.</Empty>
        ) : (
          <div className="scroll">
          <table className="activity">
            <thead>
              <tr>
                <th>When</th>
                <th>Who</th>
                <th>What</th>
              </tr>
            </thead>
            <tbody>
              {rows.map((r, i) => {
                const words = activityWords(r);
                return (
                  <tr key={`${r.occurred_at}:${r.action}:${i}`}>
                    <td className="nowrap">{when(r.occurred_at)}</td>
                    <td title={r.actor} className={r.actor_name ? undefined : "mono"}>
                      {nameOrSubject(r.actor, r.actor_name)}
                    </td>
                    <td>
                      {words ?? (
                        <>
                          <code>{r.action}</code>
                          {r.detail && Object.keys(r.detail).length > 0 && <DetailList detail={r.detail} />}
                        </>
                      )}
                    </td>
                  </tr>
                );
              })}
            </tbody>
          </table>
          </div>
        )
      }
    </Loaded>
  );
}

/** An audit row about a session in words: an MCP call as the gate decided it, an erasure, a move; null for one the row's action and detail say better. */
export function activityWords(r: AuditRow): string | null {
  const d = r.detail ?? {};
  if (r.action === "session.mcp_call") {
    const server = d["server"] === "built_in" ? "the built-in" : `${String(d["server"])}'s`;
    const verdict = d["verdict"] === "asked" ? `asked, answered ${answerWords(d["answer"])}` : String(d["verdict"] ?? "—");
    const agent = typeof d["agent"] === "string" ? ` (as ${d["agent"]})` : "";
    return `called ${server} ${String(d["tool"])}: ${verdict}${agent}`;
  }
  if (r.action === "session.mcp_calls_dropped") return `${count(Number(d["count"] ?? 0), "call")} of a turn left out of the record by the pod`;
  if (r.action === "session.erase") return "erased";
  if (r.action === "session.agent.set" && typeof d["to"] === "string") return `moved to the agent ${d["to"]}${typeof d["from"] === "string" ? ` from ${d["from"]}` : ""}`;
  return null;
}

function answerWords(answer: unknown): string {
  return answer === "allow" ? "yes" : answer === "deny" ? "no" : answer === "unattended" ? "nobody, so no" : String(answer ?? "—");
}

// -- Cost ------------------------------------------------------------------------------

// What the plane says of one session's spend: `admin.sessions.list` carries no cost, so
// the tab says that, and shows a `cost_micros` where a plane sends one.
function Cost({ session: s }: { session: AdminSessionRow }): JSX.Element {
  const micros = s["cost_micros"];
  if (typeof micros === "number") {
    return (
      <>
        <Fields rows={[["Spent", moneyWords(micros)]]} />
        <p className="note">That is all the plane tells of one session; the month's spend per team and profile is on Budgets.</p>
      </>
    );
  }
  return (
    <Empty title="The plane does not say what this session spent">
      A session's calls are counted into its team's and its profile's month, on <a href={href({ page: "budgets" })}>Budgets</a>; the plane keeps no total per session.
    </Empty>
  );
}

// -- Erase -----------------------------------------------------------------------------

/** What erasing one session takes, read from the plane first, then typed by its id. */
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
