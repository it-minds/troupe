// A person's own triggers (troupe #1235, #1281): the ones a yes of theirs to a proposal made,
// and the ones they put themselves, a prompt of theirs on a schedule, which run as them and
// spend their budget. Listed on Your triggers, under On the platform in the rail, where the
// plane's other things of theirs are; each with whether it is on and when it runs next, how
// its last run went and what a run may spend, and Switch off or Switch on and Remove, asked
// once more inline since a removal cannot be undone. New opens a form above the list, Edit
// the same form on a row the person put: the profile and its agent, when, what each run is
// asked, a run's budget and what it may do unasked, ticked from the profile's own allow
// rules; a refusal in the plane's words under it. The same controls stand on the proposal's
// record line in the session whose yes made it.

import { useCallback, useEffect, useMemo, useState } from "react";
import type { JSX } from "react";
import {
  OWN_TRIGGER_ACTIONS,
  autoRules,
  blankOwnTrigger,
  countWords,
  editableOwnTrigger,
  errorText,
  lastRunWords,
  ownBudgetWords,
  ownTriggerFields,
  ownTriggerProblem,
  ownTriggerPut,
  ownTriggerPutRefusal,
  ownTriggerRefusal,
  ownTriggerState,
  ownTriggerYaml,
  planeKnowsWebPush,
  removeConfirm,
} from "@troupe/client";
import type { AuthSession, OwnTrigger, OwnTriggerAction, OwnTriggerFields, OwnTriggerPut, PushAbout, PushSubscriptionWire } from "@troupe/client";
import { browserPush } from "../push";
import type { BrowserPush, PushState } from "../push";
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
  /** Web Push for this browser (troupe #1315), where the plane has the methods. */
  push?: PushSource;
}

/** Asking the plane about Web Push, as the person: whether it is on, and keeping or forgetting this browser. */
export interface PushSource {
  about: () => Promise<PushAbout>;
  subscribe: (subscription: PushSubscriptionWire) => Promise<void>;
  unsubscribe: (endpoint: string) => Promise<void>;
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
    push: {
      // A plane from before it says it is off rather than answering method_not_found.
      about: async () => ((await planeKnowsWebPush(auth)) ? auth.plane.pushAbout(await auth.token()) : { enabled: false, public_key: null }),
      subscribe: async (subscription) => void (await auth.plane.pushSubscribe(await auth.token(), subscription)),
      unsubscribe: async (endpoint) => void (await auth.plane.pushUnsubscribe(await auth.token(), endpoint)),
    },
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

/** Switch off or on, and Remove asked once more; a refusal under them until the next try. Edit too, on one the person put. */
export function OwnTriggerControls({ trigger, source, onChanged, onEdit }: { trigger: OwnTrigger; source: OwnTriggerSource; onChanged: () => Promise<void>; onEdit?: () => void }): JSX.Element {
  const [busy, setBusy] = useState<OwnTriggerAction | null>(null);
  const [confirming, setConfirming] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const act = async (action: OwnTriggerAction): Promise<void> => {
    if (busy) return;
    setBusy(action);
    setError(null);
    try {
      await source.change(trigger, action);
      setConfirming(false);
      await onChanged();
    } catch (e) {
      setError(ownTriggerRefusal(e, action));
    } finally {
      setBusy(null);
    }
  };
  const flip: OwnTriggerAction = trigger.enabled ? "off" : "on";
  return (
    <>
      {confirming ? (
        <p className="micro" role="group" aria-label={`Remove ${trigger.name}?`}>
          {removeConfirm(trigger)}{" "}
          <button type="button" className="danger" disabled={busy !== null} onClick={() => void act("remove")}>
            {busy === "remove" ? OWN_TRIGGER_ACTIONS.remove.busy : OWN_TRIGGER_ACTIONS.remove.label}
          </button>{" "}
          <button type="button" className="link" disabled={busy !== null} onClick={() => setConfirming(false)}>
            Keep it
          </button>
        </p>
      ) : (
        <p className="micro own-trigger-actions">
          <button type="button" disabled={busy !== null} onClick={() => void act(flip)}>
            {busy === flip ? OWN_TRIGGER_ACTIONS[flip].busy : OWN_TRIGGER_ACTIONS[flip].label}
          </button>{" "}
          {onEdit && (
            <>
              <button type="button" className="link" disabled={busy !== null} onClick={onEdit}>
                Edit
              </button>{" "}
            </>
          )}
          <button type="button" className="link" disabled={busy !== null} onClick={() => setConfirming(true)}>
            {OWN_TRIGGER_ACTIONS.remove.label}
          </button>
        </p>
      )}
      {error && (
        <p className="also error" role="alert">
          {error}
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
      <label className="inline">
        <input type="checkbox" checked={fields.tell} onChange={(e) => set({ tell: e.target.checked })} />
        Tell me when a run ends: a notification that opens its session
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
                <p className="note">
                  {lastRunWords(t)}. It runs as you, {ownBudgetWords(t)}.
                  {t.last_run?.session_id && (
                    <>
                      {" "}
                      <button type="button" className="link" onClick={() => onOpen(t.last_run!.session_id!)}>
                        Open the last run
                      </button>
                    </>
                  )}
                </p>
                <OwnTriggerControls trigger={t} source={source} onChanged={reload} {...(editableOwnTrigger(t) ? { onEdit: () => setForm(t) } : {})} />
              </li>
            ))}
          </ul>
        )}
        {known && source.push && <PushHere source={source.push} />}
      </div>
    </>
  );
}

const PUSH_NOTES: Partial<Record<PushState, string>> = {
  denied: "This browser's settings turn notifications off for Troupe, and it will not ask again. Turn them on there to have them here.",
};

/**
 * Whether this browser is told a run of a trigger that names you ended while the app is
 * closed (troupe #1315): a phone that installed the app among them. Shown only where the
 * plane sends Web Push and this browser takes it; On asks the browser's permission.
 */
export function PushHere({ source, browser }: { source: PushSource; browser?: BrowserPush | null }): JSX.Element | null {
  // This browser's own unless a test hands it one; asked once.
  const push = useMemo(() => (browser === undefined ? browserPush() : browser), [browser]);
  const [key, setKey] = useState<string | null>(null);
  const [state, setState] = useState<PushState | null>(null);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    let alive = true;
    if (!push) return;
    void source
      .about()
      .then(async (about) => {
        if (!about.enabled || !about.public_key) return;
        const now = await push.state();
        if (!alive) return;
        setKey(about.public_key);
        setState(now);
      })
      .catch(() => undefined);
    return () => {
      alive = false;
    };
  }, [push, source]);

  if (!push || !key || !state || state === "unsupported") return null;

  const turn = async (on: boolean): Promise<void> => {
    setBusy(true);
    setError(null);
    try {
      if (on) {
        const subscription = await push.subscribe(key);
        if (subscription === "denied") setState("denied");
        else {
          await source.subscribe(subscription);
          setState("on");
        }
      } else {
        const endpoint = await push.unsubscribe();
        if (endpoint) await source.unsubscribe(endpoint);
        setState("off");
      }
    } catch (e) {
      setError(errorText(e));
    } finally {
      setBusy(false);
    }
  };

  const note = PUSH_NOTES[state];
  return (
    <section className="notify push-here">
      <h2 className="screen">With the app closed</h2>
      <div className="options">
        <button type="button" className="option" aria-pressed={state === "on"} disabled={busy} onClick={() => void turn(true)}>
          <span className="label">Tell this browser</span>
          <span className="consequence">A notification here when a run of a trigger that names you ends, even with Troupe closed. It says which run and how it ended, never what its session said.</span>
        </button>
        <button type="button" className="option" aria-pressed={state !== "on"} disabled={busy} onClick={() => void turn(false)}>
          <span className="label">Only while it is open</span>
          <span className="consequence">You hear of a run while Troupe is open, and find it in your list when you come back.</span>
        </button>
      </div>
      {note && <p className="note">{note}</p>}
      {error && (
        <p className="note error" role="alert">
          It did not change: {error}.
        </p>
      )}
    </section>
  );
}
