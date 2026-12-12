// The first screen answers four questions in order: what needs me, what is running, what
// changed, and what was spent this month. Scoped by the plane to what the person
// administers, from `admin.overview`, with the runs nobody has read from
// `admin.sessions.list`, the clients behind from `admin.clients.get`, what agents proposed
// from `admin.memory.proposals`, each channel's current toolkit from
// `admin.bundle.channels`, the teams' grants from `admin.teams.list` and the newest audit
// rows from `admin.audit.list`; a read that fails takes nothing else away.
//
// Four tiles first, each number linking to the page that lists it. Then "Needs attention",
// one row per cause rather than one per thing, worst first: pods that are not healthy, a
// profile short of pods or missing a Secret, no namespace the ingress controller may reach
// the workers from, teams at or near their ceiling or with calls nobody priced, a grant the
// plane's OpenBao role lacks, runs started with nobody watching that nobody has looked at,
// entries agents proposed for a memory the person may change, clients behind the recommended
// version. A cause with one thing in it says that thing's own sentence and links where it
// is fixed; one with several says the sum, folds the things under it, each with its own
// link, and links once to where they are all fixed. An empty list says so in a sentence,
// because an empty region and one that has not loaded look the same. While the plane's own
// model may read the month's spend, Ask the plane is a panel beside the causes.
//
// Then the fleet in one table, a row per profile: its toolkit at the channel's current
// version and whether its pods have it, its pods, its sessions and the teams granted it.
// Under that what changed, and behind folds each team's spend against its budget and, for
// a platform admin, the key manager. Read again every few seconds, keeping what is on the
// screen until the new answer replaces it.

import { useEffect } from "react";
import type { JSX, ReactNode } from "react";
import type { AdminPod, AdminProfile, AdminTeam, AuditRow, BundleChannel, ClientVersions, FleetOverview, OpenBaoCheck, TeamSpend } from "@troupe/client";
import { moneyWords, nameOrSubject } from "@troupe/client";
import { href } from "../route";
import type { Route } from "../route";
import { useConsole, useLoad } from "../console";
import { Checks, Empty, Loaded, Region, Status, count, when } from "./bits";
import type { StatusKind } from "./bits";
import { AnswerTile, Fold, Tiles } from "./layered";
import { Spend } from "./Teams";
import { AskThePlane } from "./AskThePlane";

const REFRESH_MS = 10_000;

/** Where a team stops being comfortable and starts being worth mentioning. */
const NEAR_BUDGET = 0.8;

/** How many of the newest audit rows that matter are shown before the Audit page is the place to read on. */
const CHANGES_SHOWN = 8;

type State = "broken" | "unknown" | "degraded" | "draining" | "over" | "near" | "unpriced" | "waiting" | "behind" | "healthy";

export const STATES: Record<State, { kind: StatusKind; glyph: string; word: string; rank: number }> = {
  broken: { kind: "denied", glyph: "✕", word: "broken", rank: 0 },
  over: { kind: "denied", glyph: "✕", word: "at ceiling", rank: 0 },
  waiting: { kind: "waiting", glyph: "◆", word: "waiting on you", rank: 1 },
  unknown: { kind: "muted", glyph: "○", word: "unknown", rank: 2 },
  degraded: { kind: "local", glyph: "◐", word: "degraded", rank: 3 },
  near: { kind: "local", glyph: "◐", word: "near ceiling", rank: 3 },
  unpriced: { kind: "local", glyph: "◐", word: "unpriced", rank: 3 },
  draining: { kind: "dormant", glyph: "◑", word: "draining", rank: 4 },
  behind: { kind: "local", glyph: "◐", word: "behind", rank: 5 },
  healthy: { kind: "running", glyph: "●", word: "healthy", rank: 9 },
};

/** What a thing that needs attention is a case of: the row it is grouped under. */
type CauseId = "pods" | "degraded" | "secrets" | "ingress" | "over" | "near" | "unpriced" | "openbao" | "runs" | "proposals" | "clients";

interface Item {
  cause: CauseId;
  state: State;
  what: string;
  /** Where it is fixed; none for what is fixed outside the console, said in `action`. */
  where?: string;
  action: string;
  /** How many things it counts where that is not one: the calls nobody priced, the sessions waiting. */
  n?: number;
}

/** One cause's row: its worst state, its name, a sentence over its things where there are several, and where they are all fixed. */
interface Cause {
  id: CauseId;
  state: State;
  label: string;
  n: number;
  items: Item[];
  summary: string;
  where?: string;
  action: string;
}

/** The causes in the order they are named, their unit, and the sentence and the one link over several things. */
const CAUSES: Record<CauseId, { label: string; unit: string; summary: (items: Item[], n: number) => string; where: (platform: boolean) => string | undefined; action: (platform: boolean) => string }> = {
  pods: {
    label: "Pods not healthy",
    unit: "pod",
    summary: (items) => {
      const by = (state: State) => items.filter((i) => i.state === state).length;
      const parts: Array<[number, string]> = [
        [by("broken"), "broken"],
        [by("unknown"), "never reported"],
        [by("draining"), "draining"],
      ];
      return `${count(items.length, "pod")} ${items.length === 1 ? "is" : "are"} not healthy: ${parts
        .filter(([k]) => k > 0)
        .map(([k, w]) => `${k} ${w}`)
        .join(", ")}.`;
    },
    where: (platform) => href({ page: platform ? "pods" : "profiles" }),
    action: (platform) => (platform ? "Pods" : "Profiles"),
  },
  degraded: {
    label: "Short of pods",
    unit: "profile",
    summary: (_items, n) => `${count(n, "profile")} ${n === 1 ? "has" : "have"} fewer pods than ${n === 1 ? "it" : "they"} asked for.`,
    where: (platform) => href({ page: platform ? "pods" : "profiles" }),
    action: (platform) => (platform ? "Pods" : "Profiles"),
  },
  secrets: {
    label: "Secrets missing",
    unit: "profile",
    summary: (_items, n) => `${count(n, "profile")} ${n === 1 ? "mounts" : "mount"} a Secret ${n === 1 ? "its" : "their"} namespace has no copy of.`,
    where: (platform) => href({ page: platform ? "pods" : "profiles" }),
    action: (platform) => (platform ? "Pods" : "Profiles"),
  },
  ingress: { label: "No ingress namespace", unit: "line", summary: (items) => items[0]?.what ?? "", where: () => undefined, action: () => "kubectl, outside the console" },
  over: {
    label: "At ceiling",
    unit: "team",
    summary: (_items, n) => `${count(n, "team")} ${n === 1 ? "is" : "are"} at ${n === 1 ? "its" : "their"} ceiling: new sessions are refused until it is raised or the period turns over.`,
    where: () => href({ page: "budgets" }),
    action: () => "Budgets",
  },
  near: {
    label: "Near ceiling",
    unit: "team",
    summary: (_items, n) => `${count(n, "team")} ${n === 1 ? "has" : "have"} spent most of ${n === 1 ? "its" : "their"} budget.`,
    where: () => href({ page: "budgets" }),
    action: () => "Budgets",
  },
  unpriced: {
    label: "Unpriced calls",
    unit: "team",
    summary: (items, n) => {
      const calls = items.reduce((sum, i) => sum + (i.n ?? 0), 0);
      return `${count(calls, "call")} this period had no price and count as free, on ${count(n, "team")}' sessions: set llm.prices on the profile, or let the gateway report the cost.`;
    },
    where: () => href({ page: "profiles" }),
    action: () => "Profiles",
  },
  openbao: {
    label: "Key manager",
    unit: "grant",
    summary: (_items, n) => `The plane's OpenBao role lacks ${count(n, "grant")} it needs.`,
    where: () => undefined,
    action: () => "Key manager, below",
  },
  runs: { label: "Waiting on you", unit: "session", summary: (items) => items[0]?.what ?? "", where: () => href({ page: "runs" }), action: () => "Runs and review" },
  proposals: { label: "Memory proposals", unit: "proposal", summary: (items) => items[0]?.what ?? "", where: () => href({ page: "memory" }), action: () => "Memory" },
  clients: { label: "Clients behind", unit: "client", summary: (items) => items[0]?.what ?? "", where: () => href({ page: "clients" }), action: () => "Client versions" },
};

const CAUSE_ORDER = Object.keys(CAUSES) as CauseId[];

export function Overview(): JSX.Element {
  const { admin, role } = useConsole();
  const platform = role === "platform_admin";
  const [load, reload] = useLoad(
    () =>
      Promise.all([
        admin.overview(),
        // The runs a person still has to read; their absence takes nothing else away.
        admin.sessions({ needs_review: true }).catch(() => null),
        // Which clients are behind; a plane that cannot say takes nothing else away.
        admin.clients().catch(() => null),
        // What agents proposed for the memory you may change; likewise.
        admin.memoryProposals().catch(() => null),
        // Each channel's current toolkit, to say whether a profile's pods have it; likewise.
        admin.bundleChannels().catch(() => null),
        // Which teams each profile is granted to; likewise.
        admin.teams().catch(() => null),
        // The newest of the audit, for what changed; likewise.
        admin.audit({ limit: 50 }).catch(() => null),
      ]),
    [admin],
  );

  useEffect(() => {
    const t = setInterval(reload, REFRESH_MS);
    return () => clearInterval(t);
  }, [reload]);

  return (
    <div className="page overview">
      <Loaded load={load} what="the overview" retry={reload}>
        {([overview, unread, clients, proposals, channels, teams, audit]) => {
          const items = attention(overview, unread?.length ?? 0, platform, clients, proposals?.proposals.length ?? 0);
          const causes = grouped(items, platform);
          const pods = overview.profiles.flatMap(livePods);
          const healthy = pods.filter((p) => podState(p) === "healthy").length;
          const behind = overview.profiles.reduce((n, p) => n + podsBehind(p, channels).length, 0);
          const spent = overview.teams.reduce((n, t) => n + t.spent_micros, 0);
          const committed = overview.teams.reduce((n, t) => n + (t.budget_micros ?? 0), 0);
          const worst = causes[0]?.state;
          const changes = audit ? audit.filter(matters).slice(0, CHANGES_SHOWN) : null;
          const asks = overview.assistant?.asks.includes("usage_analysis") ?? false;
          return (
            <>
              <Tiles label="The plane at a glance">
                <AnswerTile label="Sessions" answer={`${overview.sessions.active} active`} context={`${overview.sessions.dormant} asleep · ${overview.sessions.read_only} read-only`} href={href({ page: "sessions" })} more="Sessions" />
                <AnswerTile
                  label="Pods"
                  answer={`${healthy} of ${pods.length} healthy`}
                  context={
                    pods.length === 0
                      ? `none running, across ${count(overview.profiles.length, "profile")}`
                      : behind === 0
                        ? "all on their toolkit's current version"
                        : `${count(behind, "pod")} behind ${behind === 1 ? "its" : "their"} toolkit's current version`
                  }
                  href={href({ page: platform ? "pods" : "profiles" })}
                  more={platform ? "Pods" : "Profiles"}
                />
                <AnswerTile label="Spent this month" answer={moneyWords(spent)} context={`of ${moneyWords(committed)} committed, ${count(overview.teams.length, "team")}`} href={href({ page: "budgets" })} more="Budgets" />
                <AnswerTile
                  label="Needs attention"
                  answer={String(causes.length)}
                  context={causes.length === 0 ? "nothing is unhealthy" : `${count(items.length, "thing")}, grouped by cause, below`}
                  {...(worst && STATES[worst].rank === 0 ? { tone: "denied" as const } : worst ? { tone: "waiting" as const } : {})}
                />
              </Tiles>

              <Region>Needs attention</Region>
              <div className={`attention-row${asks ? " with-ask" : ""}`}>
                {causes.length === 0 ? (
                  <Empty title="Nothing needs attention">Nothing is unhealthy, at its ceiling or waiting on a person.</Empty>
                ) : (
                  <ul className="attention">
                    {causes.map((c) => (
                      <CauseRow key={c.id} cause={c} />
                    ))}
                  </ul>
                )}
                {asks && <AskThePlane />}
              </div>

              <Region>The fleet in one table</Region>
              {overview.profiles.length === 0 ? (
                <Empty title="No profile you can see">A platform admin makes a profile, and grants it to a team.</Empty>
              ) : (
                <Fleet profiles={overview.profiles} channels={channels} teams={teams} platform={platform} />
              )}

              <Region>What changed</Region>
              {changes === null ? (
                <p className="hint">The audit could not be read.</p>
              ) : changes.length === 0 ? (
                <Empty title="Nothing changed lately">No publish, grant, profile or setting change is among the newest rows of the audit.</Empty>
              ) : (
                <ul className="changes">
                  {changes.map((r, i) => {
                    const where = changedWhere(r, platform);
                    return (
                      <li key={`${r.occurred_at}:${r.action}:${r.subject_id ?? ""}:${i}`}>
                        <span className="mono nowrap">{when(r.occurred_at)}</span>
                        <span>
                          <span title={r.actor}>{nameOrSubject(r.actor, r.actor_name)}</span> <code>{r.action}</code>
                          {r.subject_id && (
                            <>
                              {" on "}
                              <code>{r.subject_id}</code>
                            </>
                          )}
                        </span>
                        {where ? <a href={where}>{changedAction(r)}</a> : <span className="muted">—</span>}
                      </li>
                    );
                  })}
                </ul>
              )}
              <p className="changes-foot hint">
                <a href={href({ page: "audit" })}>Audit</a> has every row, with what moved.
              </p>

              <Fold summary={`Spend per team · ${count(overview.teams.length, "team")}`}>
                {overview.teams.length === 0 ? (
                  <Empty title="No team you can see">A platform admin enables a group as a team on the Teams screen.</Empty>
                ) : (
                  <div className="scroll">
                    <table>
                      <thead>
                        <tr>
                          <th>Team</th>
                          <th>Against its budget</th>
                          <th className="num">Reserved</th>
                        </tr>
                      </thead>
                      <tbody>
                        {overview.teams.map((t) => (
                          <tr key={t.name}>
                            <td>
                              <a href={href({ page: "teams", team: t.name, tab: "limits" })}>{t.name}</a>
                            </td>
                            <td>
                              <Spend team={t} />
                              {t.unpriced_calls ? <span className="hint"> · {count(t.unpriced_calls, "call")} unpriced</span> : null}
                            </td>
                            <td className="num">{moneyWords(t.reserved_micros)}</td>
                          </tr>
                        ))}
                      </tbody>
                    </table>
                  </div>
                )}
              </Fold>

              {overview.openbao && <KeyManager check={overview.openbao} />}
            </>
          );
        }}
      </Loaded>
    </div>
  );
}

/** One cause's row: its state and name with how many, the sentence, the things folded under it where there are several, and the one link. */
function CauseRow({ cause }: { cause: Cause }): JSX.Element {
  const s = STATES[cause.state];
  const one = cause.items.length === 1 ? cause.items[0]! : null;
  const where = one ? one.where : cause.where;
  const action = one ? one.action : cause.action;
  return (
    <li className={`cause ${cause.id}`}>
      <Status kind={s.kind} glyph={s.glyph}>
        {cause.label}
        {cause.n > 1 ? ` · ${cause.n}` : ""}
      </Status>
      <div className="what">
        <span>{one ? one.what : cause.summary}</span>
        {!one && (
          <Fold summary={`The ${count(cause.items.length, CAUSES[cause.id].unit)}`}>
            <ul className="plain">
              {cause.items.map((item) => (
                <li key={item.what}>
                  <span>{item.what}</span>
                  {item.where ? <a href={item.where}>{item.action}</a> : <span className="muted">{item.action}</span>}
                </li>
              ))}
            </ul>
          </Fold>
        )}
      </div>
      {where ? <a href={where}>{action}</a> : <span className="muted">{action}</span>}
    </li>
  );
}

/** The fleet, a row per profile: profile, toolkit and whether the pods have it, pods, sessions, teams. */
function Fleet({ profiles, channels, teams, platform }: { profiles: AdminProfile[]; channels: BundleChannel[] | null; teams: AdminTeam[] | null; platform: boolean }): JSX.Element {
  const granted = new Map<string, string[]>();
  for (const t of teams ?? []) for (const g of t.grants) granted.set(g.profile, [...(granted.get(g.profile) ?? []), t.name]);
  return (
    <div className="scroll">
      <table className="fleet">
        <thead>
          <tr>
            <th>Profile</th>
            <th>Toolkit</th>
            <th>Pods</th>
            <th>Sessions</th>
            <th>Teams</th>
          </tr>
        </thead>
        <tbody>
          {profiles.map((p) => {
            const s = STATES[profileState(p)];
            const live = livePods(p);
            const healthy = live.filter((pod) => podState(pod) === "healthy").length;
            const channel = p.bundle_channel ?? p.channel;
            const current = channel ? (channels?.find((c) => c.channel === channel)?.current ?? null) : null;
            const stale = podsBehind(p, channels);
            const names = granted.get(p.name) ?? [];
            return (
              <tr key={p.name}>
                <td>{platform ? <a href={href({ page: "profiles", path: [p.name] })}>{p.name}</a> : p.name}</td>
                <td>
                  {channel ? (
                    <>
                      <a href={href({ page: "bundles", path: [channel] })}>
                        {channel}
                        {current ? ` v${current.version}` : ""}
                      </a>
                      {current && live.length > 0 && <span className={stale.length === 0 ? "muted" : "hint"}> · {stale.length === 0 ? "current" : `${count(stale.length, "pod")} behind`}</span>}
                    </>
                  ) : (
                    <span className="muted">—</span>
                  )}
                </td>
                <td>
                  {live.length === 0 && !p.replicas ? (
                    <span className="muted">idle</span>
                  ) : (
                    <>
                      <Status kind={s.kind} glyph={s.glyph}>
                        {healthy} of {live.length}
                      </Status>
                      <span className="hint">
                        {" "}
                        {s.word}
                        {p.replicas !== null && live.length !== p.replicas ? `, asked for ${p.replicas}` : ""}
                      </span>
                    </>
                  )}
                </td>
                <td>
                  {p.active_sessions} active · {count(p.capacity, "place")}
                </td>
                <td>{names.length === 0 ? <span className="muted">none</span> : names.join(", ")}</td>
              </tr>
            );
          })}
        </tbody>
      </table>
    </div>
  );
}

/**
 * What the plane's OpenBao role may do, grant by grant, as the plane found it look-only,
 * behind a fold that is open while a grant is missing. The plane cannot grant itself any of
 * these, so one it lacks comes with the lines an OpenBao administrator runs, written with
 * this deployment's names.
 */
function KeyManager({ check }: { check: OpenBaoCheck }): JSX.Element {
  return (
    <section aria-label="Key manager">
      <Fold summary="Key manager · what the plane's OpenBao role may do" open={!check.ok}>
        {check.error ? (
          <>
            <Checks checks={[{ name: "OpenBao", ok: false, detail: `The plane could not check: ${check.error}` }]} />
            {check.fix && <pre className="mono manifest">{check.fix}</pre>}
          </>
        ) : (
          <>
            <Checks checks={check.grants.map((g) => ({ name: g.required ? g.policy : `${g.policy} (optional)`, ok: g.ok, detail: g.detail }))} />
            {check.grants
              .filter((g) => !g.ok && g.fix)
              .map((g) => (
                <div key={g.id}>
                  <p className="hint">To grant {g.policy}, an OpenBao administrator runs:</p>
                  <pre className="mono manifest">{g.fix}</pre>
                </div>
              ))}
          </>
        )}
      </Fold>
    </section>
  );
}

/**
 * A pod's state. Silence is unknown, not broken: a pod that has never reported may be
 * starting, and calling it broken cries wolf in a partition.
 */
function podState(pod: AdminPod): State {
  if (pod.draining) return "draining";
  if (!pod.healthy) return pod.last_seen_at ? "broken" : "unknown";
  return "healthy";
}

/** A profile's pods but the ones a scale-down removed, which the plane forgets on its own and are nobody's to look at. */
function livePods(profile: AdminProfile): AdminPod[] {
  return profile.pods.filter((p) => !p.gone);
}

/** The profile's live pods whose toolkit is not the channel's current one; none where the channel's current version is not known. */
function podsBehind(profile: AdminProfile, channels: BundleChannel[] | null): AdminPod[] {
  const channel = profile.bundle_channel ?? profile.channel;
  const current = channel ? channels?.find((c) => c.channel === channel)?.current : null;
  if (!current) return [];
  return livePods(profile).filter((pod) => pod.bundle_hash !== null && pod.bundle_hash !== current.hash);
}

export function profileState(profile: AdminProfile): State {
  const pods = livePods(profile);
  if (profile.replicas !== null && pods.length < profile.replicas) return "degraded";
  if (pods.length === 0) return "unknown";
  return pods.map(podState).sort((a, b) => STATES[a].rank - STATES[b].rank)[0] ?? "healthy";
}

/** The things that need attention as causes, worst first: one row per cause, the things under it. */
function grouped(items: Item[], platform: boolean): Cause[] {
  const causes: Cause[] = [];
  for (const id of CAUSE_ORDER) {
    const its = items.filter((i) => i.cause === id);
    if (its.length === 0) continue;
    const state = its.map((i) => i.state).sort((a, b) => STATES[a].rank - STATES[b].rank)[0]!;
    const n = its.reduce((sum, i) => sum + (i.n ?? 1), 0);
    const spec = CAUSES[id];
    const where = spec.where(platform);
    causes.push({ id, state, label: spec.label, n, items: its, summary: spec.summary(its, its.length), ...(where ? { where } : {}), action: spec.action(platform) });
  }
  return causes.sort((a, b) => STATES[a.state].rank - STATES[b.state].rank);
}

// A pod is looked at where its pods are, which is a platform admin's area; a team admin is
// sent to the profile instead.
function attention(overview: FleetOverview, unread: number, platform: boolean, clients: ClientVersions | null, proposed = 0): Item[] {
  const items: Item[] = [];
  for (const profile of overview.profiles) {
    const workers = platform ? href({ page: "pods" }) : href({ page: "profiles", path: [profile.name] });
    for (const pod of livePods(profile)) {
      const state = podState(pod);
      if (state === "healthy") continue;
      const what =
        state === "unknown"
          ? `${pod.pod} on ${profile.name} has never reported. It may be starting, or it may not be there.`
          : state === "broken"
            ? `${pod.pod} on ${profile.name} reported that it is not healthy.`
            : `${pod.pod} on ${profile.name} is draining: ${count(pod.active_sessions, "session")} still on it.`;
      items.push({ cause: "pods", state, what, where: workers, action: `Look at ${profile.name}` });
    }
    if (profile.replicas !== null && livePods(profile).length < profile.replicas) {
      items.push({
        cause: "degraded",
        state: "degraded",
        what: `${profile.name} asked for ${count(profile.replicas, "pod")} and has ${livePods(profile).length}.`,
        where: workers,
        action: `Look at ${profile.name}`,
      });
    }
    // A Secret its pods mount that its namespace has no copy of: the operator says which,
    // where it looked, and the line that lets it copy one kept beside the plane.
    const secrets = held(profile, "SecretMissing");
    if (secrets) {
      items.push({ cause: "secrets", state: "broken", what: `${profile.name}: ${secrets}.`, where: workers, action: `Look at ${profile.name}` });
    }
  }
  // Whether the ingress controller may reach a worker is the cluster's, not a profile's, so
  // it is one line however many profiles report it, with the `kubectl label` line in it.
  const ingress = new Set(overview.profiles.map((p) => held(p, "IngressNamespaceMissing")).filter((m): m is string => !!m));
  for (const what of ingress) {
    items.push({ cause: "ingress", state: "broken", what: `${what}.`, action: "kubectl, outside the console" });
  }
  for (const team of overview.teams) {
    const state = budgetState(team);
    if (state === "healthy") continue;
    items.push({ cause: state === "over" ? "over" : "near", state, what: budgetWords(state, team), where: href({ page: "teams", team: team.name, tab: "limits" }), action: `${team.name}'s limits` });
  }
  // A call nobody priced is counted as free against every budget, so a team whose model has
  // no price looks as if it spent nothing; the price is set on a profile.
  for (const team of overview.teams) {
    const calls = team.unpriced_calls ?? 0;
    if (calls === 0) continue;
    items.push({
      cause: "unpriced",
      state: "unpriced",
      what: `${count(calls, "call")} of ${team.name}'s this period had no price, and its budget counts ${calls === 1 ? "it" : "them"} as free: set llm.prices on the profile, or let the gateway report the cost.`,
      where: href({ page: "profiles" }),
      action: "Profiles",
      n: calls,
    });
  }
  // A grant the plane's OpenBao role lacks breaks what it is for until an administrator adds it.
  if (overview.openbao?.error) {
    items.push({ cause: "openbao", state: "broken", what: `The plane could not check its OpenBao role: ${overview.openbao.error}`, action: "Key manager, below" });
  }
  for (const grant of overview.openbao?.grants ?? []) {
    if (grant.ok || !grant.required) continue;
    items.push({ cause: "openbao", state: "broken", what: grant.detail, action: "The lines that grant it are below" });
  }
  if (unread > 0) {
    items.push({
      cause: "runs",
      state: "waiting",
      what: `${count(unread, "session")} an unattended run started ${unread === 1 ? "is" : "are"} waiting for a person to look at ${unread === 1 ? "it" : "them"}.`,
      where: href({ page: "runs" }),
      action: "Runs and review",
      n: unread,
    });
  }
  // An entry an agent proposed for a team's or the organisation's memory is in no session's
  // until somebody who may change that level accepts it.
  if (proposed > 0) {
    items.push({
      cause: "proposals",
      state: "waiting",
      what: `${count(proposed, "memory proposal")} from agents ${proposed === 1 ? "is" : "are"} waiting for you to accept or decline.`,
      where: href({ page: "memory" }),
      action: "Memory",
      n: proposed,
    });
  }
  const fleet = Object.values(clients?.fleet ?? {});
  const behind = fleet.reduce((n, f) => n + f.behind + f.refused, 0);
  if (behind > 0) {
    const refused = fleet.reduce((n, f) => n + f.refused, 0);
    items.push({
      cause: "clients",
      state: "behind",
      what: `${count(behind, "client")} behind the recommended version${refused > 0 ? `, ${refused} of them refused when ${refused === 1 ? "it next connects" : "they next connect"}` : ""}.`,
      where: href({ page: "clients" }),
      action: "Client versions",
      n: behind,
    });
  }
  return items.sort((a, b) => STATES[a.state].rank - STATES[b.state].rank);
}

/** The message of a condition the operator reports as holding on a profile, or null. */
function held(profile: AdminProfile, type: string): string | null {
  const condition = (profile.conditions ?? []).find((c) => c.type === type && c.status === "True");
  return condition ? (condition.message ?? type) : null;
}

function budgetState(team: TeamSpend): State {
  if (!team.budget_micros || team.budget_micros <= 0) return "healthy";
  const committed = team.spent_micros + team.reserved_micros;
  if (committed >= team.budget_micros) return "over";
  return committed / team.budget_micros >= NEAR_BUDGET ? "near" : "healthy";
}

// Only a monthly ceiling turns over, on the 1st in UTC; any other is lifted only by raising it.
function budgetWords(state: State, team: TeamSpend): string {
  const monthly = team.budget_period === "monthly";
  if (state === "over") {
    return monthly
      ? `${team.name} is at its monthly ceiling. New sessions are refused until it is raised or the month turns over, on the 1st (UTC).`
      : `${team.name} is at its ceiling, which never turns over. New sessions are refused until it is raised.`;
  }
  const percent = Math.round(((team.spent_micros + team.reserved_micros) / (team.budget_micros ?? 1)) * 100);
  return `${team.name} has spent ${percent}% of its ${monthly ? "monthly " : ""}budget.`;
}

// -- what changed ----------------------------------------------------------------------------

/** The kinds of audit row the first screen shows: what somebody set up or granted, never a read, a call or a session's own doing. */
const CHANGE_PREFIXES = ["bundle.", "profile.", "team.", "setting.", "clients.", "trigger.", "provider.", "scim.", "news.", "principal.", "host.", "pod.", "memory.put", "memory.rollback", "memory.accept", "memory.decline"];

function matters(row: AuditRow): boolean {
  if (row.action.endsWith(".read") || row.action.endsWith(".preview")) return false;
  return CHANGE_PREFIXES.some((p) => row.action.startsWith(p));
}

/** The page that shows what a row changed, by what the row is about; none where this role has no page for it. */
function changedWhere(row: AuditRow, platform: boolean): string | null {
  const id = row.subject_id;
  const to = (route: Route) => href(route);
  switch (row.subject_kind) {
    case "bundle":
      return id ? to({ page: "bundles", path: [id] }) : to({ page: "bundles" });
    case "profile":
      return id && platform ? to({ page: "profiles", path: [id] }) : to({ page: "profiles" });
    case "team":
      return id ? to({ page: "teams", team: id, tab: row.action === "team.grant" || row.action === "team.revoke" ? "access" : "members" }) : to({ page: "teams" });
    case "setting":
      return to({ page: "policy" });
    case "clients":
      return to({ page: "clients" });
    case "trigger":
      return to({ page: "triggers" });
    case "provider":
    case "scim":
      return platform ? to({ page: "signin" }) : null;
    case "news":
      return platform ? to({ page: "news" }) : null;
    case "principal":
      return to({ page: "identity" });
    case "host":
      return platform ? to({ page: "hosts" }) : null;
    case "pod":
      return platform ? to({ page: "pods" }) : null;
    case "memory":
      return to({ page: "memory" });
    default:
      return null;
  }
}

/** The link's words for a row: the area the change is read on. */
function changedAction(row: AuditRow): ReactNode {
  const words: Record<string, string> = {
    bundle: "Toolkits",
    profile: "Profiles",
    team: "Teams",
    setting: "Policy and settings",
    clients: "Client versions",
    trigger: "Triggers",
    provider: "Sign-in",
    scim: "Sign-in",
    news: "News",
    principal: "Identity",
    host: "Provisioners and hosts",
    pod: "Pods",
    memory: "Memory",
  };
  return words[row.subject_kind ?? ""] ?? "See it";
}
