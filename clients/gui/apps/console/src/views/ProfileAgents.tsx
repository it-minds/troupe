// A profile's agents, profile first (troupe #594): what its sessions may run, from the
// toolkit it has in effect, a card each with where it came from, its model, its skills, what
// it may do, which of the profile's teams may run it, its prompt in a sheet, and the one
// button that changes it: the builder, on the channel the agent was published on. A built-in
// the profile offers because its toolkit has none of that name is not changed in a channel;
// it is copied into the profile's own, which is where a profile's agent starts when there is
// none to start from. The agents the profile's rule leaves out, and the built-ins it does not
// offer, are each behind a fold: there to read, not in the way.

import { useState } from "react";
import type { JSX } from "react";
import type { ProfileAgent, ProfileAgents } from "@troupe/client";
import { href } from "../route";
import { show, useConsole, useLoad } from "../console";
import { Empty, Loaded, count } from "./bits";
import { ProvenanceTag } from "./access";
import { Fold, Sheet } from "./layered";

/**
 * The profile's rule on which agents exist on it (`spec.agents`: `allow`, `deny`), in words. Shown,
 * not edited: the editor carries the field through a save as it was loaded, like every path it has
 * no field for, and `admin.profile.agents` says what the rule does to each agent.
 */
export function agentsWords(rule: unknown): string {
  if (typeof rule !== "object" || rule === null || Array.isArray(rule)) return "every agent its toolkit and Troupe give";
  const lists = rule as Record<string, unknown>;
  const names = (v: unknown): string[] => (Array.isArray(v) ? v.filter((n): n is string => typeof n === "string") : []);
  const allow = names(lists["allow"]);
  const deny = names(lists["deny"]);
  if (Array.isArray(lists["allow"])) return `only ${allow.length ? allow.join(", ") : "none"}${deny.length ? `; not ${deny.join(", ")}` : ""}`;
  return deny.length ? `all but ${deny.join(", ")}` : "every agent its toolkit and Troupe give";
}

function teamsWords(agent: ProfileAgent): string {
  if (agent.teams.length === 0) return "no team is granted the profile";
  const may = agent.teams.filter((t) => t.may).map((t) => t.team);
  const not = agent.teams.filter((t) => !t.may).map((t) => t.team);
  return [may.length ? may.join(", ") : null, not.length ? `not ${not.join(", ")}: a grant narrows it` : null].filter(Boolean).join("; ") || "—";
}

function mayWords(agent: ProfileAgent): string {
  const autos = Object.entries(agent.permissions)
    .filter(([, p]) => p === "auto")
    .map(([t]) => t);
  return autos.length ? `runs ${autos.join(", ")} without asking` : "asks before what its tools ask for";
}

// The toolkit's skills the agent may load, said only where the toolkit carries any: an agent
// that loads none of them has no skill tool, which is what a session would otherwise find.
function loadsWords(agent: ProfileAgent, skills: string[]): string | null {
  if (!agent.loads || skills.length === 0) return null;
  return agent.loads.length > 0 ? `loads ${agent.loads.join(", ")}` : "loads none of its toolkit's skills";
}

/** An agent's prompt, open in the sheet: whose it is and its Markdown-with-frontmatter text. */
type Reading = { name: string; definition: string };

/** One agent as a card: what it is, where it came from, and the ways into it. */
function AgentCard({
  agent,
  profile,
  channel,
  skills,
  toolkit,
  onRead,
}: {
  agent: ProfileAgent;
  profile: string;
  channel: string | null;
  skills: string[];
  toolkit: string | null;
  onRead: (reading: Reading) => void;
}): JSX.Element {
  const a = agent;
  const line = [
    a.mode,
    typeof a.max_turns === "number" ? `at most ${count(a.max_turns, "model call")}` : null,
    a.mode === "primary" && a.delegate && a.delegate.length > 0 ? `delegates to ${a.delegate.join(", ")}` : null,
    loadsWords(a, skills),
    a.offered === false ? "not on this profile: its agents rule leaves it out" : null,
  ].filter(Boolean);
  const own = a.skills === "all" ? "all of its toolkit's" : Array.isArray(a.skills) && a.skills.length > 0 ? a.skills.join(", ") : "none of its own";
  return (
    <article className={`agent-card${a.offered === false ? " muted" : ""}`} role="listitem" aria-label={a.name}>
      <header>
        <span className="mono name">{a.name}</span>
        <span className="hint">{line.join(" · ")}</span>
      </header>
      {a.description && <p>{a.description}</p>}
      <p className="hint">
        Skills: {own} · model: <span className="mono">{show(a.model ?? "the session's")}</span>
      </p>
      <p className="hint">May: {mayWords(a)}</p>
      <p className="hint">Who may run it: {teamsWords(a)}</p>
      <p className="hint">
        From: {a.builtin ? "Shipped with Troupe" : `${a.channel ?? "?"}${a.from && a.from !== profile ? ` (${a.from}'s)` : ""}`}{" "}
        <ProvenanceTag source={a.builtin ? "default" : (toolkit ?? "toolkit")} kind={a.builtin ? "default" : "toolkit"} />
      </p>
      <div className="actions">
        <button type="button" onClick={() => onRead({ name: a.name, definition: a.definition })}>
          Read its prompt
        </button>
        {a.builtin ? (
          channel ? (
            <a href={href({ page: "bundles", path: [channel, "copy", a.name] })}>
              Copy {a.name} into {channel}
            </a>
          ) : (
            <span className="muted">no channel to copy it into</span>
          )
        ) : a.channel ? (
          <a href={href({ page: "bundles", path: [a.channel, "agent", a.name] })}>Open {a.name} in the builder</a>
        ) : null}
      </div>
    </article>
  );
}

/** The built-ins Troupe ships that the profile does not offer: its toolkit has an agent of the name, or its rule leaves it out. */
function builtinsNotOffered(answer: ProfileAgents): ProfileAgents["builtins"] {
  const offered = new Set(answer.agents.filter((a) => a.offered !== false).map((a) => a.name));
  return answer.builtins.filter((b) => !offered.has(b.name));
}

/**
 * The profile's agents and skills: the cards, the skills its toolkit carries, the rule that
 * says which agents exist on it, and behind a fold each what the rule leaves out and the
 * built-ins not offered. `toolkit` is the version the page was read against, for the tags;
 * `toolkitSkills` the skills the page knows the toolkit carries, for a plane whose answer
 * does not list them.
 */
export function ProfileAgentsList({ name, toolkit = null, toolkitSkills = [] }: { name: string; toolkit?: string | null; toolkitSkills?: string[] }): JSX.Element {
  const { admin } = useConsole();
  const [load, reload] = useLoad(() => admin.profileAgents(name), [admin, name]);
  const [reading, setReading] = useState<Reading | null>(null);
  return (
    <Loaded load={load} what={`${name}'s agents`} retry={reload}>
      {(answer) => {
        const offered = answer.agents.filter((a) => a.offered !== false);
        const primaries = offered.filter((a) => a.mode !== "subagent");
        const subagents = offered.filter((a) => a.mode === "subagent");
        const left = answer.agents.filter((a) => a.offered === false);
        const builtins = builtinsNotOffered(answer);
        const skills = answer.skills ?? toolkitSkills;
        const card = (a: ProfileAgent) => <AgentCard key={a.name} agent={a} profile={name} channel={answer.channel} skills={skills} toolkit={toolkit} onRead={setReading} />;
        return (
          <>
            {answer.agents.length === 0 ? (
              <Empty title="No agent">Its toolkit has none, and it offers none of Troupe's.</Empty>
            ) : (
              <>
                <p className="note">
                  What a session on {name} may run, from the toolkit it has in effect: a primary agent, and the subagents it delegates to. Each is changed in the builder, on the channel it
                  was published on, and reaches {name}'s pods once that channel publishes.
                  {answer.rule !== undefined && answer.rule !== null && <> Its rule on which exist here: {agentsWords(answer.rule)}.</>}
                  {(answer.unmatched ?? []).length > 0 && <span className="hint"> The rule names {(answer.unmatched ?? []).join(", ")}, which no agent here is called.</span>}
                </p>
                <div className="agent-cards" role="list" aria-label={`${name}'s agents`}>
                  {[...primaries, ...subagents].map(card)}
                </div>
              </>
            )}
            <p className="hint">
              Skills in its toolkit: {skills.length ? skills.join(", ") : "none"}
              {toolkit && (
                <>
                  {" "}
                  <ProvenanceTag source={toolkit} kind="toolkit" />
                </>
              )}
            </p>
            {left.length > 0 && (
              <Fold summary={`${count(left.length, "agent")} its rule leaves out: ${left.map((a) => a.name).join(", ")}`}>
                <div className="agent-cards" role="list" aria-label={`agents ${name}'s rule leaves out`}>
                  {left.map(card)}
                </div>
              </Fold>
            )}
            {builtins.length > 0 && (
              <Fold summary={`${count(builtins.length, "built-in agent")} not offered here: ${builtins.map((b) => b.name).join(", ")}`}>
                <p className="hint">Troupe ships these; {name} offers a built-in primary only where its toolkit has no agent of that name, and its rule may leave one out.</p>
                <div className="agent-cards" role="list" aria-label={`built-in agents ${name} does not offer`}>
                  {builtins.map((b) => (
                    <article key={b.name} className="agent-card muted" role="listitem" aria-label={b.name}>
                      <header>
                        <span className="mono name">{b.name}</span>
                        <span className="hint">{b.mode}</span>
                      </header>
                      {b.description && <p>{b.description}</p>}
                      <div className="actions">
                        <button type="button" onClick={() => setReading({ name: b.name, definition: b.definition })}>
                          Read its prompt
                        </button>
                        {answer.channel && (
                          <a href={href({ page: "bundles", path: [answer.channel, "copy", b.name] })}>
                            Copy {b.name} into {answer.channel}
                          </a>
                        )}
                      </div>
                    </article>
                  ))}
                </div>
              </Fold>
            )}
            {answer.channel && (
              <p className="note">
                <a href={href({ page: "bundles", path: [answer.channel] })}>{answer.channel}</a> is the channel {name} follows: a new agent of its own is published there.
              </p>
            )}
            {reading && (
              <Sheet title={`${reading.name}'s prompt`} onClose={() => setReading(null)}>
                <pre aria-label={`${reading.name}'s definition`}>{reading.definition}</pre>
              </Sheet>
            )}
          </>
        );
      }}
    </Loaded>
  );
}
