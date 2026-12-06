// The backstage's Tools pane: what the session's agent may do and what it has done, in one
// table. Each tool the session's agents called, with how many times over the whole session,
// and beside it the rules that name it; a tool a rule names that nobody called stands at no
// calls, so a refused tool is read beside the ones used. The counts are the harness's,
// folded into the checkpoint the view opened from and counted on from the calls after it
// the same way (`@troupe/client`'s `countCall`), so a view attached late says what one that
// followed from the first turn says; they rise as calls end.
//
// The rules are a pod session's profile's as the plane composes them (`profile.get`'s
// `tools.rules`, the organisation's beside them) or a local session's as it started with
// them (`config.get` naming the session, its `permissions`); where they come from is said
// once above the table, and a row says so only where a rule is someone else's. Which of
// several rules decides a call is the harness's to say: a row lists each that names it.
// Under the table the skills read, and the MCP servers the session has: the profile's for
// a pod session, with whose credential each is called, and this computer's for a local one.

import { useEffect, useRef, useState } from "react";
import type { JSX } from "react";
import { accessWords, callWords, countWords, countedWords, errorText, missingWords, ruleScope, skillRows, toolGroups, whoseWords } from "@troupe/client";
import type { DaemonClient, ProfileView, ProfileViewServer, SessionView, ToolCounts, ToolRow, ToolRule } from "@troupe/client";
import { Table } from "./bits";
import { SessionServers } from "./SessionServers";

/** A pod session's profile, and how to read what the plane says it gives a session. */
export interface ToolsProfile {
  name: string;
  /** Absent where the plane cannot be asked: the rules are then the pod's answer, without its servers. */
  read?: ((name: string) => Promise<ProfileView>) | undefined;
}

/** A local session on this computer's daemon, whose own MCP servers it lists. */
export interface ToolsHere {
  daemon: DaemonClient;
  sessionId: string;
  workspace: string | null;
}

type Read = { rules: ToolRule[]; servers: ProfileViewServer[] | null } | { error: string } | null;

/** The rules in force and, for a pod session, the profile's MCP servers. */
function useRules(view: SessionView | null, profile: ToolsProfile | null): Read {
  const [read, setRead] = useState<Read>(null);
  const name = profile?.name ?? null;
  // Read again for another profile, not for each new function a render hands down.
  const readerRef = useRef(profile?.read ?? null);
  readerRef.current = profile?.read ?? null;
  useEffect(() => {
    let live = true;
    setRead(null);
    const reader = readerRef.current;
    const asked: Promise<Read> | null =
      name !== null && reader
        ? reader(name).then((p) => ({
            rules: p.tools.rules.map((r) => ({ tool: r.tool, pattern: r.pattern, access: r.access, from: r.from === "profile" ? null : whoseWords(r.from), ignored: null })),
            servers: p.tools.mcp,
          }))
        : view
          ? view.config().then((c) => ({
              rules: c.permissions.map((r) => ({ tool: r.tool, pattern: r.pattern, access: r.action, from: r.scope === (name === null ? "user" : "profile") ? null : ruleScope(r), ignored: r.ignored })),
              servers: null,
            }))
          : null;
    asked?.then((r) => live && setRead(r)).catch((e: unknown) => live && setRead({ error: errorText(e) }));
    return () => {
      live = false;
    };
  }, [view, name]);
  return read;
}

/** A rule as its cell says it: `deny curl`, `ask`, and whose where it is not the source named above. */
function RuleWords({ rule }: { rule: ToolRule }): JSX.Element {
  const said = rule.pattern === null ? rule.access : `${rule.access} ${rule.pattern}`;
  return (
    <div className={rule.ignored ? "muted" : undefined}>
      <span className="mono">{said}</span>
      {rule.from && <span> · {rule.from}</span>}
      {rule.ignored && <span> · not applied: {rule.ignored}</span>}
    </div>
  );
}

function Row({ row, failedColumn }: { row: ToolRow; failedColumn: boolean }): JSX.Element {
  return (
    <tr className={row.calls === 0 ? "muted" : undefined}>
      <td className="mono" title={row.name !== row.label ? row.name : undefined}>
        {row.label}
      </td>
      <td>
        {row.rules.map((r, i) => (
          <RuleWords key={i} rule={r} />
        ))}
      </td>
      <td className="tool-calls">{row.calls}</td>
      {failedColumn && <td className={row.failed > 0 ? "tool-calls tool-failed" : "tool-calls"}>{row.failed > 0 ? row.failed : ""}</td>}
    </tr>
  );
}

/** A pod session's MCP servers as its profile gives them: whose credential each is called with, or why it is not offered. */
function ProfileServers({ servers }: { servers: ProfileViewServer[] }): JSX.Element {
  if (servers.length === 0) return <p className="note">The profile has no MCP server.</p>;
  return (
    <ul className="tool-servers">
      {servers.map((s) => (
        <li key={s.name} className={s.offered ? undefined : "muted"}>
          <span className="mono">{s.name}</span>
          <span className="micro">{s.offered ? `called ${accessWords(s.access)}` : `not offered: ${missingWords(s.why)}`}</span>
        </li>
      ))}
    </ul>
  );
}

export function Tools({
  counts,
  view,
  profile,
  here,
  onReach,
  onManage,
}: {
  counts: ToolCounts;
  view: SessionView | null;
  /** A pod session's profile; null for a session on this computer. */
  profile: ToolsProfile | null;
  /** A session on this computer, whose own servers are listed; null for a pod session's. */
  here: ToolsHere | null;
  /** The profile page's section on what the profile can reach. */
  onReach?: (() => void) | undefined;
  /** Open Tools and skills, where this computer's servers are added and changed. */
  onManage?: (() => void) | undefined;
}): JSX.Element {
  const read = useRules(view, profile);
  const rules = read && "rules" in read ? read.rules : [];
  const servers = read && "servers" in read ? read.servers : null;
  const groups = toolGroups(counts, rules);
  const skills = skillRows(counts);
  const failedColumn = groups.some((g) => g.rows.some((r) => r.failed > 0));
  const source = profile ? (
    <>
      the profile <span className="mono">{profile.name}</span>
    </>
  ) : (
    "your config.yaml on this computer"
  );

  return (
    <>
      <p className="note">
        What this session's agent may do and what it has done, its subagents' included. Rules come from {source} unless a row says otherwise.
        {profile && onReach && (
          <button type="button" className="link profile-link" onClick={onReach}>
            What this profile can reach
          </button>
        )}
      </p>
      {read && "error" in read && <p className="note">The rules could not be read: {read.error}</p>}
      {groups.length === 0 ? (
        <p className="note">No tool called yet{read && "rules" in read ? ", and no rule names one" : ""}.</p>
      ) : (
        <Table head={failedColumn ? ["Tool", "Rule", "Calls", "Failed"] : ["Tool", "Rule", "Calls"]}>
          {groups.flatMap((g) => [
            ...(g.server === null
              ? []
              : [
                  <tr key={`server:${g.server}`} className="tool-server">
                    <th scope="rowgroup" colSpan={failedColumn ? 4 : 3}>
                      MCP server <span className="mono">{g.server}</span> · {callWords({ calls: g.calls })}
                    </th>
                  </tr>,
                ]),
            ...g.rows.map((r) => <Row key={`${g.server ?? ""}:${r.name}`} row={r} failedColumn={failedColumn} />),
          ])}
        </Table>
      )}
      {(groups.length > 0 || counts.after !== undefined) && <p className="muted micro">{countedWords(counts)}</p>}
      {skills.length > 0 && (
        <div className="tool-group">
          <h4>Skills read</h4>
          <ul className="tool-counts">
            {skills.map((s) => (
              <li key={s.name}>
                <span className="tool-name">{s.name}</span>
                <span className="tool-count">{countWords(s.calls, "read")}</span>
              </li>
            ))}
          </ul>
        </div>
      )}
      {(here || servers) && (
        <div className="tool-group">
          <h4>Connected MCP servers</h4>
          {here ? <SessionServers daemon={here.daemon} sessionId={here.sessionId} workspace={here.workspace} onManage={onManage} listed /> : servers && <ProfileServers servers={servers} />}
        </div>
      )}
    </>
  );
}
