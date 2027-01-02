// A person's own triggers (troupe #1235, #1281): the ones a yes of theirs to a proposal made,
// and the ones they put themselves, a prompt of theirs on a schedule, which run as them and
// spend their budget. Listed on Your triggers, under On the platform in the rail, where the
// plane's other things of theirs are; each with whether it is on and when it runs next, how
// its last run went and what a run may spend, and Switch off or Switch on and Remove, asked
// once more inline since a removal cannot be undone, and Run now (#1490), asked once more
// since a run spends, which starts one run there and then. New opens a form above the list, Edit
// the same form on a row the person put: the profile and its agent, when, what each run is
// asked, a run's budget and what it may do unasked, ticked from the profile's own allow
// rules; a refusal in the plane's words under it. The same controls stand on the proposal's
// record line in the session whose yes made it. A run is a temporary session unless the form
// says otherwise (#1536); Runs lists each run from its record, how it ended, what it published
// and the finish its root reported, a link to an erased session greyed and saying so, and on a
// trigger a yes made, Continue in the first session, which copies the run's record as a note.

import { useCallback, useEffect, useState } from "react";
import type { JSX } from "react";
import {
  CONTINUE_IN_FIRST,
  LIFESPAN_CHOICES,
  OWN_TRIGGER_ACTIONS,
  RUN_LIFESPAN_WORDS,
  OWN_TRIGGER_RUN,
  autoRules,
  blankOwnTrigger,
  connectionsSaidWords,
  connectionsYes,
  knowsConnections,
  needsYes,
  planeCapabilities,
  serverTitle,
  triggerConnectionsLine,
  countWords,
  editableOwnTrigger,
  errorText,
  kindWords,
  lastRunWords,
  ownBudgetWords,
  ownRunGoing,
  ownRunRefusal,
  ownRunWords,
  ownTriggerFields,
  ownTriggerProblem,
  ownTriggerPut,
  ownTriggerPutRefusal,
  ownTriggerRefusal,
  ownTriggerState,
  ownTriggerYaml,
  removeConfirm,
  runActionsLines,
  runFinishParts,
  runNowConfirm,
  runOutcomeWords,
  runPublishedWords,
  runSessionLink,
  utcWords,
} from "@troupe/client";
import type { AuthSession, Connection, Lifespan, OwnTrigger, OwnTriggerAction, OwnTriggerFields, OwnTriggerPut, OwnTriggerRan, OwnTriggerRun, OwnTriggerRuns } from "@troupe/client";
import { Loading } from "./bits";
import { ScheduleChooser } from "./Schedule";

/** A profile a trigger of one's own may run on: the teams it is open to them through, and the agents it offers. */
export interface OwnTriggerProfile {
  name: string;
  teams: string[];
  agents: string[];
}

/** Asking the plane, as the person, about their own triggers. */
export interface OwnTriggerSource {
  list: () => Promise<OwnTrigger[]>;
  change: (t: OwnTrigger, action: OwnTriggerAction) => Promise<void>;
  /** The profiles the person starts sessions on, as the new-session screen lists them. */
  profiles: () => Promise<OwnTriggerProfile[]>;
  /** What a run on the profile may do unasked: its own allow rules. */
  rules: (profile: string) => Promise<string[]>;
  put: (put: OwnTriggerPut) => Promise<OwnTrigger>;
  /** The servers on the person's profiles that act as them; none from a plane before them. */
  connections: () => Promise<Connection[]>;
  /** Run one now: one ordinary run of it. */
  run: (t: OwnTrigger) => Promise<OwnTriggerRan>;
  /** Its runs, newest first, each from its record. */
  runs: (t: OwnTrigger) => Promise<OwnTriggerRuns>;
  /** Put a note where the person pastes it from. */
  copy: (text: string) => Promise<void>;
}

/** The person's own triggers through their sign-in. */
export function ownTriggerSource(auth: AuthSession): OwnTriggerSource {
  return {
    list: async () => (await auth.plane.listOwnTriggers(await auth.token())).triggers,
    change: async (t, action) => {
      const token = await auth.token();
      if (action === "remove") await auth.plane.removeOwnTrigger(token, t.id);
      else await auth.plane.switchOwnTrigger(token, t.id, action === "on");
    },
    profiles: async () => (await auth.plane.listProfiles(await auth.token())).profiles.map((p) => ({ name: p.name, teams: p.teams ?? [], agents: p.agents })),
    rules: async (profile) => autoRules((await auth.plane.profile(await auth.token(), profile)).tools.rules),
    put: async (put) => (await auth.plane.putOwnTrigger(await auth.token(), put)).trigger,
    connections: async () => {
      if (!knowsConnections(await planeCapabilities(auth))) return [];
      return (await auth.plane.listConnections(await auth.token())).connections;
    },
    run: async (t) => auth.plane.runOwnTrigger(await auth.token(), t.id),
    runs: async (t) => auth.plane.ownTriggerRuns(await auth.token(), t.id),
    copy: (text) => navigator.clipboard.writeText(text),
  };
}

/** The person's own triggers as last listed, `null` before the first answer, and a refresh. */
export function useOwnTriggers(source: OwnTriggerSource | undefined): { triggers: OwnTrigger[] | null; error: string | null; reload: () => Promise<void> } {
  const [triggers, setTriggers] = useState<OwnTrigger[] | null>(null);
  const [error, setError] = useState<string | null>(null);
  const reload = useCallback(async () => {
    if (!source) return;
    try {
      setTriggers(await source.list());
      setError(null);
    } catch (e) {
      setError(errorText(e));
    }
  }, [source]);
  useEffect(() => {
    void reload();
  }, [reload]);
  return { triggers, error, reload };
}

/**
 * Switch off or on, Run now and Remove, each of the last two asked once more; what a run now
 * answered, or a refusal, under them until the next try, with the run's session to open.
 * Edit too, on one the person put.
 */
export function OwnTriggerControls({ trigger, source, onChanged, onEdit, onOpen }: { trigger: OwnTrigger; source: OwnTriggerSource; onChanged: () => Promise<void>; onEdit?: () => void; onOpen?: (sessionId: string) => void }): JSX.Element {
  const [busy, setBusy] = useState<OwnTriggerAction | "run" | null>(null);
  const [asking, setAsking] = useState<"remove" | "run" | null>(null);
  const [said, setSaid] = useState<{ text: string; error: boolean; session?: string | null } | null>(null);
  const act = async (action: OwnTriggerAction): Promise<void> => {
    if (busy) return;
    setBusy(action);
    setSaid(null);
    try {
      await source.change(trigger, action);
      setAsking(null);
      await onChanged();
    } catch (e) {
      setSaid({ text: ownTriggerRefusal(e, action), error: true });
    } finally {
      setBusy(null);
    }
  };
  const runNow = async (): Promise<void> => {
    if (busy) return;
    setBusy("run");
    setSaid(null);
    try {
      const ran = await source.run(trigger);
      setAsking(null);
      setSaid({ text: ownRunWords(trigger.name, ran), error: ran.state === "skipped", session: ran.session_id });
      await onChanged();
    } catch (e) {
      setAsking(null);
      setSaid({ text: ownRunRefusal(e, trigger.name), error: true, session: ownRunGoing(e) });
    } finally {
      setBusy(null);
    }
  };
  const flip: OwnTriggerAction = trigger.enabled ? "off" : "on";
  return (
    <>
      {asking === "remove" ? (
        <p className="micro" role="group" aria-label={`Remove ${trigger.name}?`}>
          {removeConfirm(trigger)}{" "}
          <button type="button" className="danger" disabled={busy !== null} onClick={() => void act("remove")}>
            {busy === "remove" ? OWN_TRIGGER_ACTIONS.remove.busy : OWN_TRIGGER_ACTIONS.remove.label}
          </button>{" "}
          <button type="button" className="link" disabled={busy !== null} onClick={() => setAsking(null)}>
            Keep it
          </button>
        </p>
      ) : asking === "run" ? (
        <p className="micro" role="group" aria-label={`Run ${trigger.name} now?`}>
          {runNowConfirm(trigger)}{" "}
          <button type="button" disabled={busy !== null} onClick={() => void runNow()}>
            {busy === "run" ? OWN_TRIGGER_RUN.busy : OWN_TRIGGER_RUN.label}
          </button>{" "}
          <button type="button" className="link" disabled={busy !== null} onClick={() => setAsking(null)}>
            Not now
          </button>
        </p>
      ) : (
        <p className="micro own-trigger-actions">
          <button type="button" disabled={busy !== null} onClick={() => void act(flip)}>
            {busy === flip ? OWN_TRIGGER_ACTIONS[flip].busy : OWN_TRIGGER_ACTIONS[flip].label}
          </button>{" "}
          {trigger.enabled && (
            <>
              <button type="button" disabled={busy !== null} onClick={() => setAsking("run")}>
                {OWN_TRIGGER_RUN.label}
              </button>{" "}
            </>
          )}
          {onEdit && (
            <>
              <button type="button" className="link" disabled={busy !== null} onClick={onEdit}>
                Edit
              </button>{" "}
            </>
          )}
          <button type="button" className="link" disabled={busy !== null} onClick={() => setAsking("remove")}>
            {OWN_TRIGGER_ACTIONS.remove.label}
          </button>
        </p>
      )}
      {said && (
        <p className={said.error ? "also error" : "also"} role={said.error ? "alert" : "status"}>
          {said.text}
          {said.session && onOpen && (
            <>
              {" "}
              <button type="button" className="link" onClick={() => onOpen(said.session!)}>
                Open it
              </button>
            </>
          )}
        </p>
      )}
    </>
  );
}

/** The form for a trigger of the person's own: a new one, or one they put, to edit. */
function OwnTriggerForm({ source, editing, onDone, onCancel }: { source: OwnTriggerSource; editing: OwnTrigger | null; onDone: (t: OwnTrigger) => Promise<void>; onCancel: () => void }): JSX.Element {
  const [profiles, setProfiles] = useState<OwnTriggerProfile[] | null>(null);
  const [listError, setListError] = useState<string | null>(null);
  const [fields, setFields] = useState<OwnTriggerFields | null>(editing ? ownTriggerFields(editing) : null);
  const [offered, setOffered] = useState<string[]>([]);
  const [mine, setMine] = useState<Connection[]>([]);
  const [busy, setBusy] = useState(false);
  const [refused, setRefused] = useState<{ text: string; yaml: string | null } | null>(null);

  useEffect(() => {
    let alive = true;
    source.profiles().then(
      (list) => {
        if (!alive) return;
        setProfiles(list);
        const first = list.find((p) => p.teams.length > 0);
        setFields((f) => f ?? (first ? blankOwnTrigger(first.name, first.teams[0]!) : null));
      },
      (e) => alive && setListError(errorText(e)),
    );
    return () => {
      alive = false;
    };
  }, [source]);

  useEffect(() => {
    let alive = true;
    source.connections().then(
      (list) => alive && setMine(list),
      () => alive && setMine([]),
    );
    return () => {
      alive = false;
    };
  }, [source]);

  const profile = fields?.profile;
  useEffect(() => {
    if (!profile) return;
    let alive = true;
    setOffered([]);
    source.rules(profile).then(
      (rules) => alive && setOffered(rules),
      () => alive && setOffered([]),
    );
    return () => {
      alive = false;
    };
  }, [source, profile]);

  if (listError) return <p className="banner error">The profiles you may use could not be listed: {listError}.</p>;
  if (!profiles) return <Loading what="the profiles you may use" />;
  if (!fields) return <p className="note">No profile is open to you through a team, so there is nothing a trigger of yours could run on.</p>;

  const set = (patch: Partial<OwnTriggerFields>): void => setFields({ ...fields, ...patch });
  const chosen = profiles.find((p) => p.name === fields.profile);
  const teams = chosen?.teams ?? [fields.team];
  const ticks = [...new Set([...offered, ...fields.allow])];
  const servers = mine.filter((c) => c.profile === fields.profile);
  const problem = ownTriggerProblem(fields);
  const save = async (): Promise<void> => {
    if (busy || problem) return;
    setBusy(true);
    setRefused(null);
    try {
      await onDone(await source.put(ownTriggerPut(fields, editing ?? undefined)));
    } catch (e) {
      setRefused({ text: ownTriggerPutRefusal(e, editing !== null), yaml: ownTriggerYaml(e) });
    } finally {
      setBusy(false);
    }
  };

  return (
    <form
      className="own-trigger-form"
      aria-label={editing ? `Edit ${editing.name}` : "A new trigger of yours"}
      onSubmit={(e) => {
        e.preventDefault();
        void save();
      }}
    >
      <h2>{editing ? `Edit ${editing.name}` : "A trigger of your own"}</h2>
      <p className="note">It runs as you, on your budget, with nobody there to answer a question: what it may do unasked is all it does without asking, and each run asks you to review it.</p>
      <label className="field">
        <span className="micro">Name</span>
        <input value={fields.name} disabled={editing !== null} onChange={(e) => set({ name: e.target.value })} spellCheck={false} placeholder="morning-summary" />
      </label>
      <label className="field">
        <span className="micro">Profile</span>
        <select
          value={fields.profile}
          disabled={editing !== null}
          onChange={(e) => {
            const next = profiles.find((p) => p.name === e.target.value);
            set({ profile: e.target.value, team: next?.teams.includes(fields.team) ? fields.team : (next?.teams[0] ?? fields.team), agent: "", allow: [] });
          }}
        >
          {profiles
            .filter((p) => p.teams.length > 0)
            .map((p) => (
              <option key={p.name} value={p.name}>
                {p.name}
              </option>
            ))}
        </select>
      </label>
      {teams.length > 1 && (
        <label className="field">
          <span className="micro">Team, whose trigger it is</span>
          <select value={fields.team} disabled={editing !== null} onChange={(e) => set({ team: e.target.value })}>
            {teams.map((t) => (
              <option key={t} value={t}>
                {t}
              </option>
            ))}
          </select>
        </label>
      )}
      <label className="field">
        <span className="micro">Agent</span>
        <select value={fields.agent} onChange={(e) => set({ agent: e.target.value })}>
          <option value="">The profile's default</option>
          {(chosen?.agents ?? []).map((a) => (
            <option key={a} value={a}>
              {a}
            </option>
          ))}
        </select>
      </label>
      <ScheduleChooser schedule={fields.schedule} onChange={(schedule) => set({ schedule })} />
      <label className="field">
        <span className="micro">What each run is asked</span>
        <textarea value={fields.prompt} onChange={(e) => set({ prompt: e.target.value })} rows={6} />
      </label>
      <label className="proposal-budget">
        Up to $
        <input aria-label="Budget of one run, in dollars" inputMode="decimal" value={fields.budget} onChange={(e) => set({ budget: e.target.value })} />a run
      </label>
      <fieldset className="own-trigger-allow">
        <legend>What it may do unasked</legend>
        {ticks.length === 0 ? (
          <p className="note">{fields.profile} lets a run do nothing unasked, so it may only read and answer.</p>
        ) : (
          ticks.map((rule) => (
            <label key={rule} className="inline">
              <input type="checkbox" checked={fields.allow.includes(rule)} onChange={(e) => set({ allow: e.target.checked ? [...fields.allow, rule] : fields.allow.filter((r) => r !== rule) })} />
              <code>{rule}</code>
            </label>
          ))
        )}
      </fieldset>
      {(servers.length > 0 || fields.connections.length > 0) && (
        <fieldset className="own-trigger-allow">
          <legend>Acting as you</legend>
          {[...new Set([...servers.map((c) => c.server), ...fields.connections])].map((server) => {
            const connection = servers.find((c) => c.server === server);
            const ticked = fields.connections.includes(server);
            return (
              <label key={server} className="inline">
                <input type="checkbox" checked={ticked} disabled={!ticked && !connection?.connected} onChange={(e) => set({ connections: e.target.checked ? [...fields.connections, server] : fields.connections.filter((s) => s !== server) })} />
                {serverTitle(server)}
                {connection?.host ? ` (${connection.host})` : ""}
                {connection && !connection.connected ? ": not connected" : ""}
              </label>
            );
          })}
          {fields.connections.length > 0 && <p className="note">{connectionsYes(fields.connections.map((server) => ({ server, host: servers.find((c) => c.server === server)?.host ?? null })))}</p>}
        </fieldset>
      )}
      <label className="inline">
        <input type="checkbox" checked={fields.tell} onChange={(e) => set({ tell: e.target.checked })} />
        Tell me when a run ends: a notification that opens its session
      </label>
      <label className="field">
        <span className="micro">How long a run's session lasts</span>
        <select value={fields.lifespan} onChange={(e) => set({ lifespan: e.target.value as Lifespan })}>
          {LIFESPAN_CHOICES.map((c) => (
            <option key={c.value} value={c.value}>
              {c.label}
            </option>
          ))}
        </select>
        <span className="micro muted">{RUN_LIFESPAN_WORDS[fields.lifespan]}.</span>
      </label>
      {problem && <p className="also error">{problem}</p>}
      {refused && (
        <p className="also error" role="alert">
          {refused.text}
        </p>
      )}
      {refused?.yaml && <pre className="proposal-yaml">{refused.yaml}</pre>}
      <p className="own-trigger-actions">
        <button type="submit" disabled={busy || problem !== null}>
          {busy ? (editing ? "Saving…" : "Making it…") : editing ? "Save" : "Make it"}
        </button>
        <button type="button" className="link" disabled={busy} onClick={onCancel}>
          Cancel
        </button>
      </p>
    </form>
  );
}

/** Your triggers: every one of the person's own, across their teams, and a new one of their own. */
export function OwnTriggers({ source, known, onOpen }: { source: OwnTriggerSource; known: boolean; onOpen: (sessionId: string) => void }): JSX.Element {
  const { triggers, error, reload } = useOwnTriggers(known ? source : undefined);
  // The form, for a new one (`null`) or the one being edited; closed when `undefined`.
  const [form, setForm] = useState<OwnTrigger | null | undefined>(undefined);
  const done = async (): Promise<void> => {
    setForm(undefined);
    await reload();
  };
  return (
    <>
      <header className="screen-head">
        <span className="count">{known && triggers ? countWords(triggers.length, "trigger") : "Yours"}</span>
        <h1>Your triggers</h1>
        {known && form === undefined && (
          <button type="button" className="own-triggers-new" onClick={() => setForm(null)}>
            New
          </button>
        )}
      </header>
      <div className="listing own-triggers">
        {known && form !== undefined && <OwnTriggerForm key={form?.id ?? "new"} source={source} editing={form} onDone={done} onCancel={() => setForm(undefined)} />}
        {!known ? (
          <div className="empty">
            <h2>This plane does not let you change your own triggers yet</h2>
            <p>A rerun you turned on from a session runs until a team admin switches it off, on the console's Triggers page.</p>
          </div>
        ) : error && !triggers ? (
          <div className="banner error" role="alert">
            <p>Your triggers could not be listed: {error}.</p>
            <button type="button" onClick={() => void reload()}>
              Try again
            </button>
          </div>
        ) : !triggers ? (
          <Loading what="your triggers" />
        ) : triggers.length === 0 ? (
          <div className="empty">
            <h2>No triggers of yours</h2>
            <p>New puts a prompt of yours on a schedule. When Troupe asks whether to rerun a report a session of yours published, and you turn it on, it is listed here too, to switch off or remove.</p>
          </div>
        ) : (
          <ul className="own-trigger-list">
            {triggers.map((t) => (
              <li key={t.id} className="own-trigger">
                <h2>
                  {t.name} <span className="muted micro">in {t.team}</span>
                </h2>
                <p className="note">{ownTriggerState(t)}.</p>
                <p className="note">{kindWords(t)}.</p>
                <p className="note">
                  {lastRunWords(t)}. It runs as you, {ownBudgetWords(t)}.
                  {t.last_run && (
                    <>
                      {" "}
                      <RunSessionLink run={t.last_run} label="Open the last run" onOpen={onOpen} />
                    </>
                  )}
                </p>
                <OwnTriggerConnections trigger={t} source={source} onChanged={reload} />
                <OwnTriggerControls trigger={t} source={source} onChanged={reload} onOpen={onOpen} {...(editableOwnTrigger(t) ? { onEdit: () => setForm(t) } : {})} />
                <OwnTriggerRunList trigger={t} source={source} onOpen={onOpen} />
              </li>
            ))}
          </ul>
        )}
      </div>
    </>
  );
}

/** What its runs act as the person at: the yes given or wanted, and Withdraw. */
export function OwnTriggerConnections({ trigger, source, onChanged }: { trigger: OwnTrigger; source: OwnTriggerSource; onChanged: () => Promise<void> }): JSX.Element | null {
  const named = trigger.connections;
  const [asking, setAsking] = useState(false);
  const [busy, setBusy] = useState(false);
  const [refused, setRefused] = useState<string | null>(null);
  const line = triggerConnectionsLine(named);
  if (!line || !named) return null;
  const say = async (connections: string[]): Promise<void> => {
    if (busy) return;
    setBusy(true);
    setRefused(null);
    try {
      await source.put({ team: trigger.team, name: trigger.name, connections });
      setAsking(false);
      await onChanged();
    } catch (e) {
      setRefused(ownTriggerPutRefusal(e, true));
    } finally {
      setBusy(false);
    }
  };
  const names = named.map((c) => c.server);
  return (
    <>
      <p className="note">
        {line} {connectionsSaidWords(named)}
      </p>
      {asking ? (
        <p className="micro" role="group" aria-label={`Say yes for ${trigger.name}?`}>
          {connectionsYes(named)}{" "}
          <button type="button" disabled={busy} onClick={() => void say(names)}>
            {busy ? "Saving…" : "Yes"}
          </button>{" "}
          <button type="button" className="link" disabled={busy} onClick={() => setAsking(false)}>
            Not now
          </button>
        </p>
      ) : (
        <p className="micro">
          {needsYes(named) && (
            <>
              <button type="button" disabled={busy} onClick={() => setAsking(true)}>
                Give your yes
              </button>{" "}
            </>
          )}
          <button type="button" className="link" disabled={busy} onClick={() => void say([])}>
            Withdraw
          </button>
        </p>
      )}
      {refused && (
        <p className="also error" role="alert">
          {refused}
        </p>
      )}
    </>
  );
}

/** A link to a run's session, or, where the sweep erased it, the same words greyed and saying so. */
export function RunSessionLink({ run, label, onOpen }: { run: Pick<OwnTriggerRun, "session_id" | "session_erased">; label: string; onOpen: (sessionId: string) => void }): JSX.Element | null {
  const link = runSessionLink(run);
  if (!link) return null;
  if (link.erased) {
    return (
      <span className="muted" aria-disabled="true" title="Its session was erased; the run's record stays">
        {label} (erased)
      </span>
    );
  }
  return (
    <button type="button" className="link" onClick={() => onOpen(link.id)}>
      {label}
    </button>
  );
}

/** Runs: shown on asking, each from its record, newest first, and Continue in the first session where a yes made the trigger. */
export function OwnTriggerRunList({ trigger, source, onOpen }: { trigger: OwnTrigger; source: OwnTriggerSource; onOpen: (sessionId: string) => void }): JSX.Element {
  const [shown, setShown] = useState(false);
  const [runs, setRuns] = useState<OwnTriggerRuns | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [copied, setCopied] = useState<string | null>(null);
  useEffect(() => {
    if (!shown) return;
    let alive = true;
    source.runs(trigger).then(
      (answer) => alive && setRuns(answer),
      (e) => alive && setError(errorText(e)),
    );
    return () => {
      alive = false;
    };
  }, [shown, source, trigger]);
  if (!shown) {
    return (
      <p className="micro">
        <button type="button" className="link" onClick={() => setShown(true)}>
          Runs
        </button>
      </p>
    );
  }
  if (error) return <p className="also error">Its runs could not be listed: {error}.</p>;
  if (!runs) return <Loading what={`the runs of ${trigger.name}`} />;
  if (runs.runs.length === 0) return <p className="note">It has not run yet.</p>;
  const first = runs.made_from_session;
  const go = async (note: string, id: string): Promise<void> => {
    try {
      await source.copy(note);
      setCopied(id);
    } catch (e) {
      setError(errorText(e));
    }
    if (first) onOpen(first);
  };
  return (
    <ul className="own-trigger-runs" aria-label={`Runs of ${trigger.name}`}>
      {runs.runs.map((r) => {
        const published = runPublishedWords(r);
        const parts = runFinishParts(r);
        const did = runActionsLines(r);
        return (
          <li key={r.id}>
            <p className="note">
              {utcWords(r.fired_at)}: {runOutcomeWords(r)}.{published ? ` ${published}.` : ""} <RunSessionLink run={r} label="Open its session" onOpen={onOpen} />
            </p>
            {r.started_from && (
              <p className="micro muted">
                Started from the files of <span className="mono">{r.started_from.session_id}</span>
              </p>
            )}
            {did.length > 0 && (
              <>
                <p className="micro">What it did, counted by Troupe</p>
                <ul className="micro" aria-label="What it did">
                  {did.map((line) => (
                    <li key={line}>{line}</li>
                  ))}
                </ul>
              </>
            )}
            {parts.length > 0 && <p className="micro">What the agent reported</p>}
            {parts.length > 0 && (
              <dl className="micro">
                {parts.map((p) => (
                  <div key={p.part}>
                    <dt>{p.part}</dt>
                    <dd>{p.text}</dd>
                  </div>
                ))}
              </dl>
            )}
            {first && r.note && (
              <p className="micro">
                <button type="button" className="link" onClick={() => void go(r.note!, r.id)}>
                  {CONTINUE_IN_FIRST.label}
                </button>
                {copied === r.id && <span role="status"> {CONTINUE_IN_FIRST.copied}</span>}
              </p>
            )}
          </li>
        );
      })}
    </ul>
  );
}
