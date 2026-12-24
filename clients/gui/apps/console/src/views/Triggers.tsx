// Triggers: a team's list, a trigger read whole, and making, changing, pausing and
// deleting one.
//
// A trigger fires a session unattended, on a schedule, from a webhook or by hand, as one of
// its team's service principals. The list is per team: a platform admin picks any team, a
// team admin their own, as the plane answers each. A trigger's page reads every field the
// plane keeps of it, and every revision of its document with what each one said.
//
// A new trigger, a change, a pause and a resume are each previewed, field by field, and
// confirmed plainly, since each can be changed back; deleting one takes its runs with it
// and is confirmed by typing its name. A change sends only the fields that moved, as the
// plane takes a put on an existing trigger, so a field this form does not show (its terms,
// who is told) is left as it is. Each is shown as the audit recorded it. On a plane in
// `gitops` mode whose repository holds the triggers they are resources there: shown
// locked, with where they come from, and nothing offers a write. A gitops plane whose
// deployment left the triggers to the plane is a direct plane's page (troupe #1316). A new webhook trigger is made with its key,
// which is shown once, with a button that copies it; a trigger on a GitHub repository is
// fired by the App's signed deliveries and has none.
//
// A webhook trigger may also check a sender's signature beside its key, for a sender that
// signs its deliveries and sets no Authorization header: the form offers the three schemes
// the plane checks, the header for the one that names its own, and a place to paste the
// secret where the sender issues it. A secret the plane mints is shown once, as the key is;
// the trigger's page says the scheme and the header beside its URL, and never the secret.
//
// Running one now, by hand, is a plain confirm that says what it starts and spends, and the
// run it makes is linked on Runs. Rotating a webhook trigger's key is typed by its name,
// after saying that the old key stops working the moment it is done; the new one is shown
// once, as a new trigger's is. Both work on a `gitops` plane too: they are things done with
// a trigger, not changes to what it is, and the key is never in a resource. So does "fix
// this" on a trigger on a GitHub repository: one issue, by its number or its pasted link,
// one run on it, behind a plain confirm that says what the plane checks first.
//
// On a `direct` plane the `Trigger` resources an applier put in the plane's namespace are
// listed beside the team's rows, as in the repository: their source, generation and
// whether they would pass the plane's checks, with the reasons where not. The plane never
// acts on one by itself. Copy makes the row from one (a webhook's key shown once, as a new
// trigger's is); a copied row says where it stands against its resource (from the
// repository at a generation, repository changed with the diff and Re-copy, differs from
// the repository after a console edit, or gone from the repository and still running).

import { useState } from "react";
import type { JSX } from "react";
import { LIFESPAN_CHOICES, RUN_LIFESPAN_WORDS, lifespanOf, ownByLine } from "@troupe/client";
import type { AdminTeam, Lifespan, SignatureSet, Trigger, TriggerCopied, TriggerCopyState, TriggerFired, TriggerKey, TriggerPut, TriggerRepository, TriggerResource, TriggerSignature } from "@troupe/client";
import { go, href } from "../route";
import { recorded, show, useConsole, useLoad } from "../console";
import { AuditNote, DetailList, Empty, Field, Fields, GitopsProblem, Loaded, Locked, Preview, Region, SecretOnce, Status, linesOf, triggersHeld, useChange, when } from "./bits";
import type { DiffLine, Done } from "./bits";

/** The teams this person may see triggers for: every one for a platform admin, their own for a team admin. */
function useTeams(): ReturnType<typeof useLoad<AdminTeam[]>> {
  const { admin } = useConsole();
  return useLoad(() => admin.teams(), [admin]);
}

/** The schemes a sender's signature is checked by, and who signs that way. */
const SCHEMES: Array<{ value: string; words: string }> = [
  { value: "hmac_sha256_hex", words: "an HMAC-SHA256 of the body, as hex, in a header it names (Linear, GitHub-style senders)" },
  { value: "standard_webhooks", words: "Standard Webhooks: webhook-id, webhook-timestamp and webhook-signature (Svix, GitLab)" },
  { value: "slack_v0", words: "Slack's v0 signature in X-Slack-Signature, which also answers Slack's URL check" },
];

/** A signature in words: its scheme and the header it is read from; never the secret. */
function signatureWords(s: { scheme: string; header?: string | undefined } | null | undefined): string {
  if (!s) return "none";
  return `${s.scheme} in ${s.header ?? "its own header"}`;
}

/** What fires it, in words. */
function firedBy(source: Record<string, unknown> | null): string {
  const kind = source?.["kind"];
  if (kind === "schedule") return `on a schedule: ${show(source?.["cron"])} (UTC)`;
  if (kind === "webhook" && source?.["repository"]) {
    const on = [
      source["label"] ? `an issue labelled ${String(source["label"])}` : null,
      source["command"] ? `a comment saying ${String(source["command"])}` : null,
    ].filter(Boolean);
    const swept = source["sweep"]
      ? `; and swept on a schedule, ${String(source["sweep"])} (UTC), for ${source["query"] ? `open issues ${String(source["query"])} finds` : `open issues labelled ${String(source["label"])}`}`
      : "";
    return `by GitHub on ${String(source["repository"])}: ${on.join(", or ") || (swept ? "no delivery" : "nothing yet")}${swept}`;
  }
  if (kind === "webhook") return `by a webhook${source?.["provider"] ? ` from ${String(source["provider"])}` : ""}`;
  if (kind === "manual") return "only by hand";
  return show(kind);
}

/** Which of the two kinds a trigger is; a dash from a plane that does not say. */
function kindOf(kind: Trigger["kind"]): string {
  if (kind === "rerun") return "Rerun of a session";
  return kind === "prompt" ? "A prompt" : "—";
}

function TriggerState({ trigger }: { trigger: Trigger }): JSX.Element {
  if (trigger.gitops?.problem === "refused") {
    return (
      <Status kind="denied" glyph="✕">
        refused
      </Status>
    );
  }
  return trigger.enabled ? (
    <Status kind="running" glyph="●">
      on
    </Status>
  ) : (
    <Status kind="muted" glyph="○">
      paused
    </Status>
  );
}

// -- a team's list -----------------------------------------------------------------------

export function Triggers({ team }: { team: string | null }): JSX.Element {
  const { role } = useConsole();
  const [teams, reloadTeams] = useTeams();
  return (
    <div className="page">
      <p className="lead">A trigger starts a session with nobody watching: on a schedule, from a webhook, or by hand. It runs as one of its team's service principals, on a profile the team is granted.</p>
      <Loaded load={teams} what="the teams" retry={reloadTeams}>
        {(all) => {
          if (all.length === 0) return <Empty title="No team">{role === "platform_admin" ? "A trigger belongs to a team; enable a group as a team first." : "You administer no team."}</Empty>;
          const shown = team && all.some((t) => t.name === team) ? team : all[0]!.name;
          const known = team === null || all.some((t) => t.name === team);
          return (
            <>
              {all.length > 1 && (
                <div className="toolbar">
                  <Field label="Team">
                    {(p) => (
                      <select {...p} value={shown} onChange={(e) => go({ page: "triggers", path: [e.target.value] })}>
                        {all.map((t) => (
                          <option key={t.name} value={t.name}>
                            {t.name}
                          </option>
                        ))}
                      </select>
                    )}
                  </Field>
                </div>
              )}
              {known ? (
                <TeamTriggers team={all.find((t) => t.name === shown)!} key={shown} />
              ) : (
                <Empty title={<>No team called <code>{team}</code></>}>
                  Or not one you administer. <a href={href({ page: "triggers" })}>Triggers</a>
                </Empty>
              )}
            </>
          );
        }}
      </Loaded>
    </div>
  );
}

function TeamTriggers({ team }: { team: AdminTeam }): JSX.Element {
  const { admin } = useConsole();
  // A direct plane also lists what the cluster holds; a plane that cannot answer that
  // (an older one, or one with no cluster) still shows the team's rows.
  const [load, reload] = useLoad(
    () =>
      Promise.all([admin.triggers(team.name), admin.provisioningMode().catch(() => null)]).then(
        async ([listed, mode]) => [listed, mode, triggersHeld(mode) ? null : await admin.triggerRepository(team.name).catch(() => null)] as const,
      ),
    [admin, team.name],
  );
  const [creating, setCreating] = useState(false);
  const [copying, setCopying] = useState<TriggerResource | null>(null);
  const [minted, setMinted] = useState<{ name: string; key: string; url: string } | null>(null);
  const [signed, setSigned] = useState<{ name: string; answer: TriggerPut } | null>(null);
  const { done, apply } = useChange(reload);

  return (
    <Loaded load={load} what={`${team.name}'s triggers`} retry={reload}>
      {([listed, mode, repository]) => {
        const locked = triggersHeld(mode);
        const copies = copiesOf(repository);
        // A gitops listing also carries resources the plane refused and has no trigger for: a name and reasons.
        const triggers = listed.filter((t) => Boolean(t.id));
        const refused = listed.filter((t) => !t.id);
        const source = listed.map((t) => t.gitops?.source).find(Boolean);
        return (
          <>
            {locked && (
              <Locked things="triggers" source={source}>
                <p className="note">Running one by hand and rotating its webhook key still work, from its page: they are things done with a trigger, not what it is.</p>
              </Locked>
            )}
            {done && <AuditNote action={done.action} subject={done.subject} detail={done.detail} />}
            {minted && <KeyOnce name={minted.name} secret={minted.key} url={minted.url} onDone={() => setMinted(null)} />}
            {signed && <SignatureAnswer name={signed.name} answer={signed.answer} onDone={() => setSigned(null)} />}
            {triggers.length === 0 ? (
              <Empty title={<><code>{team.name}</code> has no trigger</>}>{locked ? "A trigger is a manifest in the repository." : "Make one below."}</Empty>
            ) : (
              <div className="scroll">
                <table className="triggers">
                  <thead>
                    <tr>
                      <th>Trigger</th>
                      <th>Kind</th>
                      <th>State</th>
                      <th>Fired</th>
                      <th>Profile</th>
                      <th>Runs as</th>
                      <th>Last fired</th>
                      {copies.size > 0 && <th>Repository</th>}
                    </tr>
                  </thead>
                  <tbody>
                    {triggers.map((t) => (
                      <tr key={t.name}>
                        <td>
                          <a href={href({ page: "triggers", path: [team.name, t.name] })}>{t.name}</a>
                        </td>
                        <td>{kindOf(t.kind)}</td>
                        <td>
                          <TriggerState trigger={t} />
                        </td>
                        <td>{firedBy(t.source)}</td>
                        <td>{show(t.profile)}</td>
                        <td>
                          <span className="mono">{show(t.principal)}</span>
                          {t.own_by && <span className="muted"> · {ownByLine(t.own_by)}</span>}
                        </td>
                        <td>{when(t.last_fired_at)}</td>
                        {copies.size > 0 && <td>{copies.get(t.name) ? <CopyWords copy={copies.get(t.name)!} /> : "—"}</td>}
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            )}
            {refused.map((r) => (
              <div key={r.name} className="card">
                <header>
                  <span className="mono">{r.name}</span>
                  <Status kind="denied" glyph="✕">
                    not in use
                  </Status>
                </header>
                <GitopsProblem gitops={r.gitops} />
              </div>
            ))}
            {repository && (
              <InRepository
                repository={repository}
                busy={copying !== null || creating}
                onCopy={(r) => setCopying(r)}
              />
            )}
            {copying && (
              <Preview
                title={`${again(copying) ? "Re-copy" : "Copy"} ${copying.resource}`}
                lines={copyLines(copying)}
                effects={copyWords(team.name, copying)}
                verb={`${again(copying) ? "Re-copy" : "Copy"} ${copying.name}`}
                onCancel={() => setCopying(null)}
                onConfirm={async () => {
                  const r = copying;
                  // A webhook trigger the copy makes comes back with its key, this once.
                  const write = async (): Promise<TriggerCopied> => {
                    const answer = await admin.copyTrigger(r.resource);
                    if (answer.key) setMinted({ name: r.name, key: answer.key, url: answer.url ?? "" });
                    return answer;
                  };
                  await apply("trigger.copy", `${team.name}/${r.name}`, write, `${r.name} is copied from the repository, at generation ${r.generation ?? "—"}.`, (a) => (a as { changes?: Record<string, unknown> }).changes);
                  setCopying(null);
                }}
              />
            )}
            {!locked && !creating && (
              <button type="button" onClick={() => setCreating(true)}>
                New trigger
              </button>
            )}
            {creating && (
              <TriggerForm
                team={team}
                existing={null}
                names={triggers.map((t) => t.name)}
                onCancel={() => setCreating(false)}
                onConfirm={async (changes, name) => {
                  // A webhook trigger comes back with its key, this once: kept for the panel
                  // below until the person says they have it, and nowhere else.
                  const write = async (): Promise<TriggerPut> => {
                    const answer = await admin.putTrigger({ team: team.name, name, ...changes });
                    if (answer.key) setMinted({ name, key: answer.key, url: answer.url ?? "" });
                    if (answer.signature?.secret || answer.signature_refused) setSigned({ name, answer });
                    return answer;
                  };
                  await apply("trigger.put", `${team.name}/${name}`, write, `${name} is a trigger of ${team.name}.`, (a) => (a as { changes?: Record<string, unknown> }).changes);
                  setCreating(false);
                }}
              />
            )}
          </>
        );
      }}
    </Loaded>
  );
}

/** Where each of the team's rows stands against its resource, by the trigger's name: listed ones and gone ones. */
function copiesOf(repository: TriggerRepository | null): Map<string, TriggerCopyState> {
  const out = new Map<string, TriggerCopyState>();
  if (!repository) return out;
  for (const r of repository.resources) if (r.copy && r.team) out.set(r.name, r.copy);
  for (const g of repository.gone) out.set(g.name, g);
  return out;
}

/** A copied row's state, in words. */
function CopyWords({ copy }: { copy: TriggerCopyState }): JSX.Element {
  switch (copy.state) {
    case "copied":
      return (
        <Status kind="running" glyph="●">
          from the repository, generation {show(copy.copied_generation)}
        </Status>
      );
    case "changed":
      return (
        <Status kind="waiting" glyph="◆">
          repository changed
        </Status>
      );
    case "differs":
      return (
        <Status kind="waiting" glyph="◇">
          differs from the repository
        </Status>
      );
    case "gone":
      return (
        <Status kind="denied" glyph="✕">
          gone from the repository
        </Status>
      );
    default:
      return (
        <Status kind="muted" glyph="○">
          not copied
        </Status>
      );
  }
}

/** Whether a copy of this resource is a re-copy: there is a row that was copied from it. */
function again(r: TriggerResource): boolean {
  return r.copy !== null && r.copy.state !== "not_copied";
}

/** What a copy changes, field by field: the row's diff where there is a row, and what the resource names where there is none. */
function copyLines(r: TriggerResource): DiffLine[] {
  if (r.copy?.diff) return linesOf(r.copy.diff);
  return [
    { field: "principal", from: null, to: r.principal },
    { field: "profile", from: null, to: r.profile },
    { field: "source", from: null, to: r.source },
  ];
}

/** What a copy does, in words, before it is confirmed. */
function copyWords(team: string, r: TriggerResource): string[] {
  if (!r.copy) {
    return [
      `${r.name} becomes a trigger of ${team}, made from the resource ${r.resource} at generation ${show(r.generation)}: ${firedBy(r.source)}, on ${show(r.profile)}, run as ${show(r.principal)}.`,
      "A webhook trigger is made with its key, shown once.",
      "The plane does not follow the resource after this: when the repository changes it, the row says so and waits for a re-copy.",
    ];
  }
  return [
    `${team}'s ${r.name} is made to say what ${r.resource} says at generation ${show(r.generation)}, in place: it keeps its URL, key, runs and revisions.`,
    r.copy.state === "differs" ? "What was changed in the console since the copy is replaced by the repository's." : "",
    "A document that moved is a new revision, recorded in the audit as a put's is.",
  ].filter(Boolean);
}

/**
 * The Trigger resources in the plane's namespace that are this team's, as in the
 * repository: what fires each, its generation, whether it passes the plane's checks today
 * (and why not), where the team's row of its name stands, and Copy or Re-copy. A copied
 * row whose resource has gone is said too; it goes on running until it is deleted.
 */
function InRepository({ repository, busy, onCopy }: { repository: TriggerRepository; busy: boolean; onCopy: (r: TriggerResource) => void }): JSX.Element {
  return (
    <section aria-label="In the repository">
      <Region>In the repository</Region>
      <p className="note">
        The Trigger resources in the plane's namespace{repository.source ? <>, from <code>{repository.source}</code></> : null}. The plane does not act on them by itself: a copy makes a row from one, and a re-copy brings a row up to it.
      </p>
      {!repository.listed && <p className="note" role="status">{repository.reason}</p>}
      {repository.listed && repository.resources.length === 0 && repository.gone.length === 0 && <p className="note">There is no Trigger resource of this team in the cluster.</p>}
      {repository.resources.map((r) => (
        <div key={r.resource} className="card in-repository" aria-label={r.resource}>
          <header>
            <span className="mono">{r.resource}</span>
            <span>generation {show(r.generation)}</span>
            {r.passes ? (
              <Status kind="running" glyph="●">
                passes
              </Status>
            ) : (
              <Status kind="denied" glyph="✕">
                would be refused
              </Status>
            )}
            {r.copy && <CopyWords copy={r.copy} />}
          </header>
          <p>
            {r.team === null ? "It names no team this plane has. " : null}Fired {firedBy(r.source)}, on {show(r.profile)}, run as <span className="mono">{show(r.principal)}</span>.
          </p>
          {r.reasons.length > 0 && (
            <ul className="plain">
              {r.reasons.map((reason) => (
                <li key={reason}>{reason}</li>
              ))}
            </ul>
          )}
          {r.copy?.state === "changed" && <p className="note">Copied at generation {show(r.copy.copied_generation)}; the repository is at {show(r.generation)}. What a re-copy changes:</p>}
          {r.copy?.state === "differs" && <p className="note">Changed in the console since it was copied. What a re-copy puts back:</p>}
          {r.copy?.state === "not_copied" && <p className="note">{r.name} is a row nobody copied. What a copy changes of it:</p>}
          {r.copy?.diff && Object.keys(r.copy.diff).length > 0 && r.copy.state !== "copied" && <DetailList detail={r.copy.diff as Record<string, unknown>} />}
          {r.passes && r.team !== null && !busy && r.copy?.state !== "copied" && (
            <div className="actions">
              <button type="button" onClick={() => onCopy(r)}>
                {again(r) ? `Re-copy ${r.name}` : `Copy ${r.name}`}
              </button>
            </div>
          )}
        </div>
      ))}
      {repository.gone.map((g) => (
        <div key={g.resource} className="card in-repository" aria-label={g.resource}>
          <header>
            <span className="mono">{g.resource}</span>
            <CopyWords copy={g} />
          </header>
          <p>
            {g.name} was copied from it at generation {show(g.copied_generation)}, and the cluster no longer has it. The trigger goes on running until it is deleted.
          </p>
        </div>
      ))}
    </section>
  );
}

/**
 * A new webhook trigger's key, the one time the plane answers it: where to send, the key,
 * a button that copies it, and that it is not shown again. Kept on screen until the person
 * says they have it; reading the trigger again shows only that it has a key.
 */
function KeyOnce({ name, secret, url, onDone }: { name: string; secret: string; url: string; onDone: () => void }): JSX.Element {
  const address = useAddress(url);
  return (
    <SecretOnce className="card key-once" title={`${name}'s webhook key`} secret={secret} copy="Copy the key" onDone={onDone}>
      POST to <code>{address}</code> with <code>Authorization: Bearer</code> and this key. Copy it now: it is not shown again, and losing it costs a rotation.
    </SecretOnce>
  );
}

/** Where a sender POSTs, from the path the plane answers. */
function useAddress(url: string): string {
  const { plane } = useConsole();
  return `${plane.url.replace(/\/$/, "")}${url}`;
}

/**
 * What a put that set a signature answered: the secret the plane minted, this once, for the
 * person to give the sender; or, where OpenBao would not take it, that the trigger was saved
 * and checks no signature, and why.
 */
function SignatureAnswer({ name, answer, onDone }: { name: string; answer: TriggerPut; onDone: () => void }): JSX.Element | null {
  const address = useAddress(answer.url ?? "");
  if (answer.signature_refused) {
    return (
      <p className="note" role="status">
        {name} is saved, and checks no sender's signature: {answer.signature_refused}.
      </p>
    );
  }
  const signature: SignatureSet | undefined = answer.signature;
  if (!signature?.secret) return null;
  return (
    <SecretOnce className="card signature-once" title={`${name}'s signing secret`} secret={signature.secret} copy="Copy the secret" onDone={onDone}>
      Give the sender this secret to sign with. It POSTs to <code>{address}</code> and signs each delivery in <code>{signature.header}</code> ({signature.scheme}). Copy it now: it is not shown again, and losing it costs a new one.
    </SecretOnce>
  );
}

/** What running a trigger by hand starts and spends, in words, before it is confirmed. */
function runWords(team: string, t: Trigger): string[] {
  const at = t.concurrency ?? 1;
  return [
    `${t.name} fires now, by hand: a session on ${show(t.profile)}, run as ${show(t.principal)}, which spends ${team}'s budget.`,
    `It runs ${t.revision ? `revision ${t.revision.revision}` : "the current revision"} of what it says, and is listed on Runs and review as fired by hand, by you.`,
    `If ${at === 1 ? "a run of it is" : `${at} of its runs are`} going already, this one is recorded as skipped and starts nothing.`,
    t.review === "none" || t.review === false ? "" : "A person is expected to read the run once it ends.",
  ].filter(Boolean);
}

/** What "fix this" reads, starts and spends, in words, before it is confirmed. */
function fixWords(team: string, t: Trigger, repository: string, issue: string): string[] {
  return [
    `The plane reads ${issue} from GitHub first: it must be an open issue of ${repository}, not a pull request, and ${repository} one ${team} lists, private or internal unless the profile allows public ones.`,
    `Then one run of ${t.name} starts on it, by hand, by you: a session on ${show(t.profile)}, run as ${show(t.principal)}, with the issue as its task, given as data. It spends ${team}'s budget.`,
    `If as many of its runs as it may have at once are going, or the profile's or the team's cap of runs on a repository is reached, the run is recorded as skipped and says why.`,
  ];
}

/** A run just fired by hand: how it stands, and where it is on Runs. */
function FiredNote({ name, fired }: { name: string; fired: TriggerFired }): JSX.Element {
  return (
    <p className="note fired" role="status">
      {fired.state === "skipped"
        ? `${name} was fired, and the run is recorded as skipped: ${fired.run.reason ?? "as many of its runs as it may have at once are going already"}.`
        : `${name} is fired by hand${fired.session_id ? ", and its session is starting" : ""}.`}{" "}
      <a href={href({ page: "runs", path: [fired.run.id] })}>Its run, on Runs and review</a>
    </p>
  );
}

// -- a trigger ---------------------------------------------------------------------------

export function TriggerPage({ team, name }: { team: string; name: string }): JSX.Element {
  const { admin, me, notify } = useConsole();
  const [load, reload] = useLoad(
    () => Promise.all([admin.triggers(team), admin.triggerRevisions(team, name).catch(() => null), admin.provisioningMode().catch(() => null), admin.teams()]),
    [admin, team, name],
  );
  const [editing, setEditing] = useState(false);
  const [switching, setSwitching] = useState(false);
  const [deleting, setDeleting] = useState(false);
  const [running, setRunning] = useState(false);
  const [rotating, setRotating] = useState(false);
  // "Fix this": the issue typed or pasted, and the one waiting to be confirmed.
  const [issue, setIssue] = useState("");
  const [fixing, setFixing] = useState<string | null>(null);
  const [fired, setFired] = useState<TriggerFired | null>(null);
  const [minted, setMinted] = useState<TriggerKey | null>(null);
  const [signed, setSigned] = useState<TriggerPut | null>(null);
  const [gone, setGone] = useState<Done | null>(null);
  const { done, apply } = useChange(reload);

  if (gone) {
    return (
      <div className="page">
        <AuditNote action={gone.action} subject={gone.subject} detail={gone.detail} />
        <p>
          {name} is no longer a trigger of {team}. <a href={href({ page: "triggers", path: [team] })}>{team}'s triggers</a>
        </p>
      </div>
    );
  }

  return (
    <div className="page">
      <p className="team-meta">
        <a href={href({ page: "triggers", path: [team] })}>{team}'s triggers</a>
      </p>
      <Loaded load={load} what={`trigger ${name}`} retry={reload}>
        {([listed, revisions, mode, teams]) => {
          const t = listed.find((x) => x.name === name && x.id);
          const owner = teams.find((x) => x.name === team);
          if (!t || !owner) {
            return (
              <Empty title={<>No trigger called <code>{name}</code> in <code>{team}</code></>}>
                Or not one you administer. <a href={href({ page: "triggers", path: [team] })}>{team}'s triggers</a>
              </Empty>
            );
          }
          const locked = triggersHeld(mode);
          const deletable = !locked || t.gitops?.problem === "missing";
          const busy = editing || switching || deleting || running || rotating || fixing !== null;
          // A webhook that names no repository is fired with its own key; one on a GitHub
          // repository is fired by the App's signed deliveries, and a schedule by the plane.
          const keyed = t.source?.["kind"] === "webhook" && !t.source?.["repository"];
          const repository = t.source?.["kind"] === "webhook" && typeof t.source?.["repository"] === "string" ? t.source["repository"] : null;
          const terms = t.terms ?? {};
          const notifyList = Array.isArray(t.notify) ? t.notify : [];
          return (
            <>
              {locked && (
                <Locked things="triggers" source={t.gitops?.source}>
                  {t.gitops?.resource && (
                    <p className="note">
                      It comes from the resource <code>{t.gitops.resource}</code>
                      {t.gitops.generation !== null ? `, read at generation ${t.gitops.generation}` : ""}.
                    </p>
                  )}
                  <GitopsProblem gitops={t.gitops} />
                </Locked>
              )}
              {done && <AuditNote action={done.action} subject={done.subject} detail={done.detail} />}
              {fired && <FiredNote name={name} fired={fired} />}
              {minted && <KeyOnce name={name} secret={minted.key} url={minted.url} onDone={() => setMinted(null)} />}
              {signed && <SignatureAnswer name={name} answer={signed} onDone={() => setSigned(null)} />}
              <Fields
                rows={[
                  ["State", <TriggerState trigger={t} />],
                  ...(t.kind ? ([["Kind", kindOf(t.kind)]] as Array<[string, string]>) : []),
                  ...(t.kind === "rerun" ? ([["Starts from", t.starts_from ? <span>the files of <span className="mono">{t.starts_from.session_id}</span></span> : "no files"]] as Array<[string, string | JSX.Element]>) : []),
                  ["Fired", firedBy(t.source)],
                  ["Runs as", <span className="mono">{show(t.principal)}</span>],
                  ...(t.own_by ? ([["Whose", ownByLine(t.own_by)]] as Array<[string, string]>) : []),
                  ["Profile", show(t.profile)],
                  ["Agent", t.agent ?? "the profile's default"],
                  ["Its sessions are seen by", t.visibility === "private" ? "the principal alone" : `${team}`],
                  ["A person reads each run", t.review === "none" || t.review === false ? "not expected" : "expected"],
                  ["Runs at once, at most", show(t.concurrency ?? 1)],
                  ["A run's session lasts", RUN_LIFESPAN_WORDS[lifespanOf(t.lifespan)]],
                  ["Spends, per run", Object.keys(terms).length ? Object.entries(terms).map(([k, v]) => `${k}: ${show(v)}`).join(", ") : "the defaults"],
                  ["Collaborators on each run", notifyList.length ? notifyList.join(", ") : "none"],
                  ["Its outcome is posted to", <span className="mono">{show(t.notify_url)}</span>],
                  ["Collaborators are told when a run ends", t.notify_on_end ? "yes" : "no"],
                  ...(keyed ? ([["Its URL", <TriggerUrl id={t.id} />]] as Array<[string, JSX.Element]>) : []),
                  ["Webhook key", t.has_key ? `set${t.key_rotated_at ? `, minted ${when(t.key_rotated_at)}` : ""}` : "none"],
                  ...(keyed ? ([["Sender's signature", signatureLine(t.signature)]] as Array<[string, string]>) : []),
                  ["Last fired", when(t.last_fired_at)],
                  ["Made by", show(t.created_by)],
                  ["Changed", when(t.updated_at)],
                  ["Revision", t.revision ? `${t.revision.revision} · ${t.revision.hash}` : "—"],
                ]}
              />
              <Region>What each session is asked to do</Region>
              <pre className="prompt">{t.prompt_template ?? "—"}</pre>

              {!busy && (
                <div className="actions">
                  {t.enabled && (
                    <button
                      type="button"
                      onClick={() => {
                        setFired(null);
                        setRunning(true);
                      }}
                    >
                      Run {name} now
                    </button>
                  )}
                  {keyed && (
                    <button
                      type="button"
                      onClick={() => {
                        setMinted(null);
                        setRotating(true);
                      }}
                    >
                      {t.has_key ? `Rotate ${name}'s key` : `Mint ${name}'s key`}
                    </button>
                  )}
                  {!locked && (
                    <>
                      <button type="button" onClick={() => setEditing(true)}>
                        Change {name}
                      </button>
                      <button type="button" onClick={() => setSwitching(true)}>
                        {t.enabled ? `Pause ${name}` : `Resume ${name}`}
                      </button>
                    </>
                  )}
                  {deletable && (
                    <button type="button" className="danger" onClick={() => setDeleting(true)}>
                      Delete {name}
                    </button>
                  )}
                </div>
              )}
              {!t.enabled && !busy && <p className="note">A paused trigger is not run, by hand or otherwise; resume it first.</p>}
              {repository && t.enabled && !busy && (
                <form
                  className="edit fix"
                  aria-label={`Fix an issue of ${repository}`}
                  onSubmit={(e) => {
                    e.preventDefault();
                    setFired(null);
                    setFixing(issue.trim());
                  }}
                >
                  <Field label="Fix an issue" hint={`Its number, or its link on GitHub: an open issue of ${repository}. One run starts on it, as ${show(t.principal)}, held to ${name}'s caps.`}>
                    {(p) => <input {...p} value={issue} onChange={(e) => setIssue(e.target.value)} placeholder={`7, or https://github.com/${repository}/issues/7`} autoComplete="off" spellCheck={false} />}
                  </Field>
                  <div className="actions">
                    <button type="submit" disabled={issue.trim() === ""}>
                      Fix this
                    </button>
                  </div>
                </form>
              )}
              {fixing !== null && repository && (
                <Preview
                  title={`trigger/${team}/${name}`}
                  lines={[{ field: "fix", from: null, to: `${repository}, issue ${fixing}, by hand, by ${me.subject}` }]}
                  effects={fixWords(team, t, repository, fixing)}
                  verb={`Fix ${fixing}`}
                  onCancel={() => setFixing(null)}
                  onConfirm={async () => {
                    await apply(
                      "trigger.fix",
                      `${team}/${name}`,
                      async () => {
                        const answer = await admin.fixIssue(team, name, fixing);
                        setFired(answer);
                        setIssue("");
                        return answer;
                      },
                      `A run of ${name} on ${fixing} is fired.`,
                    );
                    setFixing(null);
                  }}
                />
              )}
              {running && (
                <Preview
                  title={`trigger/${team}/${name}`}
                  lines={[{ field: "run", from: null, to: `by hand, by ${me.subject}` }]}
                  effects={runWords(team, t)}
                  verb={`Run ${name} now`}
                  onCancel={() => setRunning(false)}
                  onConfirm={async () => {
                    await apply(
                      "trigger.run",
                      `${team}/${name}`,
                      async () => {
                        const answer = await admin.runTrigger(team, name);
                        setFired(answer);
                        return answer;
                      },
                      `${name} is fired.`,
                    );
                    setRunning(false);
                  }}
                />
              )}
              {rotating && (
                <Preview
                  title={`trigger/${team}/${name}`}
                  lines={[{ field: "webhook key", from: t.has_key ? `set${t.key_rotated_at ? `, minted ${when(t.key_rotated_at)}` : ""}` : "none", to: "a new key, shown once" }]}
                  effects={[
                    t.has_key
                      ? `The key ${name} has now stops working the moment you rotate it: every sender still using it is refused from then on, until it is given the new one. There is no overlap.`
                      : `${name} has no key, so nothing can fire it by its webhook until it has one.`,
                    "The new key is shown once, here, with a button that copies it. The plane keeps only its hash, so losing it costs another rotation.",
                  ]}
                  verb={t.has_key ? `Rotate ${name}'s key` : `Mint ${name}'s key`}
                  typeToConfirm={name}
                  onCancel={() => setRotating(false)}
                  onConfirm={async () => {
                    await apply(
                      "trigger.key.rotate",
                      `${team}/${name}`,
                      async () => {
                        const answer = await admin.rotateTriggerKey(team, name);
                        setMinted(answer);
                        return answer;
                      },
                      `${name}'s key is ${t.has_key ? "rotated" : "minted"}.`,
                    );
                    setRotating(false);
                  }}
                />
              )}
              {editing && (
                <TriggerForm
                  team={owner}
                  existing={t}
                  names={[]}
                  onCancel={() => setEditing(false)}
                  onConfirm={async (changes) => {
                    const write = async (): Promise<TriggerPut> => {
                      const answer = await admin.putTrigger({ team, name, ...changes });
                      if (answer.signature?.secret || answer.signature_refused) setSigned(answer);
                      return answer;
                    };
                    await apply("trigger.put", `${team}/${name}`, write, `${name} is changed.`, (a) => (a as { changes?: Record<string, unknown> }).changes);
                    setEditing(false);
                  }}
                />
              )}
              {switching && (
                <Preview
                  title={`trigger/${team}/${name}`}
                  lines={[{ field: "enabled", from: t.enabled, to: !t.enabled }]}
                  effects={
                    t.enabled
                      ? [`${name} stops firing, by its ${t.source?.["kind"] === "schedule" ? "schedule" : "webhook"} and by hand, until it is resumed.`, "Runs already going carry on."]
                      : [`${name} fires again ${firedBy(t.source)}.`]
                  }
                  verb={t.enabled ? `Pause ${name}` : `Resume ${name}`}
                  onCancel={() => setSwitching(false)}
                  onConfirm={async () => {
                    await apply("trigger.put", `${team}/${name}`, () => admin.putTrigger({ team, name, enabled: !t.enabled }), `${name} is ${t.enabled ? "paused" : "on again"}.`, (a) => (a as { changes?: Record<string, unknown> }).changes);
                    setSwitching(false);
                  }}
                />
              )}
              {deleting && (
                <Preview
                  title={`trigger/${team}/${name}`}
                  lines={[{ field: "trigger", from: name, to: null }]}
                  effects={[`${name} never fires again, and its runs go with it.`, "The sessions its runs started stay, with their history.", locked ? "The cluster has no resource for it, so this deletes the plane's row and nothing else." : ""].filter(Boolean)}
                  verb={`Delete ${name}`}
                  typeToConfirm={name}
                  onCancel={() => setDeleting(false)}
                  onConfirm={async () => {
                    await admin.deleteTrigger(team, name);
                    setGone({ action: "trigger.delete", subject: `${team}/${name}`, detail: await recorded(admin, me.subject, "trigger.delete", `${team}/${name}`) });
                    notify(`${name} is deleted.`);
                  }}
                />
              )}

              <Region>Revisions</Region>
              {revisions === null ? (
                <p className="note">Its revisions could not be read.</p>
              ) : revisions.length === 0 ? (
                <Empty title="No revision yet" />
              ) : (
                <ol className="revisions">
                  {revisions.map((r) => (
                    <li key={r.revision}>
                      <details>
                        <summary>
                          Revision {r.revision} · <span className="mono">{r.hash}</span> · {when(r.created_at)} by {show(r.created_by)}
                        </summary>
                        <pre className="mono">{JSON.stringify(r.document ?? {}, null, 2)}</pre>
                      </details>
                    </li>
                  ))}
                </ol>
              )}
            </>
          );
        }}
      </Loaded>
    </div>
  );
}

/** A keyed trigger's URL, as a sender is given it. */
function TriggerUrl({ id }: { id: string }): JSX.Element {
  return <span className="mono">{useAddress(`/trigger/${id}`)}</span>;
}

/** A trigger's signature as its page says it: the scheme, the header, and when it was set. */
function signatureLine(s: TriggerSignature | null | undefined): string {
  if (!s) return "none: only its key fires it";
  return `${signatureWords(s)}${s.rotated_at ? `, set ${when(s.rotated_at)}` : ""}`;
}

// -- making and changing one -------------------------------------------------------------

interface TriggerFields {
  name: string;
  principal: string;
  profile: string;
  agent: string;
  /** schedule, webhook or manual, or github: a webhook from GitHub on one repository. */
  kind: string;
  cron: string;
  provider: string;
  repository: string;
  label: string;
  command: string;
  /** The branch a GitHub trigger's sessions clone: kept as it is, since no field here shows it. */
  ref: string;
  /** A GitHub trigger's sweep: a cron in UTC, empty for none, and what it looks for beside the label. */
  sweep: string;
  query: string;
  prompt: string;
  visibility: string;
  review: string;
  concurrency: string;
  /** How long each run's session lasts: throwaway for a new trigger. */
  lifespan: Lifespan;
  notifyUrl: string;
  /** Whether the collaborators on each run are told on their own clients when it ends. */
  tell: boolean;
  /** A webhook's sender's signature: its scheme ("" for none), the header for the scheme that names one, and a secret pasted from the sender (never read back). */
  scheme: string;
  signatureHeader: string;
  signatureSecret: string;
}

function fieldsOf(t: Trigger | null): TriggerFields {
  const s = t?.source ?? {};
  return {
    name: t?.name ?? "",
    principal: t?.principal ?? "",
    profile: t?.profile ?? "",
    agent: t?.agent ?? "",
    kind: s["kind"] === "webhook" && s["repository"] ? "github" : String(s["kind"] ?? "schedule"),
    cron: String(s["cron"] ?? ""),
    provider: String(s["provider"] ?? ""),
    repository: String(s["repository"] ?? ""),
    label: String(s["label"] ?? ""),
    command: String(s["command"] ?? ""),
    ref: String(s["ref"] ?? ""),
    sweep: String(s["sweep"] ?? ""),
    query: String(s["query"] ?? ""),
    prompt: t?.prompt_template ?? "",
    visibility: t?.visibility ?? "team",
    review: t?.review === "none" || t?.review === false ? "none" : "required",
    concurrency: String(t?.concurrency ?? 1),
    lifespan: t ? lifespanOf(t.lifespan) : "throwaway",
    notifyUrl: t?.notify_url ?? "",
    tell: t?.notify_on_end ?? false,
    scheme: t?.signature?.scheme ?? "",
    signatureHeader: t?.signature?.scheme === "hmac_sha256_hex" ? t.signature.header : "",
    signatureSecret: "",
  };
}

/** The signature the form asks for, as `admin.trigger.put` takes it: null for none; a pasted secret only where one is pasted. */
function signatureOf(f: TriggerFields): Record<string, unknown> | null {
  if (!f.scheme) return null;
  return {
    scheme: f.scheme,
    ...(f.scheme === "hmac_sha256_hex" ? { header: f.signatureHeader.trim() } : {}),
    ...(f.signatureSecret.trim() ? { secret: f.signatureSecret.trim() } : {}),
  };
}

/** What the form says, as the fields `admin.trigger.put` takes; blank optional ones as null. */
function valuesOf(f: TriggerFields): Record<string, unknown> {
  const source: Record<string, unknown> = { kind: f.kind === "github" ? "webhook" : f.kind };
  if (f.kind === "schedule") Object.assign(source, { cron: f.cron.trim(), tz: "UTC" });
  if (f.kind === "webhook" && f.provider.trim()) source["provider"] = f.provider.trim();
  if (f.kind === "github") {
    Object.assign(source, { provider: "github", repository: f.repository.trim() });
    if (f.label.trim()) source["label"] = f.label.trim();
    if (f.command.trim()) source["command"] = f.command.trim();
    if (f.ref) source["ref"] = f.ref;
    if (f.sweep.trim()) source["sweep"] = f.sweep.trim();
    if (f.sweep.trim() && f.query.trim()) source["query"] = f.query.trim();
  }
  return {
    principal: f.principal,
    profile: f.profile,
    agent: f.agent.trim() || null,
    source,
    prompt_template: f.prompt.trim() || null,
    visibility: f.visibility,
    review: f.review,
    concurrency: /^\d+$/.test(f.concurrency.trim()) ? Number(f.concurrency.trim()) : f.concurrency,
    lifespan: f.lifespan,
    notify_url: f.notifyUrl.trim() || null,
    notify_on_end: f.tell,
    // A signature is a plain webhook's; on any other the plane drops one with the source.
    ...(f.kind === "webhook" ? { signature: signatureOf(f) } : {}),
  };
}

const NAME = /^[a-z0-9]([a-z0-9-]*[a-z0-9])?$/;

function TriggerForm({
  team,
  existing,
  names,
  onCancel,
  onConfirm,
}: {
  team: AdminTeam;
  existing: Trigger | null;
  names: string[];
  onCancel: () => void;
  onConfirm: (changes: Record<string, unknown>, name: string) => Promise<void>;
}): JSX.Element {
  const { admin } = useConsole();
  const [f, setF] = useState<TriggerFields>(() => fieldsOf(existing));
  const [previewing, setPreviewing] = useState(false);
  const [listed] = useLoad(() => admin.principals(team.name), [admin, team.name]);
  const creating = existing === null;
  // The team's principals that still work, and the one it runs as now whatever its state.
  const principals = [...new Set([...(listed.state === "ready" ? listed.data.filter((p) => p.enabled).map((p) => p.subject) : []), ...(existing?.principal ? [existing.principal] : [])])];
  const profiles = [...new Set([...team.grants.map((g) => g.profile), ...(existing?.profile ? [existing.profile] : [])])];
  const asked = valuesOf(f);
  const before = existing ? valuesOf(fieldsOf(existing)) : {};
  // A change sends only what moved: the plane keeps every field it is not sent.
  const changes = Object.fromEntries(Object.entries(asked).filter(([k, v]) => creating ? v !== null && v !== "" : JSON.stringify(v) !== JSON.stringify(before[k])));
  const lines: DiffLine[] = Object.entries(changes).map(([field, to]) => ({ field, from: creating ? null : (before[field] ?? null), to }));
  const name = f.name.trim();
  const nameProblem = creating && name !== "" ? (names.includes(name) ? `${team.name} has a trigger called ${name} already.` : NAME.test(name) ? null : "Lowercase letters, digits and dashes.") : null;
  const cronProblem = f.kind === "schedule" && f.cron.trim() !== "" && f.cron.trim().split(/\s+/).length !== 5 ? "Five fields: minute, hour, day of the month, month, day of the week." : null;
  const repositoryProblem = f.kind === "github" && f.repository.trim() !== "" && !/^[A-Za-z0-9][A-Za-z0-9-]*\/[A-Za-z0-9._-]+$/.test(f.repository.trim()) ? "owner/name, as GitHub writes it." : null;
  const sweepProblem =
    f.kind === "github" && f.sweep.trim() !== ""
      ? f.sweep.trim().split(/\s+/).length !== 5
        ? "Five fields, in UTC: 0 */6 * * * is every six hours."
        : !f.label.trim() && !f.query.trim()
          ? "A sweep looks for the label, or for what a query finds: give one."
          : null
      : null;
  const queryProblem = f.kind === "github" && /(^|\s)-?(repo|org|user|is|type|state|archived):/i.test(f.query) ? "The plane adds the repository and is:issue is:open itself." : null;
  const signing = f.kind === "webhook" && f.scheme !== "";
  const headerProblem = signing && f.scheme === "hmac_sha256_hex" && f.signatureHeader.trim() !== "" && !/^[A-Za-z0-9-]{1,64}$/.test(f.signatureHeader.trim()) ? "A header's name, such as Linear-Signature." : null;
  // Slack issues its signing secret, and a scheme newly chosen for Slack has none here yet.
  const slackSecretWanted = signing && f.scheme === "slack_v0" && !f.signatureSecret.trim() && existing?.signature?.scheme !== "slack_v0";
  // What the form still needs before it can be previewed, in the order the fields are, as a person would ask for them.
  const wanted = [
    creating && !name ? "a name" : null,
    creating && !f.principal ? "a principal to run as" : null,
    creating && !f.profile ? "a profile" : null,
    f.kind === "github" && !f.repository.trim() ? "a repository" : null,
    f.kind === "github" && !f.label.trim() && !f.command.trim() && !f.sweep.trim() ? "a label, a command or a sweep" : null,
    creating && f.kind === "schedule" && !f.cron.trim() ? "a schedule" : null,
    signing && f.scheme === "hmac_sha256_hex" && !f.signatureHeader.trim() ? "the header the sender signs in" : null,
    slackSecretWanted ? "Slack's signing secret" : null,
  ].filter((w): w is string => w !== null);
  const missing = wanted.length > 0;
  const set = (patch: Partial<TriggerFields>) => setF({ ...f, ...patch });

  if (previewing) {
    return (
      <Preview
        title={`trigger/${team.name}/${name}`}
        lines={lines.map((l) =>
          l.field === "source"
            ? { ...l, from: l.from ? firedBy(l.from as Record<string, unknown>) : null, to: firedBy(l.to as Record<string, unknown>) }
            : l.field === "signature"
              ? { ...l, from: creating ? null : signatureWords(existing?.signature), to: signatureTo(l.to as { scheme: string; header?: string; secret?: string } | null) }
              : l,
        )}
        effects={triggerWords(team.name, name, creating, changes)}
        verb={creating ? `Create ${name}` : "Apply"}
        onCancel={() => setPreviewing(false)}
        cancel="Back to editing"
        onConfirm={() => onConfirm(changes, name)}
      />
    );
  }

  return (
    <form
      className="edit grid"
      aria-label={creating ? `A new trigger for ${team.name}` : `Changing ${name}`}
      onSubmit={(e) => {
        e.preventDefault();
        setPreviewing(true);
      }}
    >
      <Field label="Name" hint={creating ? "Unique within the team." : "A different name is a different trigger."} error={nameProblem}>
        {(p) => <input {...p} value={f.name} onChange={(e) => set({ name: e.target.value })} readOnly={!creating} autoComplete="off" spellCheck={false} />}
      </Field>
      <Field
        label="Runs as"
        hint={
          listed.state === "loading"
            ? "Reading the team's service principals…"
            : principals.length
              ? "A service principal of the team: a credential somebody is answerable for, since it fires with nobody watching."
              : `${team.name} has no service principal that works: one is made on Identity.`
        }
      >
        {(p) => (
          <select {...p} value={f.principal} onChange={(e) => set({ principal: e.target.value })}>
            <option value="">choose a principal</option>
            {principals.map((s) => (
              <option key={s} value={s}>
                {s}
              </option>
            ))}
          </select>
        )}
      </Field>
      <Field
        label="Profile"
        hint={
          profiles.length ? (
            `What its sessions start on: one ${team.name} is granted.`
          ) : (
            <>
              No profile is granted to {team.name} yet: grant one under <a href={href({ page: "teams", team: team.name, tab: "access" })}>Access</a>.
            </>
          )
        }
      >
        {(p) => (
          <select {...p} value={f.profile} onChange={(e) => set({ profile: e.target.value })}>
            <option value="">choose a profile</option>
            {profiles.map((s) => (
              <option key={s} value={s}>
                {s}
              </option>
            ))}
          </select>
        )}
      </Field>
      <Field label="Agent" hint="The primary agent. Empty is the profile's default.">
        {(p) => <input {...p} value={f.agent} onChange={(e) => set({ agent: e.target.value })} autoComplete="off" spellCheck={false} />}
      </Field>
      <Field label="Fired by" hint="A webhook is made with its key, shown once. A GitHub repository is fired by the plane's GitHub App, with no key.">
        {(p) => (
          <select {...p} value={f.kind} onChange={(e) => set({ kind: e.target.value })}>
            <option value="schedule">a schedule</option>
            <option value="webhook">a webhook</option>
            <option value="github">an issue on a GitHub repository</option>
            <option value="manual">only by hand</option>
          </select>
        )}
      </Field>
      {f.kind === "github" && (
        <>
          <Field label="Repository" hint="owner/name: one the plane's GitHub App is installed on. Its sessions clone it and propose a fix as a draft pull request." error={repositoryProblem}>
            {(p) => <input {...p} value={f.repository} onChange={(e) => set({ repository: e.target.value })} autoComplete="off" spellCheck={false} />}
          </Field>
          <Field label="Label" hint="An issue given this label starts a run. A label, a command, or both.">
            {(p) => <input {...p} value={f.label} onChange={(e) => set({ label: e.target.value })} autoComplete="off" spellCheck={false} />}
          </Field>
          <Field label="Command" hint="A comment whose first line is this, such as /troupe fix, by the repository's owner, a member or a collaborator, starts a run.">
            {(p) => <input {...p} value={f.command} onChange={(e) => set({ command: e.target.value })} autoComplete="off" spellCheck={false} />}
          </Field>
          <Field
            label="Sweep"
            hint="Optional. Five fields, in UTC: at these minutes the plane goes over the open issues with the label, or those the query finds, and starts a run on each that no run is fixing and that has not been tried too often."
            error={sweepProblem}
          >
            {(p) => <input {...p} value={f.sweep} onChange={(e) => set({ sweep: e.target.value })} placeholder="0 */6 * * *" autoComplete="off" spellCheck={false} />}
          </Field>
          {f.sweep.trim() !== "" && (
            <Field label="Sweep looks for" hint="Optional: GitHub's issue search qualifiers instead of the label, such as label:bug no:assignee." error={queryProblem}>
              {(p) => <input {...p} value={f.query} onChange={(e) => set({ query: e.target.value })} autoComplete="off" spellCheck={false} />}
            </Field>
          )}
        </>
      )}
      {f.kind === "schedule" && (
        <Field label="Schedule" hint="Five fields, in UTC, the only zone this plane keeps: 0 3 * * 1-5 is three in the morning on weekdays." error={cronProblem}>
          {(p) => <input {...p} value={f.cron} onChange={(e) => set({ cron: e.target.value })} autoComplete="off" spellCheck={false} />}
        </Field>
      )}
      {f.kind === "webhook" && (
        <Field label="Sent by" hint="Who sends it, for the executor that receives it. Optional.">
          {(p) => <input {...p} value={f.provider} onChange={(e) => set({ provider: e.target.value })} autoComplete="off" spellCheck={false} />}
        </Field>
      )}
      {f.kind === "webhook" && (
        <Field label="Sender's signature" hint="For a sender that signs its deliveries and sets no Authorization header. Its key fires it either way.">
          {(p) => (
            <select {...p} value={f.scheme} onChange={(e) => set({ scheme: e.target.value })}>
              <option value="">none: only its key</option>
              {SCHEMES.map((s) => (
                <option key={s.value} value={s.value}>
                  {s.words}
                </option>
              ))}
            </select>
          )}
        </Field>
      )}
      {signing && f.scheme === "hmac_sha256_hex" && (
        <Field label="Signed in the header" hint="The header the sender puts the hex HMAC in, such as Linear-Signature." error={headerProblem}>
          {(p) => <input {...p} value={f.signatureHeader} onChange={(e) => set({ signatureHeader: e.target.value })} autoComplete="off" spellCheck={false} />}
        </Field>
      )}
      {signing && (
        <Field
          label="The sender's secret"
          hint={
            f.scheme === "slack_v0"
              ? "Slack issues it: paste the signing secret from the app's Basic Information page."
              : f.scheme === "standard_webhooks"
                ? "Where the sender issues one, paste it (whsec_ and base64). Empty, the plane mints one and shows it once."
                : "Where the sender issues one, paste it (Linear does). Empty, the plane mints one and shows it once."
          }
        >
          {(p) => <input {...p} type="password" value={f.signatureSecret} onChange={(e) => set({ signatureSecret: e.target.value })} autoComplete="off" spellCheck={false} />}
        </Field>
      )}
      <Field label="Its sessions are seen by" hint="Who may see the sessions it starts.">
        {(p) => (
          <select {...p} value={f.visibility} onChange={(e) => set({ visibility: e.target.value })}>
            <option value="team">the team</option>
            <option value="private">the principal alone</option>
          </select>
        )}
      </Field>
      <Field label="A person reads each run" hint="Expected, each run waits on Runs and review until somebody has read it.">
        {(p) => (
          <select {...p} value={f.review} onChange={(e) => set({ review: e.target.value })}>
            <option value="required">expected</option>
            <option value="none">not expected</option>
          </select>
        )}
      </Field>
      <Field label="Runs at once, at most" hint="1 to 100. A firing over it is recorded as skipped.">
        {(p) => <input {...p} value={f.concurrency} onChange={(e) => set({ concurrency: e.target.value })} inputMode="numeric" />}
      </Field>
      <Field label="How long a run's session lasts" hint={`${RUN_LIFESPAN_WORDS[f.lifespan]}.`}>
        {(p) => (
          <select {...p} value={f.lifespan} onChange={(e) => set({ lifespan: e.target.value as Lifespan })}>
            {LIFESPAN_CHOICES.map((c) => (
              <option key={c.value} value={c.value}>
                {c.label.toLowerCase()}
              </option>
            ))}
          </select>
        )}
      </Field>
      <Field label="Its outcome is posted to" hint="An absolute http or https address told when a run ends, on a host the egress policy allows. Optional.">
        {(p) => <input {...p} value={f.notifyUrl} onChange={(e) => set({ notifyUrl: e.target.value })} autoComplete="off" spellCheck={false} />}
      </Field>
      <label className="inline">
        <input type="checkbox" checked={f.tell} onChange={(e) => set({ tell: e.target.checked })} /> Tell the collaborators on each run when it ends: a notification in their desktop app that opens its session
      </label>
      <Field label="What each session is asked to do" hint="With {{event.*}}, {{trigger.*}} and {{run.*}} placeholders. A missing path renders empty.">
        {(p) => <textarea {...p} value={f.prompt} onChange={(e) => set({ prompt: e.target.value })} rows={4} />}
      </Field>
      {!creating && <p className="note">Its terms and who is made a collaborator on each run are kept as they are; this form does not change them.</p>}
      <div className="actions">
        <button type="submit" className="primary" disabled={Boolean(missing || nameProblem || cronProblem || repositoryProblem || sweepProblem || queryProblem || headerProblem) || lines.length === 0}>
          Preview
        </button>
        <button type="button" onClick={onCancel}>
          Cancel
        </button>
        {missing && <span className="hint">Needs {inWords(wanted)}.</span>}
      </div>
    </form>
  );
}

function triggerWords(team: string, name: string, creating: boolean, changes: Record<string, unknown>): string[] {
  const out: string[] = [];
  if (creating) {
    out.push(`${name} fires ${firedBy(changes["source"] as Record<string, unknown>)}, and each firing starts a ${team} session that spends ${team}'s budget.`);
    const source = changes["source"] as Record<string, unknown>;
    if (source["kind"] === "webhook" && source["repository"]) {
      out.push(`Each run starts a session on ${String(source["repository"])} with the issue as its task, given as data, and proposes a fix as a draft pull request. GitHub's deliveries to the plane's App fire it; it has no key.`);
    } else if (source["kind"] === "webhook") {
      out.push("It is made with its webhook key, which is shown once, here, when it is created: copy it then.");
    }
  }
  const signature = changes["signature"] as { scheme: string; header?: string; secret?: string } | null | undefined;
  if (signature) {
    out.push(
      signature.secret
        ? `A delivery signed with the secret you pasted, ${signatureWords(signature)}, fires it as its key does. The plane keeps the secret in OpenBao and never shows it.`
        : `A delivery signed ${signatureWords(signature)} fires it as its key does. The plane mints the secret and shows it once, here: give it to the sender then.`,
    );
  } else if (signature === null && !creating) {
    out.push("It stops checking a sender's signature: only its key fires it, and the secret is taken out of OpenBao.");
  }
  if (!creating) {
    if ("source" in changes) out.push(`From now it fires ${firedBy(changes["source"] as Record<string, unknown>)}.`);
    if ("profile" in changes || "principal" in changes) out.push("Runs already going carry on as they started; the next one uses the new setting.");
    out.push("The plane makes a new revision of its document; runs say which revision they ran.");
  }
  return out;
}


/** A signature a change asks for, in a preview's words: never the pasted secret. */
function signatureTo(s: { scheme: string; header?: string; secret?: string } | null): string {
  if (!s) return "none";
  return `${signatureWords({ scheme: s.scheme, header: s.header ?? SCHEME_HEADERS[s.scheme] })}, ${s.secret ? "with the secret pasted" : "with a secret the plane mints"}`;
}

/** The header each scheme that names its own signs in. */
const SCHEME_HEADERS: Record<string, string> = { standard_webhooks: "webhook-signature", slack_v0: "X-Slack-Signature" };

/** A list as a sentence says it: `a`, `a and b`, `a, b and c`. */
function inWords(items: string[]): string {
  return items.length < 2 ? (items[0] ?? "") : `${items.slice(0, -1).join(", ")} and ${items[items.length - 1]}`;
}
