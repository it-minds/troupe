// Profiles: the list, a profile read whole, and the editor.
//
// The list says, per profile, how its pods are doing, which image it runs and which teams
// may use it. A profile's page reads every field of its spec: what the editor has fields
// for, what it has none for (identities at MCP servers, the GitHub permissions its
// sessions' token is granted, model prices, a server's credential settings) and anything
// the resource gains that this console has never heard of, which is listed as it is rather
// than left out. The fix loop's policy on GitHub (public repositories, the paths a push
// never carries, its caps) has fields of its own.
//
// The editor offers the provider types and size classes the plane lists
// (`admin.profile.choices`), the protocol's one list, rather than free text.
//
// The editor writes the paths it has fields for and nothing else. `admin.profile.put`
// replaces the spec with what it is sent, so on load the editor keeps the spec without its
// own paths and without what the plane writes, and a save sends that back with the form
// merged over it, key by key; an MCP server row the form shows is merged over the row it
// was loaded as. A field this console does not know is therefore carried through a save
// exactly as it was. What the plane writes itself (replicas, sessions per pod, resources,
// the teams, the image's resolution) is never sent: the plane refuses it.
//
// A change, a new profile and a deletion are each previewed (the plane's own diff and what
// the cluster policy makes of it), confirmed (a deletion by typing the profile's name) and
// shown as the audit recorded it. On a plane in `gitops` mode a repository holds the
// profiles: they are shown locked, with where they come from, and nothing offers a write.
//
// A team admin is shown the profiles their teams are granted, as `admin.profiles.list`
// answers them; a profile's spec is a platform admin's to read and change.
//
// A profile may extend one other. Its page reads the profile in effect, which is what its
// pods run, and lists each field with the profile it came from (`admin.profile.get` with
// `effective`). Its editor loads and sends what the profile wrote itself, so a save keeps
// following the parent; a field left empty there is the parent's. A change to a parent is
// previewed in every profile that extends it before it is applied.
//
// A profile may carry a monthly budget, what its sessions may spend in a calendar month
// (UTC). Its page says the one in effect, whose it is and what is spent; the editor sets
// it in dollars, through the same preview, confirmation and audit as any other field. A
// profile that extends another can only lower its parent's, and the plane says so if not.
// The page also lists the toolkit its pods load, each agent, skill and server with the
// profile whose channel gave it: for a profile on a channel of its own below a parent on
// another, the one the plane composes from both.
//
// A profile may carry per-tool permission rules (`spec.permissions`: deny, ask and allow),
// which every session on it runs under beside the organisation's and a person's own, the
// strictest holding. The editor edits them as the organisation's are edited, a tool and a
// pattern checked as typed by the plane's reading, and sends only the lists that hold a
// rule. A profile that extends another has its parent's rules and adds its own: its editor
// edits only what it wrote, and its page says which profile each rule in effect came from.
//
// Under its pods, how they were used over the last day, week or thirty days, from the
// plane's record of a row a minute (`FleetUse`).
//
// A profile applied to the cluster directly has no row on the plane, and its sessions run
// on it all the same. The plane lists it and reads it from its resource (`source:
// "resource"`): its page says so, reads its spec as any other's, says "not kept" where a
// row alone would say something (its class, its count, its ceiling, its channel, its
// budget), and offers no change, since it is changed where it was applied.

import { useState } from "react";
import type { JSX, ReactNode } from "react";
import { RULE_ACTIONS, ceilingAboveWords, moneyWords, unpricedWords } from "@troupe/client";
import type { AdminProfile, AdminSessionRow, AdminTeam, AuditRow, BundleSummary, EffectiveBundle, EffectiveProfile, ProfileBelow, ProfileDetail, ProfilePreview, ProfileView, ProfileWrite, ProviderTypeChoice, RuleAction } from "@troupe/client";
import { TOOLKIT_ABOUT } from "../nav";
import { href, useRoute } from "../route";
import type { Route } from "../route";
import { describeError, recorded, show, useConsole, useLoad } from "../console";
import type { Load } from "../console";
import { AuditNote, DetailList, Diff, Empty, Field, Fields, GitopsProblem, Loaded, Locked, Preview, Region, Status, count, linesOf, modeOf, useChange, when } from "./bits";
import type { DiffLine, Done } from "./bits";
import { ChainStrip, ProvenanceTag } from "./access";
import type { ChainStep } from "./access";
import { AnswerTile, Fold, Problems, ProvenanceLegend, Tabs, Tiles, tabOf } from "./layered";
import type { Problem } from "./layered";
import { FleetUse } from "./FleetUse";
import { GitHubTable, HarnessToolsTable, LimitsTable, MemberAgentsTable, MemberFunctionsTable, MemberModelTable, MemberResourceNote, MemberRulesTable, MemberServersTable, SwitchesTable, harnessToolsWords, useMemberView } from "./MemberView";
import { MemoryEditor } from "./Memory";
import { ProfileAgentsList } from "./ProfileAgents";
import { ToolCall } from "./ToolCall";
import { STATES, profileState } from "./Overview";
import { RuleListsEditor, draftInvalid, draftOfRules, listsIn, ruleSetOf, rulesIn, rulesOfDraft } from "./RuleLists";
import type { ActionWords, RuleDraft, RuleLists } from "./RuleLists";

/** Which teams are granted each profile, from the teams this person may see. */
function grantedTo(teams: AdminTeam[]): Map<string, string[]> {
  const out = new Map<string, string[]>();
  for (const t of teams) for (const g of t.grants) out.set(g.profile, [...(out.get(g.profile) ?? []), t.name]);
  return out;
}

function gitopsOf(p: AdminProfile): ProfileDetail["gitops"] {
  return (p["gitops"] ?? null) as ProfileDetail["gitops"];
}

/** Whether the plane read it from its WorkerProfile, having no row for it. */
function fromCluster(p: { source?: string }): boolean {
  return p.source === "resource";
}

/** Said where a row alone would say something, of a profile read from its resource. */
const NOT_KEPT = "not kept: the plane has no row for it";

// -- the list ----------------------------------------------------------------------------

export function Profiles(): JSX.Element {
  const { admin, role } = useConsole();
  const platform = role === "platform_admin";
  const [load, reload] = useLoad(() => Promise.all([admin.profiles(), admin.teams(), admin.provisioningMode().catch(() => null)]), [admin]);
  const [creating, setCreating] = useState(false);
  const { done, apply } = useChange(reload);

  return (
    <div className="page">
      <Loaded load={load} what="the profiles" retry={reload}>
        {([profiles, teams, mode]) => {
          const locked = modeOf(mode) === "gitops";
          const granted = grantedTo(teams);
          const source = profiles.map((p) => gitopsOf(p)?.source).find(Boolean);
          return (
            <>
              <p className="lead">
                {platform
                  ? "A profile is a named answer to what an agent of its kind may reach: its image, its model, its egress and its MCP servers. Pods are pooled per profile, and a team uses one once it is granted it."
                  : "The profiles your teams are granted, and how their pods are doing. A profile's settings are a platform admin's to read and change."}
              </p>
              {locked && <Locked things="profiles" source={source} />}
              {done && <AuditNote action={done.action} subject={done.subject} detail={done.detail} />}
              {profiles.length === 0 ? (
                <Empty title={platform ? "No profile yet" : "No profile granted to your teams"}>
                  {platform ? (locked ? "A profile is a manifest in the repository; the plane lists it here once it is in the cluster." : "Make one below.") : "A platform admin grants a team a profile."}
                </Empty>
              ) : (
                <div className="scroll">
                  <table className="profiles">
                    <thead>
                      <tr>
                        <th>Profile</th>
                        <th>State</th>
                        <th className="num">Pods</th>
                        <th>Image</th>
                        <th>Size</th>
                        <th>Channel</th>
                        <th>Teams</th>
                      </tr>
                    </thead>
                    <tbody>
                      {profiles.map((p) => {
                        const s = STATES[profileState(p)];
                        const g = gitopsOf(p);
                        return (
                          <tr key={p.name}>
                            <td>
                              {platform ? <a href={href({ page: "profiles", path: [p.name] })}>{p.name}</a> : p.name}
                              {typeof p.extends === "string" && <span className="hint"> extends {p.extends}</span>}
                              {fromCluster(p) && <span className="hint"> read from the cluster</span>}
                            </td>
                            <td>
                              <Status kind={s.kind} glyph={s.glyph}>
                                {s.word}
                              </Status>
                              {g?.problem && (
                                <>
                                  {" "}
                                  <Status kind={g.problem === "refused" ? "denied" : "waiting"} glyph={g.problem === "refused" ? "✕" : "◆"}>
                                    {g.problem.replace("_", " ")}
                                  </Status>
                                </>
                              )}
                            </td>
                            <td className="num">
                              {p.pods.length} / {p.replicas ?? "—"}
                            </td>
                            <td className="mono">{p.image ?? <span className="muted">{String(p["provisioner"] ?? "none")}</span>}</td>
                            <td>{show(p["size_class"])}</td>
                            <td>{p.channel ? <a href={href({ page: "bundles", path: [p.channel] })}>{p.channel}</a> : "—"}</td>
                            <td>{(granted.get(p.name) ?? []).join(", ") || <span className="muted">none</span>}</td>
                          </tr>
                        );
                      })}
                    </tbody>
                  </table>
                </div>
              )}
              {platform && !locked && !creating && (
                <button type="button" onClick={() => setCreating(true)}>
                  New profile
                </button>
              )}
              {creating && (
                <ProfileEditor
                  detail={null}
                  names={profiles.map((p) => p.name)}
                  onCancel={() => setCreating(false)}
                  onConfirm={async (draft) => {
                    await apply("profile.put", draft.name, () => admin.putProfile(draft), `${draft.name} is a profile. Grant it to a team on the team's Access tab.`, (a) => (a as { changes?: Record<string, unknown> }).changes);
                    setCreating(false);
                  }}
                />
              )}
            </>
          );
        }}
      </Loaded>
    </div>
  );
}

// -- a profile ---------------------------------------------------------------------------

/** The tabs of a profile's page, in their order; the first is the address without one. */
const PROFILE_TABS = ["overview", "access", "agents", "runtime", "usage", "history"] as const;
type ProfileTab = (typeof PROFILE_TABS)[number];

const TAB_WORDS: Record<ProfileTab, string> = {
  overview: "Overview",
  access: "Access",
  agents: "Agents and skills",
  runtime: "Runtime",
  usage: "Usage",
  history: "History",
};

const PROFILES_ROUTE: Route = { page: "profiles" };

/** The address of a profile's tab: the profile alone for the first, the tab after it for the rest. */
function tabHref(name: string, tab: ProfileTab): string {
  return href({ page: "profiles", path: tab === "overview" ? [name] : [name, tab] });
}

/** What a profile is, under its name: the object sentence every profile's page opens with. */
const PROFILE_SENTENCE = "A kind of worker: where it runs, as whom, under which rules. Its agents and tools come from its toolkit.";

/**
 * What the page reads once and every tab draws from: the profile as its pods run it (the
 * spec in effect for one that extends another), what it extends, what only a row keeps,
 * and the toolkit version the page was read against, as a tag's words.
 */
interface Facts {
  name: string;
  detail: ProfileDetail;
  p: ProfileDetail["profile"];
  spec: Record<string, unknown>;
  parent: string | null;
  effective: EffectiveProfile | null;
  notKept: Set<string>;
  resource: boolean;
  granted: string[];
  /** `toolkit v2`; null where nothing is published on its channel, or no channel is kept. */
  toolkit: string | null;
  /** The source tag of a spec path: `set here`, `from <parent>` where the profile it extends set it, `default` where nothing did. */
  sourceOf(path: string): string;
}

function factsOf(name: string, detail: ProfileDetail, granted: string[]): Facts {
  const p = detail.profile;
  const parent = detail.written?.extends ?? (typeof p.extends === "string" ? p.extends : null);
  const effective = detail.effective ?? null;
  // What its pods run: for a profile that extends another, the spec in effect rather than
  // the part of it the profile wrote itself.
  const spec = (parent && effective?.profile ? (effective.profile["spec"] as Record<string, unknown> | undefined) : null) ?? detail.spec ?? {};
  const notKept = new Set(detail.not_kept ?? []);
  const published = detail.bundle?.published;
  const fromOf = (path: string): string | null => (parent ? (effective?.fields.find((f) => f.path === path)?.from ?? null) : null);
  return {
    name,
    detail,
    p,
    spec,
    parent,
    effective,
    notKept,
    resource: fromCluster(detail),
    granted,
    toolkit: !notKept.has("channel") && typeof published === "number" ? `toolkit v${published}` : null,
    sourceOf(path) {
      if (at(spec, path) === undefined) return "default";
      const from = fromOf(`spec.${path}`);
      return from && from !== name ? `from ${from}` : "set here";
    },
  };
}

/** A value with the tag that says where it was read from. */
const tagged = (value: ReactNode, source: string): JSX.Element => (
  <>
    {value} <ProvenanceTag source={source} />
  </>
);

/** A profile's sessions by state, for the chain strip; null where the list could not be read. */
function sessionCounts(rows: AdminSessionRow[] | null): { active: number; asleep: number } | null {
  if (!rows) return null;
  return { active: rows.filter((s) => s.state === "active").length, asleep: rows.filter((s) => s.state === "dormant").length };
}

/** The MCP servers a profile's sessions have: its own, written in its spec, and its toolkit's. */
function serversOf(f: Facts): { own: string[]; toolkit: string[] } {
  const own = ((Array.isArray(f.spec["mcpServers"]) ? f.spec["mcpServers"] : []) as Array<Record<string, unknown>>).map((s) => String(s["name"] ?? "")).filter(Boolean);
  const toolkit = (f.effective?.bundle?.entries ?? []).filter((e) => e.kind === "mcp_servers" && !own.includes(e.name)).map((e) => e.name);
  return { own, toolkit };
}

/** The gitops chip in the head: the repository holds the profile, at the generation the plane read; a link where the source is one. */
function GitopsChip({ gitops }: { gitops: ProfileDetail["gitops"] }): JSX.Element {
  const generation = gitops?.generation;
  const words = `Held in a repository${generation !== null && generation !== undefined ? ` · generation ${generation}` : ""}`;
  const source = gitops?.source ?? null;
  const title = source ? `Read from ${source}: a change to it is a commit there.` : "A repository holds it: a change to it is a commit there.";
  const link = source && /^https?:\/\/\S{1,2048}$/.test(source) ? source : null;
  const inner = (
    <>
      <span aria-hidden="true">◆</span> {words}
    </>
  );
  return link ? (
    <a className="status chip dormant" href={link} title={title} target="_blank" rel="noopener noreferrer">
      {inner}
    </a>
  ) : (
    <span className="status chip dormant" title={title}>
      {inner}
    </span>
  );
}

/** The problems the page puts before its tiles, each with the tab that holds its fix. */
function problemsOf(f: Facts): Problem[] {
  const { name, detail, p } = f;
  const out: Problem[] = [];
  const unpriced = unpricedWords(detail.budget?.unpriced);
  if (unpriced) {
    out.push({
      text: (
        <>
          <Status kind={STATES.unpriced.kind} glyph={STATES.unpriced.glyph}>
            {STATES.unpriced.word}
          </Status>{" "}
          {unpriced}
        </>
      ),
      href: tabHref(name, "usage"),
      fix: "See its usage",
    });
  }
  const bundle = detail.bundle;
  if (bundle && bundle["adopted?"] === false && typeof bundle.published === "number") {
    const stale = Array.isArray(bundle.stale) ? bundle.stale.length : 0;
    out.push({ text: `${count(stale, "pod is", "pods are")} not on v${bundle.published} yet: sessions landing there are offered an older tool list until ${stale === 1 ? "it loads" : "they load"} the version the plane sent.`, href: tabHref(name, "runtime"), fix: "See the pods" });
  }
  const verdict = detail.policy;
  if (verdict && !verdict["allowed?"]) {
    out.push({ text: `The cluster policy refuses it: ${count(verdict.violations.length, "violation")}.`, href: tabHref(name, "runtime"), fix: "See the checks" });
  }
  for (const w of detail.identity_problems) out.push({ text: w, href: tabHref(name, "access"), fix: "See the servers" });
  for (const w of f.effective?.problems ?? []) out.push({ text: w });
  for (const w of f.effective?.bundle?.problems ?? []) out.push({ text: w, href: tabHref(name, "agents"), fix: "See the toolkit" });
  const missing = (p["missing_guarantees"] ?? []) as string[];
  if (missing.length > 0) out.push({ text: `Made without ${missing.join(", ")}.`, href: tabHref(name, "runtime"), fix: "See the runtime" });
  const broken = p.pods.filter((pod) => !pod.healthy && !pod.draining && pod.last_seen_at).length;
  if (broken > 0) out.push({ text: `${count(broken, "pod is", "pods are")} broken.`, href: tabHref(name, "runtime"), fix: "See the pods" });
  return out;
}

export function Profile({ name }: { name: string }): JSX.Element {
  const { admin, me, notify, role } = useConsole();
  const route = useRoute(PROFILES_ROUTE);
  const tab = tabOf(PROFILE_TABS, route.path?.[1]);
  const platform = role === "platform_admin";
  const [load, reload] = useLoad(
    () => Promise.all([admin.profile(name, { effective: true }), admin.teams(), admin.provisioningMode().catch(() => null), admin.sessions({ profile: name }).catch(() => null)]),
    [admin, name],
  );
  const [view, reloadView] = useMemberView(name);
  const [editing, setEditing] = useState(false);
  const [deleting, setDeleting] = useState(false);
  const [done, setDone] = useState<Done | null>(null);
  const [gone, setGone] = useState<Done | null>(null);

  if (gone) {
    // The profile is gone, so its page is not read again: what was done stays on the screen.
    return (
      <div className="page">
        <AuditNote action={gone.action} subject={gone.subject} detail={gone.detail} />
        <p>
          {name} is no longer a profile. <a href={href({ page: "profiles" })}>All profiles</a>
        </p>
      </div>
    );
  }

  return (
    <div className="page profile-page">
      <Loaded load={load} what={`profile ${name}`} retry={reload}>
        {([detail, teams, mode, sessionRows]) => {
          const p = detail.profile;
          const locked = modeOf(mode) === "gitops";
          const granted = grantedTo(teams).get(name) ?? [];
          const s = STATES[profileState(p)];
          const f = factsOf(name, detail, granted);
          const resource = f.resource;
          const deletable = !resource && (!locked || detail.gitops?.problem === "missing");
          const busy = editing || deleting;
          const bundle = detail.bundle;
          const channel = f.notKept.has("channel") ? null : String(f.spec["configBundleChannel"] ?? bundle?.channel ?? "stable");
          const sessions = sessionCounts(sessionRows);
          const stale = Array.isArray(bundle?.stale) ? bundle.stale.length : 0;
          const steps: ChainStep[] = [
            {
              label: "Granted to",
              value: granted.length ? granted.join(", ") : "no team",
              href: granted.length === 1 ? href({ page: "teams", team: granted[0]!, tab: "access" }) : href({ page: "teams" }),
              title: "The teams whose people may start a session on it",
            },
            {
              label: "Profile",
              value: (
                <Status kind={s.kind} glyph={s.glyph}>
                  {s.word}
                </Status>
              ),
              title: name,
              ...(resource ? { note: "read from the cluster" } : {}),
            },
            {
              label: "Toolkit",
              value: channel === null ? NOT_KEPT : typeof bundle?.published === "number" ? `${channel} v${bundle.published}` : `${channel} · nothing published`,
              href: channel === null ? null : href({ page: "bundles", path: typeof bundle?.published === "number" ? [channel, String(bundle.published)] : [channel] }),
              title: TOOLKIT_ABOUT,
              ...(f.effective?.bundle?.composed ? { note: "composed with what it extends" } : {}),
            },
            {
              label: "Pods",
              value: resource ? `${count(p.pods.length, "pod")} reporting` : `${p.pods.length} of ${count(p.replicas ?? 0, "pod")}`,
              href: tabHref(name, "runtime"),
              title: "The pods the plane runs it on now",
              ...(typeof bundle?.published === "number" && bundle["adopted?"] === true
                ? { note: `all on v${bundle.published}` }
                : typeof bundle?.published === "number" && bundle["adopted?"] === false
                  ? { note: `${stale} behind` }
                  : {}),
            },
            {
              label: "Sessions",
              value: sessions ? `${sessions.active} active · ${sessions.asleep} asleep` : "not read",
              href: href({ page: "sessions" }),
              title: "Its sessions, as the plane lists them",
            },
          ];
          return (
            <>
              <div className="profile-head">
                <p className="lead">{PROFILE_SENTENCE}</p>
                <div className="team-meta">
                  <span>
                    <Status kind={s.kind} glyph={s.glyph}>
                      {s.word}
                    </Status>{" "}
                    · {resource ? `${count(p.pods.length, "pod")} reporting` : `${p.pods.length} of ${count(p.replicas ?? 0, "pod")}`} · {granted.length ? `granted to ${granted.join(", ")}` : "granted to no team"} ·{" "}
                    <a href={href({ page: "profiles" })}>All profiles</a>
                  </span>
                  {locked && <GitopsChip gitops={detail.gitops} />}
                  {!busy && !locked && !resource && (
                    <span className="head-actions">
                      <button type="button" onClick={() => setEditing(true)}>
                        Change {name}
                      </button>
                      <button type="button" className="danger" onClick={() => setDeleting(true)}>
                        Delete {name}
                      </button>
                    </span>
                  )}
                  {!busy && locked && deletable && (
                    <span className="head-actions">
                      <button type="button" className="danger" onClick={() => setDeleting(true)}>
                        Delete {name}'s row
                      </button>
                    </span>
                  )}
                </div>
                {locked && <GitopsProblem gitops={detail.gitops} />}
                {resource && (
                  <p className="note">
                    {name} is read from the cluster: it was applied there directly and the plane keeps no row for it. Its spec is its resource's; its channel, its room and its budget ceiling are not kept, and it is changed where it was applied.
                  </p>
                )}
                <ChainStrip steps={steps} label={`Where ${name} runs`} />
              </div>
              {done && <AuditNote action={done.action} subject={done.subject} detail={done.detail} />}
              {!busy && (
                <>
                  <Tabs tabs={PROFILE_TABS.map((t) => ({ id: t, label: TAB_WORDS[t], href: tabHref(name, t) }))} current={tab} label={`${name}'s tabs`} />
                  <ProvenanceLegend toolkit={f.toolkit} />
                  {tab === "overview" && <OverviewTab f={f} />}
                  {tab === "access" && <AccessTab f={f} view={view} retry={reloadView} platform={platform} />}
                  {tab === "agents" && <AgentsTab f={f} view={view} retry={reloadView} />}
                  {tab === "runtime" && <RuntimeTab f={f} view={view} retry={reloadView} />}
                  {tab === "usage" && <UsageTab f={f} />}
                  {tab === "history" && <HistoryTab f={f} channel={channel} />}
                </>
              )}
              {editing && (
                <ProfileEditor
                  detail={detail}
                  names={[]}
                  onCancel={() => setEditing(false)}
                  onConfirm={async (draft) => {
                    const answer = await admin.putProfile(draft);
                    const below = Object.keys(answer.extended_by ?? {});
                    setEditing(false);
                    setDone({ action: "profile.put", subject: name, detail: answer.changes });
                    notify(below.length ? `${name} is changed, and ${below.join(", ")} with it.` : `${name} is changed.`);
                    reload();
                    reloadView();
                  }}
                />
              )}
              {deleting && (
                <Preview
                  title={`profile/${name}`}
                  lines={[{ field: "profile", from: name, to: null }]}
                  effects={[
                    ...(detail.extended_by?.length
                      ? [`${detail.extended_by.join(", ")} ${detail.extended_by.length === 1 ? "extends" : "extend"} ${name}, so the plane refuses this until ${detail.extended_by.length === 1 ? "it extends" : "each extends"} another profile or none.`]
                      : []),
                    granted.length ? `Every grant goes: ${granted.join(", ")} ${granted.length === 1 ? "loses" : "lose"} ${name}. A team cannot be granted a profile that does not exist.` : "No team is granted it.",
                    `The sessions that ran on ${name} turn read-only rather than being erased: what was done on it stays readable.`,
                    locked ? "The cluster has no resource for it, so this deletes the plane's row and nothing else." : "Its pods go, as the cluster removes them.",
                  ]}
                  verb={`Delete ${name}`}
                  typeToConfirm={name}
                  onCancel={() => setDeleting(false)}
                  onConfirm={async () => {
                    await admin.deleteProfile(name);
                    setGone({ action: "profile.delete", subject: name, detail: await recorded(admin, me.subject, "profile.delete", name) });
                    notify(`${name} is deleted.`);
                  }}
                />
              )}
            </>
          );
        }}
      </Loaded>
    </div>
  );
}

// -- reading one -------------------------------------------------------------------------

/** The spec paths a section of this page reads; whatever else the spec holds is listed as it is. */
const READ_HERE = [
  "llm.endpoint",
  "llm.provider",
  "llm.model",
  "llm.smallModel",
  "llm.maxTokens",
  "llm.maxEffort",
  "llm.secretRef",
  "llm.prices",
  "egress.fqdns",
  "egress.gitHosts",
  "storage.storageClassName",
  "mcpServers",
  "mcpIdentities",
  "github.permissions",
  "github.allowPublic",
  "github.denyPaths",
  "github.maxPushes",
  "github.maxRuns",
  "github.maxRepositories",
  "github.maxAttempts",
  "permissions",
  "sensitive",
  "agents",
  "configBundleChannel",
  "orgMount",
  "repositoryOverridesBundle",
  "personalTools",
  "memoryProposals",
];

/**
 * Whether the profile's sessions may propose to a team's or the organisation's memory, in
 * words, naming the profile it extends where the refusal is that one's: a parent's refusal
 * holds whatever this one says.
 */
function proposalsWords(name: string, spec: Record<string, unknown>, fields: EffectiveProfile["fields"] | null): string {
  if (spec["memoryProposals"] !== false) return "as the platform setting says";
  const from = fields?.find((f) => f.path === "spec.memoryProposals")?.from;
  return from && from !== name ? `refused for its sessions, as ${from} says` : "refused for its sessions";
}

/**
 * What the plane holds a session to where a profile with GitHub settings names no cap
 * (`Troupe.Plane.GitHub.Policy`): three repositories at once, of at most ten a profile may
 * allow, and one run on an issue before it is left for a person.
 */
const HELD_DEFAULT = 3;
const HELD_MOST = 10;
const ATTEMPTS_DEFAULT = 1;

/** A sensitive session's two lists (troupe #1239): what marks a session, and what it is refused once marked. */
const SENSITIVE_LISTS = ["markedBy", "deny"] as const;
type SensitiveList = (typeof SENSITIVE_LISTS)[number];

/** Each list, as the page and the editor head it and say what it does. */
const SENSITIVE_ACTION: ActionWords<SensitiveList> = {
  markedBy: {
    title: "Marks it sensitive",
    does: "A call one of these matches makes its session sensitive before it runs, and nothing clears that: mcp(records.*), read_file(/mnt/records/**), shell(psql).",
    article: "a",
  },
  deny: {
    title: "Refused once sensitive",
    does: "A call one of these matches is refused in a sensitive session, with a sentence saying why: publish_artifact, web_fetch, git_push, remember.",
    article: "a",
  },
};

/** What `sensitive.sharing` lets a person do with a sensitive session beyond who reads it now. */
const SHARING_WORDS: Record<string, string> = {
  allow: "allowed, as any session's",
  ask: "waits on a team administrator's yes",
  deny: "refused: only those who read it now",
};

/** The plane's rule, said at the field: rules that mark a session with nothing refused once marked is a mark that does nothing. */
export function sensitiveProblem(lists: RuleLists<SensitiveList>): string | null {
  return lists.markedBy.length > 0 && lists.deny.length === 0
    ? "Say which tools a sensitive session is refused, such as publish_artifact, web_fetch and remember, or take out the rules that mark it."
    : null;
}

/** A profile's sensitive-session settings as its pods run them. */
function SensitiveInEffect({ spec }: { spec: Record<string, unknown> }): JSX.Element {
  const lists = listsIn(spec["sensitive"], SENSITIVE_LISTS);
  const sharing = at(spec, "sensitive.sharing");
  const rules = (list: string[]): JSX.Element =>
    list.length === 0 ? (
      <span className="muted">none</span>
    ) : (
      <>
        {list.map((r, i) => (
          <span key={r}>
            {i > 0 && ", "}
            <code>{r}</code>
          </span>
        ))}
      </>
    );
  if (lists.markedBy.length === 0 && lists.deny.length === 0 && sharing === undefined) {
    return <p className="hint">None: no call marks a session here sensitive, and one its owner marks by hand is refused nothing more than any other.</p>;
  }
  return (
    <Fields
      rows={[
        [SENSITIVE_ACTION.markedBy.title, lists.markedBy.length === 0 ? <span className="muted">no call: only its owner, by hand</span> : rules(lists.markedBy)],
        [SENSITIVE_ACTION.deny.title, rules(lists.deny)],
        ["Sharing it wider", SHARING_WORDS[typeof sharing === "string" ? sharing : "allow"] ?? show(sharing)],
      ]}
    />
  );
}

/** What every profile denies a push, which `github.denyPaths` adds to and cannot take from. */
const DENIED_ALWAYS = ".env, .env.*, *.pem, *.key, *.p12, *.pfx and SSH private keys";

/** What the plane writes into the resource itself, which a spec read back may hold. */
const PLANE_WRITTEN = ["replicas", "sessionsPerPod", "resources", "teams", "image", "storage.size"];

/** Every leaf of a spec as a dotted path and its value; a list is a leaf. */
function leaves(value: unknown, path: string[] = []): Array<[string, unknown]> {
  if (typeof value === "object" && value !== null && !Array.isArray(value) && Object.keys(value).length > 0) {
    return Object.entries(value as Record<string, unknown>).flatMap(([k, v]) => leaves(v, [...path, k]));
  }
  return path.length ? [[path.join("."), value]] : [];
}

const under = (path: string, prefixes: string[]) => prefixes.some((p) => path === p || path.startsWith(`${p}.`));

function at(spec: Record<string, unknown>, path: string): unknown {
  return path.split(".").reduce<unknown>((v, k) => (typeof v === "object" && v !== null ? (v as Record<string, unknown>)[k] : undefined), spec);
}

// -- the tabs ----------------------------------------------------------------------------

/** Whose credential the profile's sessions call each MCP server with, in a line, from its spec. */
function asWhomWords(f: Facts): { answer: string; context: string } {
  const identities = ((Array.isArray(f.spec["mcpIdentities"]) ? f.spec["mcpIdentities"] : []) as Array<Record<string, unknown>>).map((m) => String(m["server"] ?? "")).filter(Boolean);
  const own = ((Array.isArray(f.spec["mcpServers"]) ? f.spec["mcpServers"] : []) as Array<Record<string, unknown>>).filter((s) => s["credentialRef"] || s["credentialMode"] === "profile").map((s) => String(s["name"] ?? "")).filter(Boolean);
  const answer = identities.length ? `Its own client at ${identities.join(", ")}` : "No identity of its own";
  const context = own.length ? `The profile's credential at ${own.join(", ")}; the person's own at every other server, once they connect it.` : "The person's own credential at every other server, once they connect it.";
  return { answer, context };
}

/** The rules a profile's sessions run under, counted and said one sentence each, with where they came from. */
function rulesWords(f: Facts): { answer: string; context: string; source: string } {
  const rules = rulesIn(f.spec["permissions"]);
  const sensitive = listsIn(f.spec["sensitive"], SENSITIVE_LISTS);
  const total = RULE_ACTIONS.reduce((n, a) => n + rules[a].length, 0);
  const said: string[] = [];
  if (rules.deny.length) said.push(`Refuses ${rules.deny.join(", ")}.`);
  if (rules.ask.length) said.push(`Asks before ${rules.ask.join(", ")}.`);
  if (rules.allow.length) said.push(`Allows ${rules.allow.join(", ")} unasked.`);
  said.push(sensitive.markedBy.length ? `Sensitive: ${count(sensitive.markedBy.length, "rule marks", "rules mark")} a session, ${count(sensitive.deny.length, "call is", "calls are")} refused once marked.` : "Sensitive: no call marks a session here.");
  const from = f.parent ? rulesFrom(f.effective?.fields ?? null) : null;
  const parents = from ? new Set(RULE_ACTIONS.flatMap((a) => [...from[a].values()]).filter((p) => p !== f.name)) : new Set<string>();
  const source = total === 0 ? "default" : parents.size > 0 ? `from ${[...parents].join(", ")}` : "set here";
  return {
    answer: total === 0 ? "None of its own" : `${rules.deny.length} refused · ${rules.ask.length} asked · ${rules.allow.length} allowed`,
    context: said.join(" "),
    source,
  };
}

/** What the profile's sessions spent this month against its cap, from the plane's budget answer. */
function spendWords(f: Facts): { answer: string; context: string } {
  const budget = f.detail.budget;
  if (f.notKept.has("budget")) return { answer: "No ceiling kept", context: NOT_KEPT };
  if (!budget) return { answer: "Not said", context: "This plane does not answer a profile's spend." };
  const used = budget.spent_micros + budget.reserved_micros;
  if (!budget.budget_micros) return { answer: `${moneyWords(budget.spent_micros)} spent`, context: "No ceiling: its sessions spend what their people and teams have." };
  const whose = budget.set_by && budget.set_by !== f.name ? `; the cap is ${budget.set_by}'s` : "";
  return {
    answer: `${moneyWords(budget.spent_micros)} of ${moneyWords(budget.budget_micros)}`,
    context: `${moneyWords(Math.max(budget.budget_micros - used, 0))} left${budget.reserved_micros ? `, ${moneyWords(budget.reserved_micros)} held by running sessions` : ""}; it turns over on the 1st, in UTC${whose}.`,
  };
}

/** The first view: the problems, the six answers, and what it extends. */
function OverviewTab({ f }: { f: Facts }): JSX.Element {
  const { name, parent, effective, granted } = f;
  const below = f.detail.extended_by ?? [];
  const entries = effective?.bundle?.entries ?? [];
  const agents = entries.filter((e) => e.kind === "agents").map((e) => e.name);
  const skills = entries.filter((e) => e.kind === "skills").map((e) => e.name);
  const servers = serversOf(f);
  const all = [...servers.own, ...servers.toolkit];
  const hosts = Array.isArray(f.spec["egress"] && (f.spec["egress"] as Record<string, unknown>)["fqdns"]) ? ((f.spec["egress"] as Record<string, unknown>)["fqdns"] as string[]) : [];
  const whom = asWhomWords(f);
  const rules = rulesWords(f);
  const spend = spendWords(f);
  return (
    <>
      <Problems problems={problemsOf(f)} />
      <Tiles label={`${name} at a glance`}>
        <AnswerTile
          label="Who may use it"
          answer={granted.length ? granted.join(", ") : "No team yet"}
          context={granted.length ? `${count(granted.length, "team")} granted; a grant may narrow what each runs.` : "A platform admin grants a team a profile on the team's Access tab."}
          source="set here"
          href={href({ page: "teams" })}
          more="The teams"
        />
        <AnswerTile
          label="What runs"
          answer={`${count(agents.length, "agent")}, ${count(skills.length, "skill")}`}
          context={agents.length ? `${agents.join(", ")}; Troupe's built-ins where its toolkit has none of the name.` : "Troupe's built-in agents: its toolkit publishes none."}
          source={f.toolkit ?? "default"}
          href={tabHref(name, "agents")}
          more="Agents and skills"
        />
        <AnswerTile
          label="What it can reach"
          answer={count(all.length, "MCP server")}
          context={`${all.length ? all.join(", ") : "No server"}${hosts.length ? ` · hosts: ${hosts.join(", ")}` : " · no host outside its pod"}. Each tool's verdict is on the Access tab.`}
          source={servers.own.length || hosts.length ? "set here" : (f.toolkit ?? "default")}
          href={tabHref(name, "access")}
          more="Access"
        />
        <AnswerTile label="As whom" answer={whom.answer} context={whom.context} source="set here" href={tabHref(name, "access")} more="Who it is at each server" />
        <AnswerTile label="Rules" answer={rules.answer} context={rules.context} source={rules.source} href={tabHref(name, "access")} more="The rules" />
        <AnswerTile label="Spend this month" answer={spend.answer} context={spend.context} source="live" href={tabHref(name, "usage")} more="Usage" />
      </Tiles>
      <p className="note">
        {parent ? (
          <>
            Extends <a href={href({ page: "profiles", path: [parent] })}>{parent}</a>: what it leaves empty is {parent}'s.
          </>
        ) : (
          "Extends nothing: every field is its own."
        )}
        {below.length > 0 && (
          <>
            {" "}
            Extended by{" "}
            {below.map((b, i) => (
              <span key={b}>
                {i > 0 && ", "}
                <a href={href({ page: "profiles", path: [b] })}>{b}</a>
              </span>
            ))}
            . A change here reaches {below.length === 1 ? "it" : "them"} after a preview.
          </>
        )}
      </p>
      {parent && effective && <WhereFrom name={name} effective={effective} />}
    </>
  );
}

/** The servers, the rules, the reach and GitHub: what a session there may call, and a call to test it. */
function AccessTab({ f, view, retry, platform }: { f: Facts; view: Load<ProfileView>; retry: () => void; platform: boolean }): JSX.Element {
  const { name, spec, parent, effective, detail } = f;
  const servers = (Array.isArray(spec["mcpServers"]) ? spec["mcpServers"] : []) as Array<Record<string, unknown>>;
  const own = new Set(servers.map((s) => String(s["name"] ?? "")));
  const identities = (Array.isArray(spec["mcpIdentities"]) ? spec["mcpIdentities"] : []) as Array<Record<string, unknown>>;
  const permissions = (at(spec, "github.permissions") ?? {}) as Record<string, unknown>;
  const denied = (Array.isArray(at(spec, "github.denyPaths")) ? at(spec, "github.denyPaths") : []) as string[];
  const toolkitEntries = (effective?.bundle?.entries ?? []).filter((e) => e.kind === "mcp_servers").map((e) => e.name);
  return (
    <div className="member-view">
      <Region>MCP servers</Region>
      <Loaded load={view} what={`what a session on ${name} is offered`} retry={retry}>
        {(v) => (
          <>
            <MemberResourceNote name={name} view={v} />
            <MemberServersTable view={v} from={(s) => <ProvenanceTag source={own.has(s.name) ? "set here" : (f.toolkit ?? "toolkit")} {...(own.has(s.name) ? {} : { kind: "toolkit" as const })} />} />
            <p className="hint">
              Client ids, scopes, token URLs and signing keys are under Who it is at MCP servers, below.{" "}
              <a href={`#/access?profile=${encodeURIComponent(name)}`}>See every tool</a>, with the layer that decided each.
            </p>
            {v.harness_tools && (
              <Fold summary={harnessToolsWords(v.harness_tools)}>
                <HarnessToolsTable tools={v.harness_tools} />
              </Fold>
            )}
          </>
        )}
      </Loaded>

      <Region>Permission rules</Region>
      <RulesInEffect name={name} parent={parent} spec={spec} fields={parent ? (effective?.fields ?? null) : null} />
      <Loaded load={view} what={`the rules a session on ${name} runs under`} retry={retry}>
        {(v) => (
          <Fold summary={`With the organisation's rules, as a session has them: ${count(v.tools.rules.length, "rule")}`}>
            <MemberRulesTable view={v} />
          </Fold>
        )}
      </Loaded>

      <Region>Sensitive sessions</Region>
      <SensitiveInEffect spec={spec} />

      <Region>What the pods may reach</Region>
      <Fields
        rows={[
          ["Allowed hosts", tagged(<span className="mono">{show(at(spec, "egress.fqdns"))}</span>, f.sourceOf("egress.fqdns"))],
          ["Git hosts", tagged(<span className="mono">{show(at(spec, "egress.gitHosts"))}</span>, f.sourceOf("egress.gitHosts"))],
        ]}
      />

      <Region>On GitHub</Region>
      <Fields
        rows={[
          ["May do", tagged(Object.keys(permissions).length ? Object.entries(permissions).map(([k, v]) => `${k}: ${show(v)}`).join(", ") : "clone, and no more", f.sourceOf("github.permissions"))],
          ["Public repositories", tagged(at(spec, "github.allowPublic") === true ? "pushes and pull requests allowed" : "refused: private and internal repositories only", f.sourceOf("github.allowPublic"))],
          [
            "Paths a push never carries",
            tagged(
              <>
                {denied.length > 0 && <span className="mono">{denied.join(", ")}, and </span>}
                <span className="hint">{DENIED_ALWAYS}, which every profile denies</span>
              </>,
              f.sourceOf("github.denyPaths"),
            ),
          ],
          ["Pushes a run may make", tagged(at(spec, "github.maxPushes") === undefined ? "no cap of the profile's" : show(at(spec, "github.maxPushes")), f.sourceOf("github.maxPushes"))],
          ["Runs on a repository at once", tagged(at(spec, "github.maxRuns") === undefined ? "no cap of the profile's" : show(at(spec, "github.maxRuns")), f.sourceOf("github.maxRuns"))],
          [
            "Repositories a session may hold",
            tagged(
              !isPlain(spec["github"])
                ? "none: without GitHub settings a session here is offered no repository"
                : at(spec, "github.maxRepositories") === undefined
                  ? `${HELD_DEFAULT}, Troupe's default`
                  : show(at(spec, "github.maxRepositories")),
              f.sourceOf("github.maxRepositories"),
            ),
          ],
          [
            "Runs on one issue before it is left for a person",
            tagged(at(spec, "github.maxAttempts") === undefined ? `${ATTEMPTS_DEFAULT}, Troupe's default, or a team's lower cap` : show(at(spec, "github.maxAttempts")), f.sourceOf("github.maxAttempts")),
          ],
        ]}
      />
      <p className="note">A team's own caps hold where they are lower, and a team's list says which repositories its sessions may name.</p>
      <Loaded load={view} what={`what a session on ${name} may do on GitHub`} retry={retry}>
        {(v) =>
          v.github ? (
            <Fold summary="On GitHub, as the plane answers a member's app">
              <GitHubTable github={v.github} />
            </Fold>
          ) : null
        }
      </Loaded>

      <Fold summary={`Its own servers' settings: ${servers.length === 0 ? "none of its own" : count(servers.length, "server")}${toolkitEntries.length ? `; ${count(toolkitEntries.length, "more comes", "more come")} from its toolkit` : ""}`}>
        {servers.length === 0 ? (
          <Empty title="None of its own">Sessions on it get what its toolkit gives them.</Empty>
        ) : (
          <div className="scroll">
            <table>
              <thead>
                <tr>
                  <th>Name</th>
                  <th>URL</th>
                  <th>Credential</th>
                  <th>Header</th>
                  <th className="num">Timeout</th>
                  <th>Also</th>
                </tr>
              </thead>
              <tbody>
                {servers.map((s, i) => {
                  const { name: server, url, credentialRef, header, timeoutMs, ...also } = s;
                  return (
                    <tr key={`${String(server)}-${i}`}>
                      <td>{show(server)}</td>
                      <td className="mono">{show(url)}</td>
                      <td className="mono">{show(credentialRef)}</td>
                      <td className="mono">{show(header)}</td>
                      <td className="num">{timeoutMs ? `${show(timeoutMs)} ms` : "—"}</td>
                      <td className="mono">
                        {Object.keys(also).length
                          ? Object.entries(also)
                              .map(([k, v]) => `${k}: ${show(v)}`)
                              .join("; ")
                          : "—"}
                      </td>
                    </tr>
                  );
                })}
              </tbody>
            </table>
          </div>
        )}
      </Fold>

      <Fold summary={`Who it is at MCP servers: ${identities.length === 0 ? "no identity of its own" : count(identities.length, "identity", "identities")}${detail.identity_problems.length ? `, ${count(detail.identity_problems.length, "problem")}` : ""}`}>
        {identities.length === 0 ? (
          <Empty title="No identity">It calls no server as itself with client credentials.</Empty>
        ) : (
          <div className="scroll">
            <table>
              <thead>
                <tr>
                  <th>Server</th>
                  <th>Client</th>
                  <th>Scope</th>
                  <th>Token URL</th>
                  <th>Signing key</th>
                </tr>
              </thead>
              <tbody>
                {identities.map((m, i) => (
                  <tr key={`${String(m["server"])}-${i}`}>
                    <td>{show(m["server"])}</td>
                    <td className="mono">
                      {show(m["clientId"])}
                      {typeof m["subject"] === "string" && m["subject"] !== "" && (
                        <span title="the assertion's iss and sub; the client id when empty; an Authentik system's id">
                          {` · as ${m["subject"]}`}
                        </span>
                      )}
                    </td>
                    <td className="mono">{show(m["scope"])}</td>
                    <td className="mono">{show(m["tokenUrl"])}</td>
                    <td className="mono">
                      {[m["transitKey"], m["keyVersion"] !== undefined ? `v${String(m["keyVersion"])}` : null, m["algorithm"], m["certificateThumbprint"]].filter(Boolean).map(String).join(" · ") || "—"}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
        {detail.identity_problems.length > 0 && (
          <ul className="effects">
            {detail.identity_problems.map((w) => (
              <li key={w}>{w}</li>
            ))}
          </ul>
        )}
      </Fold>

      {platform && !f.resource && (
        <>
          <Region>Test a call</Region>
          <ToolCall profile={name} servers={(effective?.bundle?.entries ?? []).filter((e) => e.kind === "mcp_servers").map((e) => e.name)} />
        </>
      )}
    </div>
  );
}

/** The agents as cards, the skills, the toolkit its pods load, and the profile's memory. */
function AgentsTab({ f, view, retry }: { f: Facts; view: Load<ProfileView>; retry: () => void }): JSX.Element {
  const { name, effective } = f;
  const entries = effective?.bundle?.entries ?? [];
  return (
    <div className="member-view">
      <Region>Its agents</Region>
      {f.resource ? <p className="hint">Read from the cluster: its agents are what its toolkit and Troupe give, as the member's app lists them below.</p> : <ProfileAgentsList name={name} toolkit={f.toolkit} toolkitSkills={entries.filter((e) => e.kind === "skills").map((e) => e.name)} />}
      <Loaded load={view} what={`the agents a session on ${name} may run`} retry={retry}>
        {(v) => (
          <Fold summary={`As the plane answers a member's app: ${count(v.agents.length, "agent")}${v.agents_not_here.length ? `, ${v.agents_not_here.length} not here` : ""}${(v.functions ?? []).length ? `, ${count((v.functions ?? []).length, "job of the harness's", "jobs of the harness's")}` : ""}`} open={f.resource}>
            <MemberAgentsTable view={v} />
            <MemberFunctionsTable view={v} />
          </Fold>
        )}
      </Loaded>
      {effective?.bundle && (
        <Fold summary={`The toolkit its pods load: ${effective.bundle.composed ? "composed, " : ""}${count(entries.length, "entry", "entries")}`}>
          <BundleInEffect name={name} bundle={effective.bundle} />
        </Fold>
      )}
      {/* The plane's, not the profile's spec: kept beside it, on a gitops plane too. */}
      <Region>Memory</Region>
      <MemoryEditor scope="profile" name={name} title={`The ${name} profile's memory`} />
    </div>
  );
}

/** The cluster's conditions and the policy's verdict, counted for the fold that holds them. */
function checksWords(f: Facts): string {
  const { p, detail } = f;
  const conditions = p.conditions === null ? "the cluster could not be asked" : p.conditions.length === 0 ? "no condition reported" : count(p.conditions.length, "condition reported", "conditions reported");
  const verdict = detail.policy;
  const policy = verdict === null && f.resource ? "policy not judged here" : verdict === null || verdict["allowed?"] ? "policy allows it" : `policy refuses it, ${count(verdict.violations.length, "violation")}`;
  return `Cluster checks: ${conditions} · ${policy}`;
}

/** The model, what runs it, the cluster's checks, the rest of its spec, and its pods. */
function RuntimeTab({ f, view, retry }: { f: Facts; view: Load<ProfileView>; retry: () => void }): JSX.Element {
  const { name, p, spec, parent, effective, detail, notKept } = f;
  const prices = (at(spec, "llm.prices") ?? {}) as Record<string, { input?: unknown; output?: unknown }>;
  const rest = leaves(spec).filter(([path]) => !under(path, READ_HERE) && !under(path, PLANE_WRITTEN));
  const written = leaves(spec).filter(([path]) => under(path, PLANE_WRITTEN));
  const verdict = detail.policy;
  const missing = (p["missing_guarantees"] ?? []) as string[];
  // The pods not on the toolkit's current version, by name: each is told that version by
  // the plane and offers sessions an older tool list until it has loaded it.
  const behind = new Set((Array.isArray(detail.bundle?.stale) ? detail.bundle.stale : []).map((s) => String((s as { pod?: unknown }).pod ?? "")));
  const bundle = detail.bundle;
  const room = (said: ReactNode): ReactNode => (notKept.has("room") ? NOT_KEPT : tagged(said, "live"));
  return (
    <div className="member-view">
      <Region>The model</Region>
      <Fields
        rows={[
          ["Endpoint", tagged(<span className="mono">{show(at(spec, "llm.endpoint"))}</span>, f.sourceOf("llm.endpoint"))],
          ["Provider", tagged(show(at(spec, "llm.provider")), f.sourceOf("llm.provider"))],
          ["Model", tagged(show(at(spec, "llm.model")), f.sourceOf("llm.model"))],
          ["Small model", tagged(show(at(spec, "llm.smallModel")), f.sourceOf("llm.smallModel"))],
          ["Output per model call", tagged(typeof at(spec, "llm.maxTokens") === "number" ? `at most ${count(at(spec, "llm.maxTokens") as number, "token")}` : "Troupe's default, 8192 tokens", f.sourceOf("llm.maxTokens"))],
          ["Most reasoning effort", tagged(typeof at(spec, "llm.maxEffort") === "string" ? `up to ${String(at(spec, "llm.maxEffort"))}` : "no limit", f.sourceOf("llm.maxEffort"))],
          ["Credential", tagged(at(spec, "llm.secretRef") ? <span className="mono">{`${show(at(spec, "llm.secretRef.name"))} · ${show(at(spec, "llm.secretRef.key") ?? "api-key")}`}</span> : "—", f.sourceOf("llm.secretRef"))],
          ["Prices, per million tokens", tagged(Object.keys(prices).length ? Object.entries(prices).map(([m, v]) => `${m}: ${show(v?.input)} in, ${show(v?.output)} out`).join("; ") : "none: the gateway's", f.sourceOf("llm.prices"))],
        ]}
      />

      <Region>What runs it</Region>
      <Fields
        rows={[
          ["Image", f.resource ? NOT_KEPT : tagged(<span className="mono">{show(p.image)}</span>, parent && typeof detail.written?.["image"] !== "string" ? `from ${parent}` : "set here")],
          [
            "How demanding",
            room(
              <>
                {show(p["size_class"])}
                {typeof p["size_class_summary"] === "string" && <span className="hint"> {p["size_class_summary"]}</span>}
              </>,
            ),
          ],
          ["Most sessions at once", room(p["max_sessions"] === null || p["max_sessions"] === undefined ? "no ceiling" : show(p["max_sessions"]))],
          ["Workers kept warm", room(show(p["warm_workers"] ?? 0))],
          ["Pods, as the plane runs them", room(`${show(p.replicas)} × ${show(p.sessions_per_pod)} sessions`)],
          [
            "Made by",
            tagged(
              <>
                {show(p["provisioner"])}
                {missing.length > 0 && <span className="hint"> without {missing.join(", ")}</span>}
              </>,
              "live",
            ),
          ],
          ["Storage class", tagged(show(at(spec, "storage.storageClassName") ?? "the cluster's default"), f.sourceOf("storage.storageClassName"))],
          ["Toolkit channel", notKept.has("channel") ? NOT_KEPT : tagged(<a href={href({ page: "bundles", path: [String(spec["configBundleChannel"] ?? bundle?.channel ?? "stable")] })}>{show(spec["configBundleChannel"] ?? bundle?.channel ?? "stable")}</a>, f.sourceOf("configBundleChannel"))],
          [
            "Its pods have",
            notKept.has("channel")
              ? NOT_KEPT
              : tagged(
                  bundle?.published === null || bundle?.published === undefined
                    ? "nothing published on that channel"
                    : `v${bundle.published}${bundle["adopted?"] ? ", on every pod" : bundle["adopted?"] === false ? `, not on ${count(Array.isArray(bundle.stale) ? bundle.stale.length : 0, "pod")} yet` : ""}`,
                  "live",
                ),
          ],
          ["Org volume", tagged(spec["orgMount"] ? "mounted, read-only" : "not mounted", f.sourceOf("orgMount"))],
          ["A repository's agents and skills", tagged(spec["repositoryOverridesBundle"] ? "replace the toolkit's" : "lose to the toolkit's", f.sourceOf("repositoryOverridesBundle"))],
          ["People's own signed-in tools", tagged(spec["personalTools"] === "forbid" ? "kept off these pods" : "allowed", f.sourceOf("personalTools"))],
          ["Agents may propose memory", tagged(proposalsWords(name, spec, parent ? (effective?.fields ?? null) : null), f.sourceOf("memoryProposals"))],
        ]}
      />

      <Fold summary={checksWords(f)}>
        <h3>What the cluster policy makes of it</h3>
        {verdict === null && f.resource ? (
          <p className="hint">Not judged here: the plane judges what it writes, and writes nothing of this profile. Admission judged its resource when it was applied.</p>
        ) : verdict === null || verdict["allowed?"] ? (
          <p>
            <Status kind="running" glyph="●">
              allowed
            </Status>{" "}
            The cluster policy allows this profile.
          </p>
        ) : (
          <ul className="effects">
            {verdict.violations.map((v) => (
              <li key={violation(v)}>{violation(v)}</li>
            ))}
          </ul>
        )}
        <h3>What the cluster says</h3>
        {p.conditions === null ? (
          <p className="hint">Unknown: the plane could not ask the cluster.</p>
        ) : p.conditions.length === 0 ? (
          <p className="hint">No conditions reported.</p>
        ) : (
          <Fields
            rows={p.conditions.map((c): [string, JSX.Element] => [
              show(c.type),
              <>
                {c.status === "True" ? "yes" : c.status === "False" ? "no" : show(c.status)}
                {c.message && <span className="hint"> {c.message}</span>}
              </>,
            ])}
          />
        )}
      </Fold>

      {rest.length > 0 && (
        <Fold summary={`Everything else in its spec: ${count(rest.length, "field")}`}>
          <p className="note">Fields this console has no section for, as the plane holds them. The editor carries them through a save unchanged.</p>
          <Fields paths rows={rest.map(([path, v]) => [path, <span className="mono">{show(v)}</span>])} />
        </Fold>
      )}
      {written.length > 0 && (
        <Fold summary={`Written by the plane: ${count(written.length, "field")}`}>
          <Fields paths rows={written.map(([path, v]) => [path, <span className="mono">{show(v)}</span>])} />
        </Fold>
      )}
      <Loaded load={view} what={`the limits a session on ${name} is held to`} retry={retry}>
        {(v) => (
          <Fold summary="The model, the reach and the limits, as the plane answers a member's app">
            <MemberModelTable view={v} />
            <LimitsTable limits={v.limits} team={v.team} />
            <SwitchesTable view={v} />
          </Fold>
        )}
      </Loaded>

      <Region>Pods</Region>
      {p.pods.length === 0 ? (
        <Empty title="No pod">
          {notKept.has("room")
            ? "None has reported: its resource's own count says how many run, and the plane does not scale it."
            : p["warm_workers"]
              ? "One starts as the plane brings the profile up."
              : "None kept warm: the next session starts one."}
        </Empty>
      ) : (
        <div className="scroll">
          <table>
            <thead>
              <tr>
                <th>Pod</th>
                <th>State</th>
                <th className="num">Sessions</th>
                <th>Version</th>
                <th>Toolkit</th>
              </tr>
            </thead>
            <tbody>
              {p.pods.map((pod) => (
                <tr key={pod.pod}>
                  <td className="mono">{pod.pod}</td>
                  <td>{pod.draining ? "draining" : pod.healthy ? "healthy" : pod.last_seen_at ? "broken" : "never reported"}</td>
                  <td className="num">
                    {pod.active_sessions} / {pod.capacity}
                  </td>
                  <td className="mono">{show(pod.version)}</td>
                  <td className="mono" title="The hash of the toolkit the pod loaded">
                    {show(pod.bundle_hash)}
                    {behind.has(pod.pod) && <span className="hint"> · behind v{show(detail.bundle?.published)}: offers sessions an older tool list until it loads the version the plane sent</span>}
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
    </div>
  );
}

/** What it spent and how its pods were used. */
function UsageTab({ f }: { f: Facts }): JSX.Element {
  const { name, detail, notKept } = f;
  const unpriced = unpricedWords(detail.budget?.unpriced);
  return (
    <>
      <Region>Spend this month</Region>
      <Fields rows={[["Monthly budget", notKept.has("budget") ? NOT_KEPT : tagged(<BudgetLine name={name} budget={detail.budget ?? undefined} />, detail.budget?.set_by && detail.budget.set_by !== name ? `from ${detail.budget.set_by}` : detail.budget?.budget_micros ? "set here" : "default")]]} />
      {unpriced && (
        <p className="note">
          <Status kind={STATES.unpriced.kind} glyph={STATES.unpriced.glyph}>
            {STATES.unpriced.word}
          </Status>{" "}
          {unpriced}
        </p>
      )}
      <FleetUse name={name} />
    </>
  );
}

/** One line of a profile's history: when, what happened, and the change behind it. */
interface HistoryRow {
  key: string;
  at: string;
  what: ReactNode;
  change: ReactNode;
}

/** An audit row's detail as diff lines, where it is a map of fields from and to; null where it is not. */
function diffOf(detail: Record<string, unknown> | null): DiffLine[] | null {
  if (!detail) return null;
  const lines: DiffLine[] = [];
  for (const [field, v] of Object.entries(detail)) {
    if (field === "extended_by") continue;
    if (!isPlain(v) || !("from" in v) || !("to" in v)) return null;
    lines.push({ field, from: v["from"], to: v["to"] });
  }
  return lines.sort((a, b) => a.field.localeCompare(b.field));
}

/** Who did it, as the audit names them. */
const whoWords = (row: AuditRow): string => row.actor_name ?? row.actor;

/**
 * The toolkit's versions, the profile's own changes and its grants, newest first, each with
 * when, what and the change: a version's page, a change's diff, a grant's team.
 */
function HistoryTab({ f, channel }: { f: Facts; channel: string | null }): JSX.Element {
  const { admin } = useConsole();
  const { name } = f;
  const [load, reload] = useLoad(
    () =>
      Promise.all([
        channel ? admin.bundles(channel).catch(() => [] as BundleSummary[]) : Promise.resolve([] as BundleSummary[]),
        admin.audit({ kind: "profile", subject_id: name, limit: 100 }),
        admin.audit({ kind: "team", limit: 200 }),
      ]),
    [admin, name, channel],
  );
  return (
    <>
      <Region>History</Region>
      <Loaded load={load} what={`${name}'s history`} retry={reload}>
        {([versions, own, teams]) => {
          const rows: HistoryRow[] = [];
          for (const v of versions) {
            const s = v.summary ?? {};
            const counts = [count((s.agents ?? []).length, "agent"), count((s.skills ?? []).length, "skill"), count((s.mcp_servers ?? []).length, "server")].join(", ");
            rows.push({
              key: `toolkit-${v.version}`,
              at: v.published_at ?? "",
              what: (
                <>
                  Toolkit {v.channel} v{v.version} published by {show(v.published_by)}: {counts}
                  {v.retired_at && <span className="hint"> · retired {when(v.retired_at)}</span>}
                </>
              ),
              change: <a href={href({ page: "bundles", path: [v.channel, String(v.version)] })}>v{v.version}'s content</a>,
            });
          }
          for (const r of own) {
            const lines = diffOf(r.detail);
            const refused = r.detail && r.detail["outcome"] === "refused";
            rows.push({
              key: `own-${r.occurred_at}-${r.action}`,
              at: r.occurred_at,
              what: refused ? `${whoWords(r)} was refused ${r.action}: ${show(r.detail?.["reason"])}` : r.action === "profile.delete" ? `${whoWords(r)} deleted it` : `${whoWords(r)} changed it${lines && lines.length ? `: ${lines.map((l) => l.field).join(", ")}` : ""}`,
              change: lines && lines.length ? (
                <Fold summary="Show the diff">
                  <Diff title={`profile/${name}`} lines={lines} />
                </Fold>
              ) : r.detail && Object.keys(r.detail).length ? (
                <Fold summary="Show the detail">
                  <DetailList detail={r.detail} />
                </Fold>
              ) : (
                "—"
              ),
            });
          }
          for (const r of teams) {
            if ((r.action !== "team.grant" && r.action !== "team.revoke") || r.detail?.["profile"] !== name || !r.subject_id) continue;
            rows.push({
              key: `grant-${r.occurred_at}-${r.subject_id}`,
              at: r.occurred_at,
              what: `${r.action === "team.grant" ? "Granted to" : "Revoked from"} ${r.subject_id} by ${whoWords(r)}`,
              change: <a href={href({ page: "teams", team: r.subject_id, tab: "access" })}>{r.subject_id}'s access</a>,
            });
          }
          rows.sort((a, b) => b.at.localeCompare(a.at));
          return rows.length === 0 ? (
            <Empty title="Nothing recorded yet">The audit holds no change to {name}, no grant of it and no version on its channel.</Empty>
          ) : (
            <div className="scroll">
              <table className="history">
                <thead>
                  <tr>
                    <th>When</th>
                    <th>What</th>
                    <th>Change</th>
                  </tr>
                </thead>
                <tbody>
                  {rows.map((r) => (
                    <tr key={r.key}>
                      <td className="mono">{when(r.at)}</td>
                      <td>{r.what}</td>
                      <td>{r.change}</td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          );
        }}
      </Loaded>
    </>
  );
}

/**
 * The profile in effect, field by field, with the profile each came from: a list's hosts
 * and the MCP servers each have their own row, since they can come from several.
 */
function WhereFrom({ name, effective }: { name: string; effective: EffectiveProfile }): JSX.Element {
  return (
    <>
      <Region>Where each field comes from</Region>
      <p className="note">
        {effective.chain.length > 1 ? `${effective.chain.join(" → ")}. ` : ""}
        What {name} sets is its own; the rest is the profile it extends, as it is now. Hosts and MCP servers are added to the parent's, a ceiling only narrows, and the parent's forbids hold. Its model key, its identities at MCP servers and its grants are never inherited.
      </p>
      <div className="scroll">
        <table className="where-from">
          <thead>
            <tr>
              <th>Field</th>
              <th>In effect</th>
              <th>From</th>
            </tr>
          </thead>
          <tbody>
            {effective.fields.map((f, i) => (
              <tr key={`${f.path}-${i}`}>
                <td className="mono">{f.path}</td>
                <td className="mono">{show(f.value)}</td>
                <td>{f.from === name ? <span>{f.from}</span> : <a href={href({ page: "profiles", path: [f.from] })}>{f.from}</a>}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
    </>
  );
}

/** Each action, as a profile's page and editor head its list and say what it does in a session on it. */
const PROFILE_ACTION: ActionWords = {
  deny: { title: "Refused", does: "A call a deny rule matches is refused in every session on this profile, whatever a person's own rules allow.", article: "a" },
  ask: { title: "Asked", does: "A call an ask rule matches asks a person first in every session on this profile, whatever auto_approve or a person's own allow says.", article: "an" },
  allow: {
    title: "Allowed",
    does: "A call an allow rule matches runs unasked, unless the organisation's rules or a person's own are stricter, or a person must answer it.",
    article: "an",
  },
};

/** The profile each rule in effect came from, by action, from the effective view's fields. */
function rulesFrom(fields: EffectiveProfile["fields"] | null): Record<RuleAction, Map<string, string>> {
  const out = { deny: new Map(), ask: new Map(), allow: new Map() } as Record<RuleAction, Map<string, string>>;
  for (const f of fields ?? []) {
    const action = f.path.startsWith("spec.permissions.") ? (f.path.slice("spec.permissions.".length) as RuleAction) : null;
    if (action && action in out && typeof f.value === "string") out[action].set(f.value, f.from);
  }
  return out;
}

/** The permission rules a profile's sessions run under, each with the profile it came from where it extends another. */
function RulesInEffect({ name, parent, spec, fields }: { name: string; parent: string | null; spec: Record<string, unknown>; fields: EffectiveProfile["fields"] | null }): JSX.Element {
  const rules = rulesIn(spec["permissions"]);
  const from = rulesFrom(fields);
  const total = RULE_ACTIONS.reduce((n, a) => n + rules[a].length, 0);
  return (
    <>
      <p className="note">
        Every session on it runs under these beside the organisation's rules and the person's own, and for each call the strictest that matches holds: nobody's own rules loosen them.
        {parent ? ` It has ${parent}'s and adds its own; it cannot take one of ${parent}'s away.` : ""}
      </p>
      {total === 0 ? (
        <p className="hint">None: the organisation's rules and each person's own decide.</p>
      ) : (
        <Fields
          rows={RULE_ACTIONS.map((a): [string, JSX.Element] => [
            PROFILE_ACTION[a].title,
            rules[a].length === 0 ? (
              <span className="muted">none</span>
            ) : (
              <ul className="plain rules-in-effect" aria-label={`${a} rules`}>
                {rules[a].map((r) => {
                  const source = from[a].get(r);
                  return (
                    <li key={r}>
                      <code>
                        {a} {r}
                      </code>
                      {parent && source && (
                        <span className="hint">
                          {" "}
                          — {source === name ? "its own" : <>from <a href={href({ page: "profiles", path: [source] })}>{source}</a></>}
                        </span>
                      )}
                    </li>
                  );
                })}
              </ul>
            ),
          ])}
        />
      )}
    </>
  );
}

/** A profile's monthly budget in effect, whose it is, and what its sessions have used of it this month. */
function BudgetLine({ name, budget }: { name: string; budget: ProfileDetail["budget"] }): JSX.Element {
  if (!budget?.budget_micros) return <>no ceiling: its sessions spend what their people and teams have</>;
  const used = budget.spent_micros + budget.reserved_micros;
  return (
    <>
      {moneyWords(budget.budget_micros)} a month
      {budget.set_by && budget.set_by !== name && (
        <>
          , from <a href={href({ page: "profiles", path: [budget.set_by] })}>{budget.set_by}</a>
        </>
      )}
      <span className="hint">
        {" "}
        {moneyWords(budget.spent_micros)} spent this month{budget.reserved_micros ? `, ${moneyWords(budget.reserved_micros)} held by running sessions` : ""}; {moneyWords(Math.max(budget.budget_micros - used, 0))} left. It turns over on the 1st, in UTC.
      </span>
    </>
  );
}

const KIND_WORDS: Record<string, string> = { agents: "agent", skills: "skill", mcp_servers: "MCP server", acp_agents: "ACP agent" };

/**
 * The toolkit a profile's pods load, entry by entry, with the profile whose channel gave
 * each: one channel's as it is, or the one the plane composes from the channels of its chain.
 */
function BundleInEffect({ name, bundle }: { name: string; bundle: EffectiveBundle }): JSX.Element {
  return (
    <>
      <p className="note">
        {bundle.composed ? (
          <>
            One toolkit, composed by the plane from{" "}
            {bundle.layers.map((l, i) => (
              <span key={`${l.profile}-${l.channel ?? "servers"}`}>
                {i > 0 && " and "}
                {l.organisation && l.channel ? (
                  <>
                    <a href={href({ page: "bundles", path: [l.channel] })}>{l.channel}</a> (the organisation's)
                  </>
                ) : l.channel ? (
                  `${l.channel} (${l.profile}'s)`
                ) : (
                  `${l.profile}'s own servers`
                )}
              </span>
            ))}
            : each agent, skill and server is added to the ones above it, and replaces one of the same name only where it says override: true. A publish to any of these channels reaches {name}'s pods, and keeps the servers a profile wrote itself.
          </>
        ) : (
          `${bundle.channel}'s, as it is published.`
        )}
        {bundle.hash && <span className="mono"> {bundle.hash}</span>}
      </p>
      {bundle.entries.length === 0 ? (
        <Empty title="Nothing published">Its pods have the built-in agents and nothing else until one of these channels publishes.</Empty>
      ) : (
        <div className="scroll">
          <table className="bundle-in-effect">
            <thead>
              <tr>
                <th>Kind</th>
                <th>Name</th>
                <th>From</th>
              </tr>
            </thead>
            <tbody>
              {bundle.entries.map((e) => (
                <tr key={`${e.kind}-${e.name}`}>
                  <td>{KIND_WORDS[e.kind] ?? e.kind}</td>
                  <td className="mono">{e.name}</td>
                  <td>
                    {e.organisation && e.channel ? (
                      <a href={href({ page: "bundles", path: [e.channel] })}>the organisation</a>
                    ) : e.from === name ? (
                      <span>{e.from}</span>
                    ) : (
                      <a href={href({ page: "profiles", path: [e.from] })}>{e.from}</a>
                    )}
                    <span className="hint">{e.channel ? ` on ${e.channel}` : ", its own"}</span>
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
      {bundle.problems.length > 0 && (
        <ul className="effects">
          {bundle.problems.map((w) => (
            <li key={w}>{w}</li>
          ))}
        </ul>
      )}
    </>
  );
}

/** A policy violation in words: the plane's sentence, or the parts of one it sent. */
function violation(v: unknown): string {
  if (typeof v === "string") return v;
  if (typeof v === "object" && v !== null && typeof (v as { message?: unknown }).message === "string") return (v as { message: string }).message;
  return show(v);
}

// -- the editor --------------------------------------------------------------------------

/** The spec paths the editor writes. Everything else the spec holds is carried through a save as it was loaded. */
const FORM_PATHS = [
  ["llm", "endpoint"],
  ["llm", "provider"],
  ["llm", "model"],
  ["llm", "smallModel"],
  ["llm", "maxTokens"],
  ["llm", "maxEffort"],
  ["llm", "secretRef"],
  ["egress", "fqdns"],
  ["egress", "gitHosts"],
  ["storage"],
  ["mcpServers"],
  ["configBundleChannel"],
  ["orgMount"],
  ["repositoryOverridesBundle"],
  ["personalTools"],
  ["memoryProposals"],
  ["github", "allowPublic"],
  ["github", "denyPaths"],
  ["github", "maxPushes"],
  ["github", "maxRuns"],
  ["github", "maxRepositories"],
  ["github", "maxAttempts"],
  ["permissions"],
  ["sensitive"],
];

/** What the plane writes into the resource itself: never sent back, and refused if it were. */
const NOT_SENT = ["replicas", "sessionsPerPod", "resources", "teams", "image"];

type Plain = Record<string, unknown>;

const isPlain = (v: unknown): v is Plain => typeof v === "object" && v !== null && !Array.isArray(v);

function without(map: Plain, [key, ...rest]: string[]): Plain {
  if (key === undefined) return map;
  if (rest.length === 0) {
    const { [key]: _gone, ...kept } = map;
    return kept;
  }
  const inner = map[key];
  return isPlain(inner) ? { ...map, [key]: without(inner, rest) } : map;
}

/** The loaded spec without what the form writes or the plane does: what a save carries as it was. */
export function keptOf(spec: Plain): Plain {
  const dropped = Object.fromEntries(Object.entries(spec).filter(([k]) => !NOT_SENT.includes(k)));
  return FORM_PATHS.reduce(without, dropped);
}

function deepMerge(under: Plain, over: Plain): Plain {
  const out: Plain = { ...under };
  for (const [k, v] of Object.entries(over)) out[k] = isPlain(out[k]) && isPlain(v) ? deepMerge(out[k] as Plain, v) : v;
  return out;
}

/** Absent, not empty: a blank field is one nobody filled in, and the branch it is in goes if nothing under it is set. */
function compact(map: Plain): Plain {
  return Object.fromEntries(
    Object.entries(map).filter(([, v]) => !(v === undefined || v === null || v === "" || (Array.isArray(v) && v.length === 0) || (isPlain(v) && Object.keys(v).length === 0))),
  );
}

const split = (text: string): string[] => text.split(/[\s,]+/).filter(Boolean);

function whole(text: string): number | null {
  const t = text.trim();
  return /^\d+$/.test(t) ? Number(t) : null;
}

/** Dollars typed, as the plane's millionths: null for blank, NaN for what is not an amount. */
export function budgetMicros(text: string): number | null {
  const t = text.trim();
  if (t === "") return null;
  return /^\d+(\.\d{1,6})?$/.test(t) ? Math.round(Number(t) * 1_000_000) : NaN;
}

/** Millionths as dollars for a field to hold: empty for none. */
function dollars(micros: unknown): string {
  return typeof micros === "number" && micros > 0 ? String(micros / 1_000_000) : "";
}

/** The `llm` fields a profile may set only beside `llm.endpoint`, as the plane names them. */
/** The reasoning effort's words, least first: what `llm.maxEffort` may be. */
const EFFORTS = ["none", "minimal", "low", "medium", "high", "xhigh", "max"];
const LLM_FIELDS = ["provider", "model", "smallModel", "secretRef", "prices", "maxTokens", "maxEffort"];

/**
 * The plane's rule, said at the field before anything is sent: every `llm` field but the
 * endpoint needs `llm.endpoint`, since the pods are given the model settings only with one.
 * Prices count though the form has no field for them: they are carried from the loaded spec.
 */
export function llmWithoutEndpoint(llm: Plain): string | null {
  const set = LLM_FIELDS.filter((f) => !(llm[f] === undefined || llm[f] === null || llm[f] === "" || (isPlain(llm[f]) && Object.keys(llm[f] as Plain).length === 0))).map((f) => `llm.${f}`);
  if (set.length === 0 || (typeof llm["endpoint"] === "string" && llm["endpoint"] !== "")) return null;
  const listed = set.length === 1 ? set[0] : `${set.slice(0, -1).join(", ")} and ${set.at(-1)}`;
  return `${listed} ${set.length === 1 ? "is" : "are"} set without an endpoint. The pods are given the model settings only with one, and would run on Troupe's built-in model settings instead: set the endpoint, or take ${set.length === 1 ? "it" : "them"} out.`;
}

interface Form {
  name: string;
  /** The profile this one extends, or empty for none. */
  extends: string;
  image: string;
  sizeClass: string;
  maxSessions: string;
  /** The monthly budget, in dollars as typed; empty is none, or the parent's. */
  budget: string;
  warmWorkers: string;
  endpoint: string;
  provider: string;
  model: string;
  smallModel: string;
  /** The most output tokens one model call asks for, as typed; empty is the default, or the parent's. */
  maxTokens: string;
  /** The highest reasoning effort a session may ask for; empty is no limit, or the parent's. */
  maxEffort: string;
  secretName: string;
  secretKey: string;
  fqdns: string;
  gitHosts: string;
  storageClass: string;
  channel: string;
  /** `null` is the parent's, offered only to a profile that extends one: a switch it does not set. */
  orgMount: boolean | null;
  repositoryOverridesBundle: boolean | null;
  forbidPersonalTools: boolean | null;
  /** Whether its sessions may propose to a team's or the organisation's memory; false refuses them. */
  memoryProposals: boolean | null;
  /** The fix loop's policy on GitHub: public repositories, paths a push never carries, its caps. */
  allowPublic: boolean | null;
  denyPaths: string;
  maxPushes: string;
  maxRuns: string;
  /** How many repositories a session may hold, and runs on one issue, as typed; empty is Troupe's default, or the parent's. */
  maxRepositories: string;
  maxAttempts: string;
  /** `sensitive.sharing`: `allow`, `ask` or `deny`; empty is allow, or the parent's. */
  sharing: string;
}

const SERVER_FIELDS = ["name", "url", "credentialRef", "header", "timeoutMs"] as const;
// What a server row has a control for: its text fields and the switch.
const SERVER_KEYS = [...SERVER_FIELDS, "actingFor"] as const;
const ACTING_FOR_HINT =
  "Only on a server the profile calls as itself (credentialMode client_credentials): each call in a turn with a person or a team behind it also carries an assertion the plane signs naming them, so the server shows the profile only what they may see. A repository trigger's calls name nobody.";

function formOf(detail: ProfileDetail | null): Form {
  const spec = detail?.spec ?? {};
  const text = (v: unknown) => (v === undefined || v === null ? "" : String(v));
  const lines = (v: unknown) => (Array.isArray(v) ? v.join("\n") : text(v));
  // What the profile wrote itself, which for one that extends another is not what is in
  // effect: loaded from there, a save sends back only what it sets, and keeps following.
  const written = detail?.written ?? null;
  const parent = typeof written?.extends === "string" ? written.extends : "";
  const own = (key: string, value: boolean): boolean | null => (parent && !(key in spec) ? null : value);
  return {
    name: detail?.profile.name ?? "",
    extends: parent,
    image: text(written ? written.image : detail?.profile.image),
    sizeClass: text(written ? written.size_class : (detail?.profile["size_class"] ?? "standard")) || (parent ? "" : "standard"),
    maxSessions: text(written ? written.max_sessions : detail?.profile["max_sessions"]),
    budget: dollars(written ? written.budget_micros : detail?.profile["budget_micros"]),
    warmWorkers: text((written ? written.warm_workers : detail?.profile["warm_workers"]) ?? (detail ? 0 : 1)),
    endpoint: text(at(spec, "llm.endpoint")),
    provider: text(at(spec, "llm.provider")),
    model: text(at(spec, "llm.model")),
    smallModel: text(at(spec, "llm.smallModel")),
    maxTokens: text(at(spec, "llm.maxTokens")),
    maxEffort: text(at(spec, "llm.maxEffort")),
    secretName: text(at(spec, "llm.secretRef.name")),
    secretKey: text(at(spec, "llm.secretRef.key")),
    fqdns: lines(at(spec, "egress.fqdns")),
    gitHosts: lines(at(spec, "egress.gitHosts")),
    storageClass: text(at(spec, "storage.storageClassName")),
    channel: text(spec["configBundleChannel"]),
    orgMount: own("orgMount", spec["orgMount"] === true),
    repositoryOverridesBundle: own("repositoryOverridesBundle", spec["repositoryOverridesBundle"] === true),
    forbidPersonalTools: own("personalTools", spec["personalTools"] === "forbid"),
    memoryProposals: own("memoryProposals", spec["memoryProposals"] !== false),
    allowPublic: parent && at(spec, "github.allowPublic") === undefined ? null : at(spec, "github.allowPublic") === true,
    denyPaths: lines(at(spec, "github.denyPaths")),
    maxPushes: text(at(spec, "github.maxPushes")),
    maxRuns: text(at(spec, "github.maxRuns")),
    maxRepositories: text(at(spec, "github.maxRepositories")),
    maxAttempts: text(at(spec, "github.maxAttempts")),
    sharing: text(at(spec, "sensitive.sharing")),
  };
}

/**
 * The profile the form describes, as `admin.profile.put` takes it: what the form says,
 * merged key by key over what was loaded without the form's paths, so nothing the form
 * has no field for is lost. Exported for the test that holds the mapping.
 */
export function draftOf(
  form: Form,
  servers: Plain[],
  kept: Plain,
  rules: RuleLists = { deny: [], ask: [], allow: [] },
  sensitive: RuleLists<SensitiveList> = { markedBy: [], deny: [] },
): ProfileWrite {
  const typed = compact({
    llm: compact({
      endpoint: form.endpoint.trim(),
      provider: form.provider.trim(),
      model: form.model.trim(),
      smallModel: form.smallModel.trim(),
      maxTokens: whole(form.maxTokens),
      maxEffort: form.maxEffort,
      secretRef: compact({ name: form.secretName.trim(), key: form.secretKey.trim() }),
    }),
    egress: compact({ fqdns: split(form.fqdns), gitHosts: split(form.gitHosts) }),
    storage: compact({ storageClassName: form.storageClass.trim() }),
    mcpServers: servers
      .map((s) => compact(Object.fromEntries(Object.entries(s).map(([k, v]) => [k, k === "timeoutMs" ? (typeof v === "number" ? v : whole(String(v ?? ""))) : v]))))
      .filter((s) => typeof s["url"] === "string" && s["url"] !== ""),
    configBundleChannel: form.channel.trim(),
    // Written whichever way they are: false is a value here, and an absent one could never be turned off from this form.
    // Left out only where a profile that extends another has them from its parent.
    orgMount: form.orgMount ?? undefined,
    repositoryOverridesBundle: form.repositoryOverridesBundle ?? undefined,
    personalTools: form.forbidPersonalTools === null ? undefined : form.forbidPersonalTools ? "forbid" : "allow",
    // Absent is the platform setting deciding, so true is sent only where it is the profile's own choice under a parent.
    memoryProposals: form.memoryProposals === false ? false : form.memoryProposals === true && form.extends.trim() ? true : undefined,
    github: compact({
      // Absent is false, so false is sent only where a parent's true would otherwise hold.
      allowPublic: form.allowPublic === true ? true : form.allowPublic === false && form.extends.trim() ? false : undefined,
      denyPaths: form.denyPaths
        .split("\n")
        .map((p) => p.trim())
        .filter(Boolean),
      maxPushes: whole(form.maxPushes),
      maxRuns: whole(form.maxRuns),
      maxRepositories: whole(form.maxRepositories),
      maxAttempts: whole(form.maxAttempts),
    }),
    // Only the lists that hold a rule, and no key at all when none does.
    permissions: ruleSetOf(rules),
    // A sensitive session's lists and sharing rule; absent sharing is allow, or the parent's.
    sensitive: compact({ markedBy: sensitive.markedBy, deny: sensitive.deny, sharing: form.sharing || undefined }),
  });
  return {
    name: form.name.trim(),
    // Always sent: a write without it extends nothing.
    extends: form.extends.trim() || null,
    image: form.image.trim(),
    // Null where it is the parent's, so a class this profile set before is taken away.
    size_class: form.sizeClass || null,
    // Sent when blank too, as null: a ceiling taken away is a change.
    max_sessions: whole(form.maxSessions),
    budget_micros: budgetMicros(form.budget),
    warm_workers: whole(form.warmWorkers) ?? 0,
    spec: compact(deepMerge(kept, typed)),
  };
}

/** A profile's name, as a Kubernetes resource is named. */
const NAME = /^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$/;

/** The two size classes, for a plane that does not list them. */
const FALLBACK_SIZES = [
  { name: "standard", sessions_per_worker: 4, summary: "Several sessions share a worker." },
  { name: "heavy", sessions_per_worker: 2, summary: "Fewer sessions to a worker, each with more CPU, memory and disk." },
];

/** What the chosen provider type asks of the rest of the form, in the plane's own words for it. */
function providerHint(listed: boolean, type: ProviderTypeChoice | null): string {
  if (!listed) return "The API the endpoint speaks, as the plane names its provider types: openai for Chat Completions, which a gateway serves, anthropic for the Messages API.";
  if (!type) return "The API the endpoint speaks. The plane's list: a model setting with no provider is Troupe's own.";
  const where =
    type.url === "required"
      ? ` ${type.name} has no address of its own: the endpoint is required${type.url_example ? `, like ${type.url_example}` : ""}.`
      : type.url === "server" && type.default_url
        ? ` Usually at ${type.default_url}.`
        : "";
  const key = type.key === "none" ? ` ${type.name} takes no key, so the credential is left empty.` : "";
  return `${type.summary}${where}${key}`;
}

export function ProfileEditor({
  detail,
  names,
  onCancel,
  onConfirm,
}: {
  detail: ProfileDetail | null;
  names: string[];
  onCancel: () => void;
  onConfirm: (draft: ProfileWrite) => Promise<void>;
}): JSX.Element {
  const { admin } = useConsole();
  const creating = detail === null;
  const [form, setForm] = useState<Form>(() => formOf(detail));
  // Each row as it was loaded; the form's fields go over it, so a server's credential settings survive an edit to its URL.
  const [servers, setServers] = useState<Plain[]>(() => ((detail?.spec?.["mcpServers"] ?? []) as Plain[]).map((s) => ({ ...s })));
  const [kept] = useState<Plain>(() => keptOf(detail?.spec ?? {}));
  // The profile's own rules, as it wrote them: for one that extends another, not its parent's.
  const [had] = useState<RuleLists>(() => rulesIn(detail?.spec?.["permissions"]));
  const [rules, setRules] = useState<RuleDraft>(() => draftOfRules(had));
  // A sensitive session's two lists, as the profile wrote them (troupe #1239).
  const [sensitive, setSensitive] = useState<RuleDraft<SensitiveList>>(() => draftOfRules(listsIn(detail?.spec?.["sensitive"], SENSITIVE_LISTS)));
  const [checked, setChecked] = useState<Record<number, { host: string; allowed: boolean } | string>>({});
  const [preview, setPreview] = useState<{ lines: DiffLine[]; effects: string[] } | null>(null);
  const [asking, setAsking] = useState(false);
  const [error, setError] = useState<unknown>(null);
  // The provider types and size classes the plane checks a profile against, so the form
  // offers those rather than free text. A plane older than the method answers neither,
  // and the fields fall back to what this console knows.
  const [choicesLoad] = useLoad(() => admin.profileChoices().catch(() => null), [admin]);
  const choices = choicesLoad.state === "ready" ? choicesLoad.data : null;
  const sizes = choices?.size_classes ?? FALLBACK_SIZES;
  const providerType = choices?.provider_types.find((t) => t.name === form.provider.trim()) ?? null;
  // The profiles it may extend: every other one. A plane that cannot list them leaves a name to type.
  const [othersLoad] = useLoad(() => admin.profiles().catch(() => null), [admin]);
  const others = othersLoad.state === "ready" && othersLoad.data ? othersLoad.data.map((p) => p.name).filter((n) => n !== form.name.trim()) : null;
  const parent = form.extends.trim();
  const theirs = parent ? `empty: ${parent}'s` : null;

  const draft = draftOf(form, servers, kept, rulesOfDraft(rules), rulesOfDraft(sensitive));
  const markedProblem = sensitiveProblem(rulesOfDraft(sensitive));
  const llm = (draft.spec?.["llm"] ?? {}) as Plain;
  // A profile that extends another may have its endpoint from it; the plane judges the profile in effect.
  const llmProblem = parent ? null : llmWithoutEndpoint(llm);
  const nameProblem = creating
    ? form.name.trim() === ""
      ? null
      : names.includes(form.name.trim())
        ? `${form.name.trim()} is a profile already; open it to change it.`
        : NAME.test(form.name.trim())
          ? null
          : "Lowercase letters, digits and dashes, starting and ending with a letter or digit: it is the name of a resource in the cluster."
    : null;
  const budgetProblem = Number.isNaN(draft.budget_micros) ? "An amount in dollars, like 500 or 120.50." : null;
  const blocked =
    Boolean(llmProblem || nameProblem || budgetProblem || markedProblem) || draftInvalid(rules) || draftInvalid(sensitive) || draft.name === "" || (draft.image === "" && !parent);
  // The rules it has from the profile it extends, as the page loaded them: only while it still extends that one.
  const inherited = parent && detail?.written?.extends === parent ? rulesFrom(detail.effective?.fields ?? null) : null;
  const set = (patch: Partial<Form>) => {
    setForm({ ...form, ...patch });
    setError(null);
  };

  if (preview) {
    return (
      <Preview
        title={`profile/${draft.name}`}
        lines={preview.lines}
        effects={preview.effects}
        verb={creating ? `Create ${draft.name}` : "Apply"}
        onCancel={() => setPreview(null)}
        cancel="Back to editing"
        onConfirm={() => onConfirm(draft)}
      />
    );
  }

  return (
    <form
      className="edit grid profile-editor"
      aria-label={creating ? "A new profile" : `Changing ${draft.name}`}
      onSubmit={(e) => {
        e.preventDefault();
        setAsking(true);
        setError(null);
        admin.previewProfile(draft).then(
          (answer) => {
            setAsking(false);
            const lines = linesOf(answer.changes);
            const below = answer.extended_by ?? [];
            // Each profile that extends this one, as the write would leave it, under its own name.
            const theirLines = below.flatMap((b) => linesOf(b.changes).map((l) => ({ ...l, field: `${b.name}: ${l.field}` })));
            setPreview({
              lines: [...lines, ...theirLines],
              effects: [
                ...effectsOf(answer.policy, answer.mode, draft, detail, lines),
                ...capacityEffects(draft.name, answer.capacity),
                ...(answer.problems ?? []).map((p) => `${p}.`),
                ...ruleEffects(draft.name, parent, had, rulesOfDraft(rules)),
                ...belowEffects(draft.name, below),
              ],
            });
          },
          (e: unknown) => {
            setAsking(false);
            setError(e);
          },
        );
      }}
    >
      <Region>What runs</Region>
      <Field label="Name" hint={creating ? "The profile's name, and the name of its resource in the cluster." : "A different name is a different profile, not a rename."} error={nameProblem}>
        {(p) => <input {...p} value={form.name} onChange={(e) => set({ name: e.target.value })} readOnly={!creating} autoComplete="off" spellCheck={false} />}
      </Field>
      <Field
        label="Extends"
        hint={
          parent
            ? `What ${form.name.trim() || "this profile"} leaves empty is ${parent}'s, and follows it: hosts and MCP servers are added to ${parent}'s, a ceiling only narrows, and ${parent}'s forbids hold. Its model key, identities and grants stay its own. A change to ${parent} reaches it after a preview.`
            : "Nothing: every field is this profile's own. Or one profile whose fields it has where it sets none, so a standard can be kept in one place."
        }
      >
        {(p) =>
          others ? (
            <select {...p} value={parent} onChange={(e) => set(extendsChange(e.target.value, form, creating))}>
              <option value="">nothing</option>
              {parent !== "" && !others.includes(parent) && <option value={parent}>{parent}</option>}
              {others.map((n) => (
                <option key={n} value={n}>
                  {n}
                </option>
              ))}
            </select>
          ) : (
            <input {...p} value={form.extends} onChange={(e) => set({ extends: e.target.value })} autoComplete="off" spellCheck={false} />
          )
        }
      </Field>
      <Field label="Image" hint={`repository:tag, or repository@sha256:… A digest pins it; a tag does not. Or release, for the worker image of the release this plane runs.${parent ? ` Empty is ${parent}'s.` : ""}`}>
        {(p) => <input {...p} value={form.image} placeholder={theirs ?? undefined} onChange={(e) => set({ image: e.target.value })} autoComplete="off" spellCheck={false} />}
      </Field>
      <Field
        label="How demanding"
        hint={`${sizes.find((s) => s.name === form.sizeClass)?.summary ?? (parent ? `${parent}'s size class.` : "How many sessions share a worker.")} A question about resources, not safety.`}
      >
        {(p) => (
          <select {...p} value={form.sizeClass} onChange={(e) => set({ sizeClass: e.target.value })}>
            {parent && <option value="">{parent}'s</option>}
            {form.sizeClass !== "" && !sizes.some((s) => s.name === form.sizeClass) && <option value={form.sizeClass}>{form.sizeClass}</option>}
            {sizes.map((s) => (
              <option key={s.name} value={s.name}>
                {s.name} · {count(s.sessions_per_worker, "session")} a worker
              </option>
            ))}
          </select>
        )}
      </Field>
      <Field
        label="Most sessions at once"
        hint={parent ? `How far it may grow, in sessions. Empty is ${parent}'s ceiling; a number above ${parent}'s has ${parent}'s in effect, since a ceiling only narrows.` : "How far it may grow, in sessions. Empty is no ceiling, bounded by the team's budget."}
      >
        {(p) => <input {...p} value={form.maxSessions} placeholder={theirs ?? undefined} onChange={(e) => set({ maxSessions: e.target.value })} inputMode="numeric" />}
      </Field>
      <Field
        label="Monthly budget, in dollars"
        hint={
          parent
            ? `What its sessions may spend in a calendar month, in UTC, whoever starts them. Empty is ${parent}'s; it can only be lower than ${parent}'s, and a higher one is refused.`
            : "What its sessions may spend in a calendar month, in UTC, whoever starts them and in whichever team, beside each person's and team's. Empty is no ceiling."
        }
        error={budgetProblem}
      >
        {(p) => <input {...p} value={form.budget} placeholder={theirs ?? undefined} onChange={(e) => set({ budget: e.target.value })} inputMode="decimal" />}
      </Field>
      <Field label="Workers kept warm" hint="How many stay up when nothing runs. 0 costs the next session a cold start of about half a minute.">
        {(p) => <input {...p} value={form.warmWorkers} onChange={(e) => set({ warmWorkers: e.target.value })} inputMode="numeric" />}
      </Field>

      <Region>The model</Region>
      <Field label="Endpoint" hint="The base URL a session's model calls go to, usually a gateway. Egress must allow its host." error={llmProblem}>
        {(p) => <input {...p} value={form.endpoint} placeholder={theirs ?? undefined} onChange={(e) => set({ endpoint: e.target.value })} autoComplete="off" spellCheck={false} />}
      </Field>
      <Field label="Provider" hint={providerHint(choices !== null, providerType)}>
        {(p) =>
          choices ? (
            <select {...p} value={form.provider.trim()} onChange={(e) => set({ provider: e.target.value })}>
              <option value="">none: Troupe's own model settings</option>
              {form.provider.trim() !== "" && !providerType && <option value={form.provider.trim()}>{form.provider.trim()}</option>}
              {choices.provider_types.map((t) => (
                <option key={t.name} value={t.name}>
                  {t.label} ({t.name})
                </option>
              ))}
            </select>
          ) : (
            <input {...p} value={form.provider} onChange={(e) => set({ provider: e.target.value })} autoComplete="off" spellCheck={false} />
          )
        }
      </Field>
      <Field label="Model" hint="What a session uses for its work.">
        {(p) => <input {...p} value={form.model} placeholder={theirs ?? undefined} onChange={(e) => set({ model: e.target.value })} autoComplete="off" spellCheck={false} />}
      </Field>
      <Field label="Small model" hint="Used only to summarise a long conversation.">
        {(p) => <input {...p} value={form.smallModel} onChange={(e) => set({ smallModel: e.target.value })} autoComplete="off" spellCheck={false} />}
      </Field>
      <Field
        label="Output per model call, in tokens"
        hint={`The most one model call of a session asks for, held to the model's own limit; an agent may ask for less. ${parent ? `Empty is ${parent}'s; a number above ${parent}'s has ${parent}'s in effect.` : "Empty is Troupe's default, 8192."}`}
      >
        {(p) => <input {...p} value={form.maxTokens} placeholder={theirs ?? undefined} onChange={(e) => set({ maxTokens: e.target.value })} inputMode="numeric" />}
      </Field>
      <Field
        label="Most reasoning effort"
        hint={`The highest reasoning effort a session may ask for. ${parent ? `Empty is ${parent}'s; a higher one has ${parent}'s in effect.` : "Empty is no limit."}`}
      >
        {(p) => (
          <select {...p} value={form.maxEffort} onChange={(e) => set({ maxEffort: e.target.value })}>
            <option value="">{theirs ?? "no limit"}</option>
            {EFFORTS.map((w) => (
              <option key={w} value={w}>
                {w}
              </option>
            ))}
          </select>
        )}
      </Field>
      <Field
        label="Credential: secret name"
        hint={`A Secret in the worker's namespace, read by the pod at call time. Nothing here holds its value.${parent ? ` Never ${parent}'s: a key is each profile's own.` : ""}`}
      >
        {(p) => <input {...p} value={form.secretName} onChange={(e) => set({ secretName: e.target.value })} autoComplete="off" spellCheck={false} />}
      </Field>
      <Field label="Credential: key" hint="The key inside that Secret. Empty means api-key.">
        {(p) => <input {...p} value={form.secretKey} onChange={(e) => set({ secretKey: e.target.value })} autoComplete="off" spellCheck={false} />}
      </Field>

      <Region>What the pods may reach</Region>
      <Field label="Allowed hosts" hint={`One per line: the model's endpoint, and anything a skill calls. The cluster's network policy enforces it.${parent ? ` Added to ${parent}'s.` : ""}`}>
        {(p) => <textarea {...p} value={form.fqdns} onChange={(e) => set({ fqdns: e.target.value })} rows={3} spellCheck={false} />}
      </Field>
      <Field label="Git hosts" hint={`One per line: where a session may clone from and push to.${parent ? ` Added to ${parent}'s.` : ""}`}>
        {(p) => <textarea {...p} value={form.gitHosts} onChange={(e) => set({ gitHosts: e.target.value })} rows={3} spellCheck={false} />}
      </Field>
      <Field label="Storage class" hint="Where a worker's disk comes from: one the cluster policy allows. Empty is the cluster's default. Fixed once pods exist.">
        {(p) => <input {...p} value={form.storageClass} onChange={(e) => set({ storageClass: e.target.value })} autoComplete="off" spellCheck={false} />}
      </Field>

      <Region>On GitHub</Region>
      <Field
        label="Public repositories"
        hint={`Whether an unattended run may push to, and open a pull request on, a repository GitHub reports as public. The pod asks GitHub at every push.${parent ? ` If ${parent} refuses them, so does this one, whatever it says.` : ""}`}
      >
        {(p) => (
          <select {...p} value={tri(form.allowPublic)} onChange={(e) => set({ allowPublic: untri(e.target.value) })}>
            {parent && <option value="">{parent}'s</option>}
            <option value="false">refused: private and internal only</option>
            <option value="true">allowed</option>
          </select>
        )}
      </Field>
      <Field label="Paths a push never carries" hint={`One pattern per line, as .gitignore writes them: secrets/, *.tfstate, deploy/**/*.json. Beside ${DENIED_ALWAYS}, which no profile can take away.${parent ? ` Added to ${parent}'s.` : ""}`}>
        {(p) => <textarea {...p} value={form.denyPaths} onChange={(e) => set({ denyPaths: e.target.value })} rows={3} spellCheck={false} />}
      </Field>
      <Field label="Pushes a run may make" hint={`1 to 1000; a run that asks for one more stops, with a comment on its pull request. A team's lower cap holds.${parent ? ` Empty is ${parent}'s; a number above ${parent}'s has ${parent}'s in effect.` : " Empty is no cap of the profile's."}`}>
        {(p) => <input {...p} value={form.maxPushes} placeholder={theirs ?? undefined} onChange={(e) => set({ maxPushes: e.target.value })} inputMode="numeric" />}
      </Field>
      <Field label="Runs on a repository at once" hint={`1 to 1000, across every trigger on this profile; a firing over it is skipped.${parent ? ` Empty is ${parent}'s.` : " Empty is no cap of the profile's."}`}>
        {(p) => <input {...p} value={form.maxRuns} placeholder={theirs ?? undefined} onChange={(e) => set({ maxRuns: e.target.value })} inputMode="numeric" />}
      </Field>
      <Field
        label="Repositories a session may hold"
        hint={`1 to ${HELD_MOST}: each is a clone on the pod's disk.${parent ? ` Empty is ${parent}'s; a number above ${parent}'s has ${parent}'s in effect.` : ` Empty is Troupe's default, ${HELD_DEFAULT}.`}`}
      >
        {(p) => (
          <input {...p} value={form.maxRepositories} placeholder={theirs ?? String(HELD_DEFAULT)} onChange={(e) => set({ maxRepositories: e.target.value })} inputMode="numeric" />
        )}
      </Field>
      <Field
        label="Runs on one issue before it is left for a person"
        hint={`1 to 1000; a person asking again starts the count again. A team's lower cap holds.${parent ? ` Empty is ${parent}'s.` : ` Empty is Troupe's default, ${ATTEMPTS_DEFAULT}.`}`}
      >
        {(p) => (
          <input {...p} value={form.maxAttempts} placeholder={theirs ?? String(ATTEMPTS_DEFAULT)} onChange={(e) => set({ maxAttempts: e.target.value })} inputMode="numeric" />
        )}
      </Field>

      <Region>Permission rules</Region>
      <p className="note">
        Every session on it runs under these beside the organisation's rules and the person's own, the strictest holding for each call.
        {parent ? ` These are ${form.name.trim() || "this profile"}'s own, added to ${parent}'s, which hold whatever it says here.` : ""}
      </p>
      <RuleListsEditor
        draft={rules}
        onChange={(change) => {
          setRules(change);
          setError(null);
        }}
        words={PROFILE_ACTION}
        also={
          parent
            ? (a) => {
                const theirs = inherited ? [...inherited[a].entries()].filter(([, from]) => from !== form.name.trim()).map(([r]) => r) : [];
                return (
                  <p className="note inherited">
                    {theirs.length ? (
                      <>
                        Added to what it has from {parent}:{" "}
                        {theirs.map((r, i) => (
                          <span key={r}>
                            {i > 0 && ", "}
                            <code>{r}</code>
                          </span>
                        ))}
                        .
                      </>
                    ) : (
                      `Added to what it has from ${parent}.`
                    )}
                  </p>
                );
              }
            : undefined
        }
      />

      <Region>Sensitive sessions</Region>
      <p className="note">
        A session becomes sensitive by a call the first list names, or by its owner's hand, and nothing clears it: from then on the second list is refused in it, and sharing it beyond the people who read
        it follows the rule below.{parent ? ` These are added to ${parent}'s; sharing may only be stricter than ${parent}'s.` : ""}
      </p>
      <RuleListsEditor
        draft={sensitive}
        onChange={(change) => {
          setSensitive(change);
          setError(null);
        }}
        words={SENSITIVE_ACTION}
      />
      {markedProblem && (
        <p className="field-error" role="alert">
          {markedProblem}
        </p>
      )}
      <Field
        label="Sharing a sensitive session"
        hint={`Giving it to the team, inviting somebody, a link, or sharing what it published wider. Asked, a team administrator's yes applies it; a link cannot wait and is refused.${parent ? ` A looser word than ${parent}'s does nothing.` : ""}`}
      >
        {(p) => (
          <select {...p} value={form.sharing} onChange={(e) => set({ sharing: e.target.value })}>
            <option value="">{parent ? `${parent}'s` : "allowed (the default)"}</option>
            <option value="allow">allowed, as any session's</option>
            <option value="ask">waits on a team administrator's yes</option>
            <option value="deny">refused: only those who read it now</option>
          </select>
        )}
      </Field>

      <Region>MCP servers</Region>
      <div className="servers">
        {servers.length === 0 && <p className="note">None of its own: sessions get what the toolkit gives them.</p>}
        {servers.map((s, i) => (
          <fieldset key={i} className="server">
            <legend>Server {i + 1}</legend>
            {SERVER_FIELDS.map((f) => (
              <Field key={f} label={SERVER_LABELS[f]} hint={SERVER_HINTS[f]}>
                {(p) => (
                  <input
                    {...p}
                    value={s[f] === undefined || s[f] === null ? "" : String(s[f])}
                    onChange={(e) => {
                      setServers(servers.map((row, j) => (j === i ? { ...row, [f]: e.target.value } : row)));
                      if (f === "url") setChecked({ ...checked, [i]: "" });
                    }}
                    inputMode={f === "timeoutMs" ? "numeric" : undefined}
                    autoComplete="off"
                    spellCheck={false}
                  />
                )}
              </Field>
            ))}
            <label className="inline">
              <input
                type="checkbox"
                checked={s["actingFor"] === true}
                disabled={s["credentialMode"] !== "client_credentials" && s["actingFor"] !== true}
                onChange={(e) =>
                  setServers(
                    servers.map((row, j) => {
                      if (j !== i) return row;
                      const { actingFor: _was, ...rest } = row;
                      return e.target.checked ? { ...rest, actingFor: true } : rest;
                    }),
                  )
                }
              />{" "}
              Name the person behind the turn
            </label>
            <p className="hint">{ACTING_FOR_HINT}</p>
            {Object.keys(s).some((k) => !(SERVER_KEYS as readonly string[]).includes(k)) && (
              <p className="note">
                Kept as it is: {Object.keys(s)
                  .filter((k) => !(SERVER_KEYS as readonly string[]).includes(k))
                  .join(", ")}
                .
              </p>
            )}
            <div className="actions">
              {typeof s["url"] === "string" && s["url"] !== "" && (
                <button
                  type="button"
                  onClick={() =>
                    admin.mcpCheck(String(s["url"])).then(
                      (answer) => setChecked({ ...checked, [i]: answer }),
                      (e: unknown) => setChecked({ ...checked, [i]: describeError(e) }),
                    )
                  }
                >
                  Can a pod reach it?
                </button>
              )}
              <button type="button" onClick={() => setServers(servers.filter((_, j) => j !== i))}>
                Remove server {i + 1}
              </button>
              {checked[i] && (
                <span className="hint" role="status">
                  {typeof checked[i] === "string"
                    ? checked[i]
                    : (checked[i] as { allowed: boolean }).allowed
                      ? `The egress policy allows ${(checked[i] as { host: string }).host}.`
                      : `The egress policy does not allow ${(checked[i] as { host: string }).host}: a session's calls to it would time out.`}
                </span>
              )}
            </div>
          </fieldset>
        ))}
        <button type="button" onClick={() => setServers([...servers, {}])}>
          Add a server
        </button>
      </div>

      <Region>Configuration</Region>
      <Field label="Toolkit channel" hint={parent ? `Which channel's agents, skills and servers its pods follow. Empty is ${parent}'s.` : "Which channel's agents, skills and servers its pods follow. Empty is stable."}>
        {(p) => <input {...p} value={form.channel} placeholder={theirs ?? undefined} onChange={(e) => set({ channel: e.target.value })} autoComplete="off" spellCheck={false} />}
      </Field>
      <Field label="Org volume" hint="Read-only, always: the volume the cluster policy names, for what every team may read.">
        {(p) => (
          <select {...p} value={tri(form.orgMount)} onChange={(e) => set({ orgMount: untri(e.target.value) })}>
            {parent && <option value="">{parent}'s</option>}
            <option value="false">not mounted</option>
            <option value="true">mounted</option>
          </select>
        )}
      </Field>
      <Field
        label="A repository's agents and skills"
        hint={`Whether a working copy's .troupe/agents and .troupe/skills replace the toolkit's of the same name.${parent ? ` If ${parent}'s lose, so do this one's, whatever it says.` : ""}`}
      >
        {(p) => (
          <select {...p} value={tri(form.repositoryOverridesBundle)} onChange={(e) => set({ repositoryOverridesBundle: untri(e.target.value) })}>
            {parent && <option value="">{parent}'s</option>}
            <option value="false">lose to the toolkit's</option>
            <option value="true">replace the toolkit's</option>
          </select>
        )}
      </Field>
      <Field
        label="People's own signed-in tools"
        hint={`Whether a person may offer a session here the MCP servers they signed in to on their own machine.${parent ? ` If ${parent} keeps them off, so does this one, whatever it says.` : ""}`}
      >
        {(p) => (
          <select {...p} value={tri(form.forbidPersonalTools)} onChange={(e) => set({ forbidPersonalTools: untri(e.target.value) })}>
            {parent && <option value="">{parent}'s</option>}
            <option value="false">allowed</option>
            <option value="true">kept off these pods</option>
          </select>
        )}
      </Field>
      <Field
        label="Agents may propose memory"
        hint={`Whether an agent of a session here may propose an entry for its team's or the organisation's memory, for an administrator to accept or decline. Refused, each proposal is refused in words and nothing is kept; the platform setting of the same name switches them off everywhere.${parent ? ` If ${parent}'s are refused, so are this one's, whatever it says.` : ""}`}
      >
        {(p) => (
          <select {...p} value={tri(form.memoryProposals)} onChange={(e) => set({ memoryProposals: untri(e.target.value) })}>
            {parent && <option value="">{parent}'s</option>}
            <option value="true">as the platform setting says</option>
            <option value="false">refused for its sessions</option>
          </select>
        )}
      </Field>

      {Object.keys(kept).length > 0 && (
        <p className="note kept">
          Carried through unchanged, with no field here: {leaves(kept)
            .filter(([, v]) => !(isPlain(v) && Object.keys(v).length === 0))
            .map(([path]) => path)
            .join(", ")}
          .
        </p>
      )}
      {error !== null && (
        <p className="field-error" role="alert">
          {describeError(error)}
        </p>
      )}
      <div className="actions">
        <button type="submit" className="primary" disabled={blocked || asking}>
          {asking ? "Asking the plane…" : "Preview"}
        </button>
        <button type="button" onClick={onCancel}>
          Cancel
        </button>
      </div>
    </form>
  );
}

const SERVER_LABELS: Record<(typeof SERVER_FIELDS)[number], string> = {
  name: "Name",
  url: "URL",
  credentialRef: "Credential variable",
  header: "Header",
  timeoutMs: "Timeout (ms)",
};

const SERVER_HINTS: Record<(typeof SERVER_FIELDS)[number], string> = {
  name: "What sessions call it.",
  url: "https:// or a cluster-internal http:// .svc address.",
  credentialRef: "The environment variable the pod finds its token in; the token is a Secret the operator mounts.",
  header: "Where the token goes. Empty is authorization.",
  timeoutMs: "Empty is 30000.",
};

/**
 * The form once it extends `parent`, or nothing. A new profile that comes to extend one
 * leaves its class and switches to it, since it has set none yet; one that stops extending
 * has to say each of them itself, and starts from what it had.
 */
function extendsChange(parent: string, form: Form, creating: boolean): Partial<Form> {
  if (parent === "") {
    return {
      extends: "",
      sizeClass: form.sizeClass || "standard",
      orgMount: form.orgMount ?? false,
      repositoryOverridesBundle: form.repositoryOverridesBundle ?? false,
      forbidPersonalTools: form.forbidPersonalTools ?? false,
      memoryProposals: form.memoryProposals ?? true,
      allowPublic: form.allowPublic ?? false,
    };
  }
  return creating && form.extends === "" ? { extends: parent, sizeClass: "", orgMount: null, repositoryOverridesBundle: null, forbidPersonalTools: null, memoryProposals: null, allowPublic: null } : { extends: parent };
}

/** A switch as a select's value: empty is the parent's. */
const tri = (v: boolean | null): string => (v === null ? "" : String(v));
const untri = (v: string): boolean | null => (v === "" ? null : v === "true");

/** What the rules a write adds and takes away do in the sessions on the profile, in words. */
function ruleEffects(name: string, parent: string, had: RuleLists, now: RuleLists): string[] {
  return RULE_ACTIONS.flatMap((a) => [
    ...now[a]
      .filter((r) => !had[a].includes(r))
      .map((r) =>
        a === "deny"
          ? `Every session on ${name} refuses ${r}, whatever a person's own rules allow.`
          : a === "ask"
            ? `Every session on ${name} asks a person before ${r}, whatever auto_approve or a person's own allow says.`
            : `Every session on ${name} may run ${r} unasked, unless the organisation's rules or a person's own are stricter, or a person must answer it.`,
      ),
    ...had[a]
      .filter((r) => !now[a].includes(r))
      .map((r) => `${r} is no longer one of ${name}'s own ${a} rules${parent ? `, though ${parent}'s still hold` : ""}.`),
  ]);
}

/**
 * A ceiling above what the profile's pods could run at once, in a sentence with both
 * numbers: saved either way, as a limit and not a promise. Nothing where the plane knows
 * no most for its pods, or answers no capacity at all.
 */
function capacityEffects(name: string, capacity: ProfilePreview["capacity"]): string[] {
  const line = capacity ? ceilingAboveWords(name, capacity.max_sessions, capacity.at_once) : null;
  return line ? [line] : [];
}

/** What a write does to each profile that extends the one written, in words. */
function belowEffects(name: string, below: ProfileBelow[]): string[] {
  return below.map((b) => {
    if (b.problem) return `The plane will refuse this: ${b.name} extends ${name}, and with this change it would not be saved: ${b.problem}.`;
    const moved = Object.keys(b.changes ?? {});
    return moved.length
      ? `${b.name} extends ${name}: applying writes it again with ${moved.join(", ")} as above, and its pods roll as for any change to it.`
      : `${b.name} extends ${name}, and nothing it has in effect changes.`;
  });
}

function effectsOf(policy: { "allowed?": boolean; violations: unknown[] }, mode: string, draft: ProfileWrite, detail: ProfileDetail | null, lines: DiffLine[]): string[] {
  const out: string[] = [];
  if (!policy["allowed?"]) for (const v of policy.violations) out.push(`The plane will refuse this: ${violation(v)}.`);
  const theirs = lines.filter((l) => NOT_SENT.includes(l.field.split(".")[1] ?? "") && l.field.startsWith("spec.")).map((l) => l.field);
  if (theirs.length) out.push(`${theirs.join(", ")} ${theirs.length === 1 ? "is" : "are"} the plane's to write, from the size class and what runs: not sent back, and written again by the plane.`);
  out.push(mode === "direct" ? "Applying changes the cluster now. Running sessions keep the pods they are on." : "This plane did not say how it provisions; applying may not reach the cluster.");
  if (detail === null) out.push(`No team may use ${draft.name} until a platform admin grants it to one, on the team's Access tab.`);
  const budget = draft.budget_micros ?? null;
  // What it wrote itself, as the form loaded it: for one that extends another, not what it has in effect.
  const had = detail ? ((detail.written ? (detail.written.budget_micros ?? null) : (detail.profile.budget_micros ?? null)) as number | null) : null;
  if (budget !== had && !Number.isNaN(budget))
    out.push(budget ? `Its sessions may spend ${moneyWords(budget)} a month from now; a session that would go past it is refused, and told it is ${draft.name}'s budget.` : draft.extends ? `It has ${draft.extends}'s monthly budget from now, if ${draft.extends} has one.` : "Its sessions have no monthly budget of their own from now.");
  const channel = String(draft.spec?.["configBundleChannel"] ?? "stable");
  if (detail && channel !== String(detail.spec?.["configBundleChannel"] ?? detail.bundle?.channel ?? "stable")) out.push(`Its pods follow ${channel} from now, and are told to update.`);
  return out;
}
