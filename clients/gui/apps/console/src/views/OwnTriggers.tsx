// A person's own triggers on the console (troupe #1235, #1281), for everybody who signs in:
// the reruns a yes of theirs turned on and the prompts of theirs they put on a schedule,
// which run as them and spend their budget. Your triggers stands under Your sessions on
// Sessions' Mine, each with whether it is on and when it runs next, how its last run went
// and what a run may spend, and Switch off or Switch on, Run now (#1490) and Remove, the
// last two asked once more in place. New opens the form above the table, Edit the same form on a row the person put:
// the profile and its agent, when, what each run is asked, a run's budget and what it may do
// unasked, ticked from the profile's own allow rules; a refusal in the plane's words under
// it. Each is what the desktop asks (`trigger.own.*`), as the person; a plane whose
// `initialize` does not say `own_triggers` is asked nothing, and the section says so.

import { useEffect, useState } from "react";
import type { JSX } from "react";
import {
  LIFESPAN_CHOICES,
  OWN_TRIGGER_ACTIONS,
  RUN_LIFESPAN_WORDS,
  OWN_TRIGGER_RUN,
  autoRules,
  blankOwnTrigger,
  connectionsSaidWords,
  connectionsYes,
  needsYes,
  planeKnowsConnections,
  serverTitle,
  triggerConnectionsLine,
  editableOwnTrigger,
  errorText,
  kindWords,
  lastRunWords,
  ownBudgetWords,
  ownRunRefusal,
  ownRunWords,
  ownTriggerFields,
  ownTriggerProblem,
  ownTriggerPut,
  ownTriggerPutRefusal,
  ownTriggerRefusal,
  ownTriggerState,
  ownTriggerYaml,
  planeKnowsOwnTriggers,
  removeConfirm,
  runNowConfirm,
} from "@troupe/client";
import type { Connection, Lifespan, OwnTrigger, OwnTriggerAction, OwnTriggerFields, ProfileOffering } from "@troupe/client";
import { useConsole, useLoad } from "../console";
import type { Load } from "../console";
import { Empty, Field, Loaded, Region } from "./bits";
import { ScheduleChooser } from "./Schedule";

/** The person's own triggers as the plane lists them, or `null` where it has none to list; with a reload. */
function useOwnTriggers(): [Load<OwnTrigger[] | null>, () => void] {
  const { auth } = useConsole();
  return useLoad(async () => {
    if (!(await planeKnowsOwnTriggers(auth))) return null;
    return (await auth.withToken((plane, token) => plane.listOwnTriggers(token))).triggers;
  }, [auth]);
}

/** Switch off or on, Run now and Remove each asked once more, and Edit on one the person put; what a refusal said beside them. */
function OwnTriggerControls({ trigger, onChanged, onEdit }: { trigger: OwnTrigger; onChanged: () => void; onEdit: (() => void) | null }): JSX.Element {
  const { auth, notify } = useConsole();
  const [busy, setBusy] = useState(false);
  const [asking, setAsking] = useState<"remove" | "run" | null>(null);
  const [refused, setRefused] = useState<string | null>(null);
  const act = async (action: OwnTriggerAction): Promise<void> => {
    setBusy(true);
    setRefused(null);
    try {
      await auth.withToken<unknown>((plane, token) => (action === "remove" ? plane.removeOwnTrigger(token, trigger.id) : plane.switchOwnTrigger(token, trigger.id, action === "on")));
      notify(action === "remove" ? `${trigger.name} is removed.` : action === "off" ? `${trigger.name} is switched off.` : `${trigger.name} is switched on.`);
      setAsking(null);
      onChanged();
    } catch (e) {
      setRefused(ownTriggerRefusal(e, action));
    } finally {
      setBusy(false);
    }
  };
  const runNow = async (): Promise<void> => {
    setBusy(true);
    setRefused(null);
    try {
      const ran = await auth.withToken((plane, token) => plane.runOwnTrigger(token, trigger.id));
      if (ran.state === "skipped") setRefused(ownRunWords(trigger.name, ran));
      else notify(ownRunWords(trigger.name, ran));
      onChanged();
    } catch (e) {
      setRefused(ownRunRefusal(e, trigger.name));
    } finally {
      setAsking(null);
      setBusy(false);
    }
  };
  const flip: OwnTriggerAction = trigger.enabled ? "off" : "on";
  return asking === "remove" ? (
    <span role="group" aria-label={`Remove ${trigger.name}?`}>
      {removeConfirm(trigger)}{" "}
      <button type="button" className="link" disabled={busy} onClick={() => void act("remove")}>
        {OWN_TRIGGER_ACTIONS.remove.label}
      </button>
      {" · "}
      <button type="button" className="link" disabled={busy} onClick={() => setAsking(null)}>
        Keep it
      </button>
    </span>
  ) : asking === "run" ? (
    <span role="group" aria-label={`Run ${trigger.name} now?`}>
      {runNowConfirm(trigger)}{" "}
      <button type="button" className="link" disabled={busy} onClick={() => void runNow()}>
        {busy ? OWN_TRIGGER_RUN.busy : OWN_TRIGGER_RUN.label}
      </button>
      {" · "}
      <button type="button" className="link" disabled={busy} onClick={() => setAsking(null)}>
        Not now
      </button>
    </span>
  ) : (
    <>
      <button type="button" className="link" disabled={busy} onClick={() => void act(flip)}>
        {busy ? OWN_TRIGGER_ACTIONS[flip].busy : OWN_TRIGGER_ACTIONS[flip].label}
      </button>
      {trigger.enabled && (
        <>
          {" · "}
          <button type="button" className="link" disabled={busy} onClick={() => setAsking("run")}>
            {OWN_TRIGGER_RUN.label}
          </button>
        </>
      )}
      {onEdit && (
        <>
          {" · "}
          <button type="button" className="link" disabled={busy} onClick={onEdit}>
            Edit
          </button>
        </>
      )}
      {" · "}
      <button type="button" className="link" disabled={busy} onClick={() => setAsking("remove")}>
        {OWN_TRIGGER_ACTIONS.remove.label}
      </button>
      {refused && (
        <span className="hint" role="alert">
          {" "}
          {refused}
        </span>
      )}
    </>
  );
}

/** What its runs act as the person at: the yes given or wanted, and Withdraw. */
function TriggerConnections({ trigger, onChanged }: { trigger: OwnTrigger; onChanged: () => void }): JSX.Element | null {
  const { auth, notify } = useConsole();
  const [asking, setAsking] = useState(false);
  const [busy, setBusy] = useState(false);
  const [refused, setRefused] = useState<string | null>(null);
  const named = trigger.connections;
  const line = triggerConnectionsLine(named);
  if (!line || !named) return null;
  const say = async (connections: string[]): Promise<void> => {
    setBusy(true);
    setRefused(null);
    try {
      await auth.withToken((plane, token) => plane.putOwnTrigger(token, { team: trigger.team, name: trigger.name, connections }));
      notify(connections.length ? `${trigger.name} may act as you.` : `${trigger.name} no longer acts as you anywhere.`);
      setAsking(false);
      onChanged();
    } catch (e) {
      setRefused(ownTriggerPutRefusal(e, true));
    } finally {
      setBusy(false);
    }
  };
  return (
    <>
      <br />
      <span className="meta">
        {line} {connectionsSaidWords(named)}
      </span>
      <br />
      {asking ? (
        <span role="group" aria-label={`Say yes for ${trigger.name}?`}>
          {connectionsYes(named)}{" "}
          <button type="button" className="link" disabled={busy} onClick={() => void say(named.map((c) => c.server))}>
            Yes
          </button>
          {" · "}
          <button type="button" className="link" disabled={busy} onClick={() => setAsking(false)}>
            Not now
          </button>
        </span>
      ) : (
        <>
          {needsYes(named) && (
            <>
              <button type="button" className="link" disabled={busy} onClick={() => setAsking(true)}>
                Give your yes
              </button>
              {" · "}
            </>
          )}
          <button type="button" className="link" disabled={busy} onClick={() => void say([])}>
            Withdraw
          </button>
        </>
      )}
      {refused && (
        <span className="hint" role="alert">
          {" "}
          {refused}
        </span>
      )}
    </>
  );
}

/** The form for a trigger of the person's own: a new one, or one they put, to edit. */
function OwnTriggerForm({ editing, onDone, onCancel }: { editing: OwnTrigger | null; onDone: (t: OwnTrigger) => void; onCancel: () => void }): JSX.Element {
  const { auth, notify } = useConsole();
  const [profiles, again] = useLoad(async () => (await auth.withToken((plane, token) => plane.listProfiles(token))).profiles.filter((p) => (p.teams ?? []).length > 0), [auth]);
  return (
    <Loaded load={profiles} what="the profiles you may use" retry={again}>
      {(list) =>
        list.length === 0 ? (
          <Empty title="No profile is open to you through a team">So there is nothing a trigger of yours could run on.</Empty>
        ) : (
          <FormFields
            profiles={list}
            editing={editing}
            onCancel={onCancel}
            put={async (put) => {
              const answer = await auth.withToken((plane, token) => plane.putOwnTrigger(token, put));
              notify(answer.created ? `${answer.trigger.name} is made: it runs ${ownTriggerState(answer.trigger).replace(/^On, /, "")}.` : `${answer.trigger.name} is saved.`);
              onDone(answer.trigger);
            }}
          />
        )
      }
    </Loaded>
  );
}

function FormFields({ profiles, editing, put, onCancel }: { profiles: ProfileOffering[]; editing: OwnTrigger | null; put: (p: ReturnType<typeof ownTriggerPut>) => Promise<void>; onCancel: () => void }): JSX.Element {
  const { auth } = useConsole();
  const first = profiles[0]!;
  const [fields, setFields] = useState<OwnTriggerFields>(() => (editing ? ownTriggerFields(editing) : blankOwnTrigger(first.name, first.teams![0]!)));
  const [offered, setOffered] = useState<string[]>([]);
  const [mine, setMine] = useState<Connection[]>([]);
  const [busy, setBusy] = useState(false);
  const [refused, setRefused] = useState<{ text: string; yaml: string | null } | null>(null);
  const profile = fields.profile;
  useEffect(() => {
    let alive = true;
    planeKnowsConnections(auth)
      .then(async (knows) => (knows ? (await auth.withToken((plane, token) => plane.listConnections(token))).connections : []))
      .then(
        (list) => alive && setMine(list),
        () => alive && setMine([]),
      );
    return () => {
      alive = false;
    };
  }, [auth]);
  useEffect(() => {
    let alive = true;
    setOffered([]);
    auth.withToken((plane, token) => plane.profile(token, profile)).then(
      (view) => alive && setOffered(autoRules(view.tools.rules)),
      (e) => alive && setRefused({ text: `What ${profile} lets a run do unasked could not be read: ${errorText(e)}.`, yaml: null }),
    );
    return () => {
      alive = false;
    };
  }, [auth, profile]);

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
      await put(ownTriggerPut(fields, editing ?? undefined));
    } catch (e) {
      setRefused({ text: ownTriggerPutRefusal(e, editing !== null), yaml: ownTriggerYaml(e) });
    } finally {
      setBusy(false);
    }
  };

  return (
    <form
      className="edit own-trigger-form"
      aria-label={editing ? `Edit ${editing.name}` : "A new trigger of yours"}
      onSubmit={(e) => {
        e.preventDefault();
        void save();
      }}
    >
      <p>It runs as you, on your budget, with nobody there to answer a question: what it may do unasked is all it does without asking, and each run asks you to review it.</p>
      <Field label="Name" hint={editing ? "A trigger keeps its name." : "Lowercase letters, digits and dashes."}>
        {(p) => <input {...p} className="mono" value={fields.name} disabled={editing !== null} onChange={(e) => set({ name: e.target.value })} spellCheck={false} placeholder="morning-summary" />}
      </Field>
      <Field label="Profile">
        {(p) => (
          <select
            {...p}
            value={fields.profile}
            disabled={editing !== null}
            onChange={(e) => {
              const next = profiles.find((x) => x.name === e.target.value);
              set({ profile: e.target.value, team: next?.teams?.includes(fields.team) ? fields.team : (next?.teams?.[0] ?? fields.team), agent: "", allow: [] });
            }}
          >
            {profiles.map((x) => (
              <option key={x.name} value={x.name}>
                {x.name}
              </option>
            ))}
          </select>
        )}
      </Field>
      {teams.length > 1 && (
        <Field label="Team, whose trigger it is">
          {(p) => (
            <select {...p} value={fields.team} disabled={editing !== null} onChange={(e) => set({ team: e.target.value })}>
              {teams.map((t) => (
                <option key={t} value={t}>
                  {t}
                </option>
              ))}
            </select>
          )}
        </Field>
      )}
      <Field label="Agent">
        {(p) => (
          <select {...p} value={fields.agent} onChange={(e) => set({ agent: e.target.value })}>
            <option value="">The profile's default</option>
            {(chosen?.agents ?? []).map((a) => (
              <option key={a} value={a}>
                {a}
              </option>
            ))}
          </select>
        )}
      </Field>
      <ScheduleChooser schedule={fields.schedule} onChange={(schedule) => set({ schedule })} />
      <Field label="What each run is asked">{(p) => <textarea {...p} className="mono" value={fields.prompt} onChange={(e) => set({ prompt: e.target.value })} rows={6} />}</Field>
      <Field label="Budget of one run, in dollars">{(p) => <input {...p} inputMode="decimal" value={fields.budget} onChange={(e) => set({ budget: e.target.value })} />}</Field>
      <fieldset className="own-trigger-allow">
        <legend>What it may do unasked</legend>
        {ticks.length === 0 ? (
          <span className="hint">{fields.profile} lets a run do nothing unasked, so it may only read and answer.</span>
        ) : (
          ticks.map((rule) => (
            <label key={rule} className="inline">
              <input type="checkbox" checked={fields.allow.includes(rule)} onChange={(e) => set({ allow: e.target.checked ? [...fields.allow, rule] : fields.allow.filter((r) => r !== rule) })} /> <code>{rule}</code>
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
                <input type="checkbox" checked={ticked} disabled={!ticked && !connection?.connected} onChange={(e) => set({ connections: e.target.checked ? [...fields.connections, server] : fields.connections.filter((x) => x !== server) })} /> {serverTitle(server)}
                {connection?.host ? ` (${connection.host})` : ""}
                {connection && !connection.connected ? ": not connected" : ""}
              </label>
            );
          })}
          {fields.connections.length > 0 && <p>{connectionsYes(fields.connections.map((server) => ({ server, host: servers.find((c) => c.server === server)?.host ?? null })))}</p>}
        </fieldset>
      )}
      <label className="inline">
        <input type="checkbox" checked={fields.tell} onChange={(e) => set({ tell: e.target.checked })} /> Tell me when a run ends: a notification in the desktop app that opens its session
      </label>
      <Field label="How long a run's session lasts" hint={`${RUN_LIFESPAN_WORDS[fields.lifespan]}.`}>
        {(p) => (
          <select {...p} value={fields.lifespan} onChange={(e) => set({ lifespan: e.target.value as Lifespan })}>
            {LIFESPAN_CHOICES.map((c) => (
              <option key={c.value} value={c.value}>
                {c.label}
              </option>
            ))}
          </select>
        )}
      </Field>
      {problem && <p className="field-error">{problem}</p>}
      {refused && (
        <p className="field-error" role="alert">
          {refused.text}
        </p>
      )}
      {refused?.yaml && <pre className="own-trigger-yaml">{refused.yaml}</pre>}
      <div className="actions">
        <button type="submit" className="primary" disabled={busy || problem !== null}>
          {busy ? (editing ? "Saving…" : "Making it…") : editing ? "Save" : "Make it"}
        </button>
        <button type="button" disabled={busy} onClick={onCancel}>
          Cancel
        </button>
      </div>
    </form>
  );
}

/** Sessions' Mine, after Your sessions: the person's own triggers across their teams, and a new one of their own. */
export function YourTriggers(): JSX.Element {
  const [load, reload] = useOwnTriggers();
  // The form, for a new one (`null`) or the one being edited; closed when `undefined`.
  const [form, setForm] = useState<OwnTrigger | null | undefined>(undefined);
  const known = load.state === "ready" && load.data !== null;
  return (
    <section aria-label="Your triggers">
      <Region>Your triggers</Region>
      {known && form === undefined && (
        <div className="actions">
          <button type="button" onClick={() => setForm(null)}>
            New
          </button>
        </div>
      )}
      {known && form !== undefined && (
        <OwnTriggerForm
          key={form?.id ?? "new"}
          editing={form}
          onCancel={() => setForm(undefined)}
          onDone={() => {
            setForm(undefined);
            reload();
          }}
        />
      )}
      <Loaded load={load} what="your triggers" retry={reload}>
        {(triggers) =>
          triggers === null ? (
            <Empty title="This plane does not let you change your own triggers yet">A rerun you turned on from a session runs until a team admin switches it off, on Triggers.</Empty>
          ) : triggers.length === 0 ? (
            <Empty title="No triggers of yours">New puts a prompt of yours on a schedule. When Troupe asks whether to rerun a report a session of yours published, and you turn it on, it is listed here too, to switch off or remove.</Empty>
          ) : (
            <div className="scroll">
              <table>
                <thead>
                  <tr>
                    <th>Trigger</th>
                    <th>Team</th>
                    <th>State</th>
                    <th>Last run</th>
                    <th>A run</th>
                    <th>Change</th>
                  </tr>
                </thead>
                <tbody>
                  {triggers.map((t) => (
                    <tr key={t.id}>
                      <td className="mono">{t.name}</td>
                      <td>{t.team}</td>
                      <td>
                        {ownTriggerState(t)}
                        <br />
                        <span className="meta">{kindWords(t)}</span>
                        <TriggerConnections trigger={t} onChanged={reload} />
                      </td>
                      <td>
                        {lastRunWords(t)}
                        {t.last_run?.started_from && (
                          <span className="muted">
                            {" "}
                            · Started from the files of <span className="mono">{t.last_run.started_from.session_id}</span>
                          </span>
                        )}
                        {t.last_run?.session_erased && <span className="muted"> · its session erased, its record kept</span>}
                      </td>
                      <td>{ownBudgetWords(t)}, as you</td>
                      <td>
                        <OwnTriggerControls trigger={t} onChanged={reload} onEdit={editableOwnTrigger(t) ? () => setForm(t) : null} />
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          )
        }
      </Loaded>
    </section>
  );
}
