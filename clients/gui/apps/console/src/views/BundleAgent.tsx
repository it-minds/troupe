// An agent of a toolkit on the channel's page (troupe #1569): the words its card carries,
// and the side sheet that opens on it with its prompt. Read from the version's document as
// the plane holds it whole (`admin.bundle.get`: each definition's frontmatter and body), and
// for a platform admin from `admin.profile.agents` of the profiles that follow the channel,
// which carries what the plane resolved for them: the subagents it delegates to, which teams
// may run it, and whether a profile's own agents rule leaves it out. The sessions running
// as it are `admin.sessions.list` narrowed to the agent, read when the sheet opens. An
// agent Troupe ships is read here too, for the copy a profile's page asks for: its sheet
// says it is not the toolkit's, and offers the copy into the channel.

import type { JSX } from "react";
import { parseAgent } from "@troupe/client";
import type { BundleDetail, ProfileAgents } from "@troupe/client";
import { href } from "../route";
import { show, useConsole, useLoad } from "../console";
import { Fields, Loaded, Region, SessionState, count, when } from "./bits";
import { Sheet } from "./layered";

/** An agent as the page shows it: the document's words, and what the plane resolved where a profile follows the channel. */
export interface AgentView {
  name: string;
  mode: string;
  description: string | null;
  model: string | null;
  maxTurns: number | null;
  /** The subagents it may delegate to; null where it cannot delegate. */
  delegate: string[] | null;
  permissions: Record<string, string>;
  /** The skills its own `skills:` opens: all, a list, or none. */
  skills: string[] | "all" | null;
  prompt: string;
  /** Who may run it, per profile that follows the channel; null where the plane was not asked. */
  teams: Array<{ profile: string; team: string; may: boolean }> | null;
  /** The profiles whose own agents rule leaves it out. */
  leftOutBy: string[];
}

function isRecord(x: unknown): x is Record<string, unknown> {
  return typeof x === "object" && x !== null && !Array.isArray(x);
}

/**
 * The toolkit's agents, from the document each definition is in, and where the plane was
 * asked what it makes of them for the profiles that follow the channel, that instead: the
 * mode and the words are the same, and the plane adds whom it delegates to, who may run
 * it, and whether a profile leaves it out.
 */
export function agentViews(bundle: BundleDetail, answers: ProfileAgents[]): AgentView[] {
  const entries = Array.isArray(bundle.content["agents"]) ? (bundle.content["agents"] as unknown[]).filter(isRecord) : [];
  const parsed = entries.map((e) => ({
    name: String(e["name"] ?? ""),
    read: parseAgent(typeof e["definition"] === "string" ? e["definition"] : ""),
    // A skills list on the entry itself, beside the definition's, which an older document carries.
    listed: Array.isArray(e["skills"]) ? (e["skills"] as unknown[]).filter((s): s is string => typeof s === "string") : null,
  }));
  const subagents = parsed.filter((p) => p.read.fields?.mode === "subagent").map((p) => p.name);
  return parsed.map(({ name, read, listed }) => {
    const f = read.fields;
    const mode = f?.mode || "primary";
    const tools = f?.tools ?? "all";
    const canDelegate = mode === "primary" && (tools === "all" || tools.includes("delegate"));
    const own = f ? f.skills : null;
    const skills: AgentView["skills"] = own === "all" ? "all" : [...new Set([...(own ?? []), ...(listed ?? [])])];
    const base: AgentView = {
      name,
      mode,
      description: f?.description || null,
      model: f?.model || null,
      maxTurns: f?.max_turns ? Number(f.max_turns) : null,
      delegate: canDelegate ? subagents : null,
      permissions: f?.permissions ?? {},
      skills: skills === "all" || skills.length > 0 ? skills : null,
      prompt: read.body,
      teams: null,
      leftOutBy: [],
    };
    const resolved = answers.flatMap((a) => a.agents.filter((x) => x.name === name && x.channel === bundle.channel && !x.builtin).map((agent) => ({ profile: a.profile, agent })));
    if (resolved.length === 0) return base;
    const first = resolved[0]!.agent;
    return {
      ...base,
      mode: first.mode,
      description: first.description,
      model: first.model,
      maxTurns: first.max_turns,
      delegate: first.delegate,
      permissions: first.permissions,
      prompt: parseAgent(first.definition).body,
      teams: resolved.flatMap((r) => r.agent.teams.map((t) => ({ profile: r.profile, team: t.team, may: t.may }))),
      leftOutBy: resolved.filter((r) => !r.agent.offered).map((r) => r.profile),
    };
  });
}

/** An agent's own tool permissions in a line: what it runs unasked, asks before, and never runs; none where it sets none. */
export function permissionWords(permissions: Record<string, string>): string {
  const by = (value: string): string[] =>
    Object.entries(permissions)
      .filter(([, p]) => p === value)
      .map(([tool]) => tool);
  const auto = by("auto");
  const ask = by("ask");
  const deny = by("deny");
  if (auto.length === 0 && ask.length === 0 && deny.length === 0) return "None of its own: each tool keeps Troupe's own permission.";
  return `${[auto.length ? `Runs ${auto.join(", ")} without asking` : null, ask.length ? `asks before ${ask.join(", ")}` : null, deny.length ? `never runs ${deny.join(", ")}` : null]
    .filter((x): x is string => x !== null)
    .join("; ")}.`;
}

/** The card's second line: the mode, and its cap on calls where it has one. */
export function agentMeta(agent: AgentView): string {
  return agent.maxTurns === null ? agent.mode : `${agent.mode} · at most ${count(agent.maxTurns, "call")}`;
}

/** Where a channel a repository holds can be opened: its source where that is a web address, else nowhere. */
export function repositoryLink(source: string | null | undefined): string | null {
  return source && /^https:\/\//.test(source) ? source : null;
}

/** The sessions running as the agent on the profiles that follow the channel, read as the sheet opens. */
function SessionsRunningAs({ agent, following }: { agent: string; following: string[] }): JSX.Element {
  const { admin } = useConsole();
  const [load, reload] = useLoad(() => admin.sessions({ agent }), [admin, agent]);
  return (
    <Loaded load={load} what={`the sessions running as ${agent}`} retry={reload}>
      {(rows) => {
        const here = rows.filter((s) => s.profile !== null && following.includes(s.profile));
        if (here.length === 0) return <p className="hint">None{following.length ? ` on ${following.join(", ")}` : ""}.</p>;
        return (
          <>
            <p className="note">
              {count(here.length, "session runs", "sessions run")} as it; <a href={href({ page: "sessions" })}>Sessions</a> narrows by agent.
            </p>
            <div className="scroll">
              <table className="running-as">
                <thead>
                  <tr>
                    <th>Session</th>
                    <th>Owner</th>
                    <th>Profile</th>
                    <th>State</th>
                    <th>Last active</th>
                  </tr>
                </thead>
                <tbody>
                  {here.map((s) => (
                    <tr key={s.id}>
                      <td className="mono">{s.id}</td>
                      <td>{s.owner_name ?? s.owner}</td>
                      <td>{s.profile}</td>
                      <td>
                        <SessionState state={s.state} />
                      </td>
                      <td>{when(s.last_active_at)}</td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          </>
        );
      }}
    </Loaded>
  );
}

/**
 * One of the toolkit's agents, beside the page: its model, its cap on calls, whom it
 * delegates to, its own tool permissions with the profile's rules named as applying on
 * top, its prompt, the way into the builder and the repository, who may run it, and the
 * sessions running as it.
 */
export function AgentSheet({
  channel,
  version,
  agent,
  following,
  platform,
  held,
  source,
  onClose,
  onEdit,
}: {
  channel: string;
  version: number;
  agent: AgentView;
  following: string[];
  platform: boolean;
  held: boolean;
  source: string | null;
  onClose: () => void;
  onEdit: () => void;
}): JSX.Element {
  const repository = repositoryLink(source);
  return (
    <Sheet title={agent.name} onClose={onClose}>
      <p className="hint">
        Agent · from toolkit {channel} v{version} · {agent.mode}
        {agent.leftOutBy.length > 0 && ` · not on ${agent.leftOutBy.join(", ")}: its agents rule leaves it out`}
      </p>
      {agent.description && <p className="note">{agent.description}</p>}
      <Fields
        rows={[
          ["Model", agent.model ? <span className="mono">{agent.model}</span> : "the session's"],
          ["Calls", agent.maxTurns === null ? "no cap of its own" : `at most ${agent.maxTurns}`],
          ["Delegates to", agent.delegate === null ? "nobody: it has no delegate tool" : agent.delegate.length ? agent.delegate.join(", ") : "no subagent in this toolkit"],
          ["Skills", agent.skills === "all" ? "every skill the toolkit carries" : agent.skills ? agent.skills.join(", ") : "none of its own"],
        ]}
      />
      <Region>Tool permissions</Region>
      <p className="note">
        {permissionWords(agent.permissions)} The profile's rules apply on top
        {following.length > 0 && platform ? (
          <>
            :{" "}
            {following.map((p, i) => (
              <span key={p}>
                {i > 0 && ", "}
                <a href={href({ page: "profiles", path: [p] })}>{p}</a>
              </span>
            ))}
          </>
        ) : (
          ""
        )}
        .
      </p>
      {agent.teams && (
        <p className="hint">
          Who may run it:{" "}
          {agent.teams.length === 0
            ? "no team is granted a profile that follows the channel"
            : agent.teams.map((t) => `${t.team} on ${t.profile}: ${t.may ? "may run it" : "may not, its grant narrows the toolkit"}`).join("; ")}
          .
        </p>
      )}
      <Region>Prompt</Region>
      <pre className="mono source" aria-label={`${agent.name}'s prompt`}>
        {agent.prompt || "(nothing: the definition has no body)"}
      </pre>
      {(platform || repository) && (
        <div className="actions">
          {platform && !held && (
            <button type="button" onClick={onEdit}>
              Edit {agent.name} in the builder
            </button>
          )}
          {repository && (
            <a className="button" href={repository} target="_blank" rel="noreferrer">
              Open in repository
            </a>
          )}
        </div>
      )}
      <Region>Sessions running as it</Region>
      <SessionsRunningAs agent={agent.name} following={following} />
    </Sheet>
  );
}

/** An agent Troupe ships, as `admin.profile.agents` lists them to copy from. */
export type Builtin = ProfileAgents["builtins"][number];

/**
 * An agent Troupe ships, which a profile that follows the channel offers because the
 * toolkit has no agent of that name: not the toolkit's, so there is nothing to edit, and
 * the one way to change it here is a copy into the channel, which the builder opens on.
 */
export function BuiltinSheet({
  channel,
  name,
  builtin,
  platform,
  held,
  onClose,
  onCopy,
}: {
  channel: string;
  name: string;
  builtin: Builtin | null;
  platform: boolean;
  held: boolean;
  onClose: () => void;
  onCopy: () => void;
}): JSX.Element {
  return (
    <Sheet title={name} onClose={onClose}>
      {builtin === null ? (
        <p className="note">There is no agent called {name} to copy here.</p>
      ) : (
        <>
          <p className="hint">
            Agent · shipped with Troupe · {builtin.mode} · not in {channel}'s toolkit: a profile that follows the channel offers it because the toolkit has no agent of that name.
          </p>
          <p className="note">{show(builtin.description)}</p>
          <Region>Prompt</Region>
          <pre className="mono source" aria-label={`${name}'s prompt`}>
            {parseAgent(builtin.definition).body}
          </pre>
          {platform && !held && (
            <div className="actions">
              <button type="button" onClick={onCopy}>
                Copy {name} into {channel}
              </button>
            </div>
          )}
          {held && <p className="hint">A repository holds {channel}: a copy is a commit there.</p>}
        </>
      )}
    </Sheet>
  );
}
