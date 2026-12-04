// The schedules on this computer (troupe #1282), under On this computer in the rail: each a
// prompt the daemon starts a session on at the times its cron says, while it is up, with
// its own allow list, budget and turn cap. Listed with whether it is on and when it runs
// next, where it works and what it may do unasked, and how its last run ended with a way
// into that run's session; Switch off or Switch on, Run now and Remove, asked once more
// inline. New opens a form above the list, Edit the same form on a row: its name, when, the
// folder, the agent, what each run is asked, what it may do unasked and what a run may
// spend; a refusal in the daemon's words under it. Where the daemon does not start at login
// the mark above the list says a schedule fires only while it is up, beside the control
// that turns starting at login on. Nothing here asks a plane.

import { useCallback, useEffect, useState } from "react";
import type { JSX } from "react";
import {
  DAEMON_UP_MARK,
  OWN_TRIGGER_ACTIONS,
  blankLocalSchedule,
  countWords,
  errorText,
  localLastRunWords,
  localRunNowWords,
  localScheduleFields,
  localScheduleProblem,
  localSchedulePut,
  localScheduleRefusal,
  localScheduleState,
  localScheduleTerms,
} from "@troupe/client";
import type { DaemonClient, LocalSchedule, LocalScheduleFields, LocalSchedules as Listed } from "@troupe/client";
import { Loading } from "./bits";
import { useChooseFolder } from "./ChooseFolder";
import { ScheduleChooser } from "./Schedule";

/** The schedules as last listed, `null` before the first answer, followed through `schedules.changed`. */
function useSchedules(client: DaemonClient | null): { listed: Listed | null; error: string | null; reload: () => Promise<void> } {
  const [listed, setListed] = useState<Listed | null>(null);
  const [error, setError] = useState<string | null>(null);
  const reload = useCallback(async () => {
    if (!client) return;
    try {
      setListed(await client.listSchedules());
      setError(null);
    } catch (e) {
      setError(localScheduleRefusal(e));
    }
  }, [client]);
  useEffect(() => {
    void reload();
    return client?.onSchedulesChanged(() => void reload());
  }, [client, reload]);
  return { listed, error, reload };
}

/** The mark where the daemon does not start at login, and the control that turns it on. */
function DaemonUpMark({ client, onChanged }: { client: DaemonClient; onChanged: () => Promise<void> }): JSX.Element {
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const turnOn = async (): Promise<void> => {
    setBusy(true);
    setError(null);
    try {
      await client.setDaemonAtLogin(true);
      await onChanged();
    } catch (e) {
      setError(localScheduleRefusal(e));
    } finally {
      setBusy(false);
    }
  };
  return (
    <div className="banner local-schedules-up" role="note">
      <p>
        {DAEMON_UP_MARK}.{" "}
        <button type="button" className="link" disabled={busy} onClick={() => void turnOn()}>
          {busy ? "Turning on…" : "Turn on start at login"}
        </button>
      </p>
      {error && (
        <p className="also error" role="alert">
          {error}
        </p>
      )}
    </div>
  );
}

/** Switch off or on, Run now, Edit, and Remove asked once more; a refusal or what run now did under them. */
function ScheduleControls({ schedule, client, onChanged, onEdit, onOpen }: { schedule: LocalSchedule; client: DaemonClient; onChanged: () => Promise<void>; onEdit: () => void; onOpen: (id: string) => void }): JSX.Element {
  const [busy, setBusy] = useState<string | null>(null);
  const [confirming, setConfirming] = useState(false);
  const [said, setSaid] = useState<{ text: string; error: boolean; session?: string } | null>(null);
  const act = async (what: string, run: () => Promise<{ text: string; session?: string } | null>): Promise<void> => {
    if (busy) return;
    setBusy(what);
    setSaid(null);
    try {
      const done = await run();
      setConfirming(false);
      if (done) setSaid({ ...done, error: false });
      await onChanged();
    } catch (e) {
      setSaid({ text: localScheduleRefusal(e), error: true });
    } finally {
      setBusy(null);
    }
  };
  const flip = schedule.enabled ? "off" : "on";
  return (
    <>
      {confirming ? (
        <p className="micro" role="group" aria-label={`Remove ${schedule.name}?`}>
          Remove {schedule.name}? It stops running; the sessions of its runs stay.{" "}
          <button type="button" className="danger" disabled={busy !== null} onClick={() => void act("remove", async () => (await client.removeSchedule(schedule.name), null))}>
            {busy === "remove" ? OWN_TRIGGER_ACTIONS.remove.busy : OWN_TRIGGER_ACTIONS.remove.label}
          </button>{" "}
          <button type="button" className="link" disabled={busy !== null} onClick={() => setConfirming(false)}>
            Keep it
          </button>
        </p>
      ) : (
        <p className="micro own-trigger-actions">
          <button type="button" disabled={busy !== null} onClick={() => void act(flip, async () => (await client.setSchedule(schedule.name, !schedule.enabled), null))}>
            {busy === flip ? OWN_TRIGGER_ACTIONS[flip].busy : OWN_TRIGGER_ACTIONS[flip].label}
          </button>{" "}
          <button
            type="button"
            disabled={busy !== null}
            onClick={() =>
              void act("run", async () => {
                const r = await client.runSchedule(schedule.name);
                return { text: localRunNowWords(r), ...(r.session_id ? { session: r.session_id } : {}) };
              })
            }
          >
            {busy === "run" ? "Starting…" : "Run now"}
          </button>{" "}
          <button type="button" className="link" disabled={busy !== null} onClick={onEdit}>
            Edit
          </button>{" "}
          <button type="button" className="link" disabled={busy !== null} onClick={() => setConfirming(true)}>
            {OWN_TRIGGER_ACTIONS.remove.label}
          </button>
        </p>
      )}
      {said && (
        <p className={said.error ? "also error" : "also"} role={said.error ? "alert" : "status"}>
          {said.text}
          {said.session && (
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

/** The form for a schedule: a new one, or one listed, to edit. */
function ScheduleForm({ client, editing, onDone, onCancel }: { client: DaemonClient; editing: LocalSchedule | null; onDone: () => Promise<void>; onCancel: () => void }): JSX.Element {
  const [fields, setFields] = useState<LocalScheduleFields>(editing ? localScheduleFields(editing) : blankLocalSchedule());
  const [busy, setBusy] = useState(false);
  const [refused, setRefused] = useState<string | null>(null);
  const set = (patch: Partial<LocalScheduleFields>): void => setFields((f) => ({ ...f, ...patch }));
  const folder = useChooseFolder((workspace) => set({ workspace }));
  const problem = localScheduleProblem(fields);
  const save = async (): Promise<void> => {
    if (busy || problem) return;
    setBusy(true);
    setRefused(null);
    try {
      await client.putSchedule(localSchedulePut(fields));
      await onDone();
    } catch (e) {
      setRefused(localScheduleRefusal(e));
    } finally {
      setBusy(false);
    }
  };
  return (
    <form
      className="own-trigger-form"
      aria-label={editing ? `Edit ${editing.name}` : "A new schedule"}
      onSubmit={(e) => {
        e.preventDefault();
        void save();
      }}
    >
      <h2>{editing ? `Edit ${editing.name}` : "A schedule on this computer"}</h2>
      <p className="note">Each run is a session here with nobody there to answer: what it may do unasked is all it does without asking, and every other ask is answered no.</p>
      <label className="field">
        <span className="micro">Name</span>
        <input value={fields.name} disabled={editing !== null} onChange={(e) => set({ name: e.target.value })} spellCheck={false} placeholder="nightly-tests" />
      </label>
      <ScheduleChooser schedule={fields.schedule} onChange={(schedule) => set({ schedule })} />
      <label className="field">
        <span className="micro">Folder it works in</span>
        <input value={fields.workspace} onChange={(e) => set({ workspace: e.target.value })} spellCheck={false} />
      </label>
      {folder.button}
      {folder.failed}
      <label className="field">
        <span className="micro">Agent</span>
        <input value={fields.agent} onChange={(e) => set({ agent: e.target.value })} spellCheck={false} placeholder="The folder's default" />
      </label>
      <label className="field">
        <span className="micro">What each run is asked</span>
        <textarea value={fields.prompt} onChange={(e) => set({ prompt: e.target.value })} rows={6} />
      </label>
      <label className="field">
        <span className="micro">What it may do unasked, a rule a line</span>
        <textarea value={fields.allow} onChange={(e) => set({ allow: e.target.value })} rows={3} spellCheck={false} placeholder="shell(mix test)" />
      </label>
      <label className="proposal-budget">
        Up to $
        <input aria-label="Budget of one run, in dollars" inputMode="decimal" value={fields.budget} onChange={(e) => set({ budget: e.target.value })} />a run, and
        <input aria-label="Turns of one run" inputMode="numeric" value={fields.maxTurns} onChange={(e) => set({ maxTurns: e.target.value })} />
        turns
      </label>
      {problem && <p className="also error">{problem}</p>}
      {refused && (
        <p className="also error" role="alert">
          {refused}
        </p>
      )}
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

/** Schedules: every schedule on this computer, and a new one. */
export function LocalSchedules({ client, onOpen }: { client: DaemonClient | null; onOpen: (sessionId: string) => void }): JSX.Element {
  const { listed, error, reload } = useSchedules(client);
  // The form, for a new one (`null`) or the one being edited; closed when `undefined`.
  const [form, setForm] = useState<LocalSchedule | null | undefined>(undefined);
  const done = async (): Promise<void> => {
    setForm(undefined);
    await reload();
  };
  const schedules = listed?.schedules ?? null;
  return (
    <>
      <header className="screen-head">
        <span className="count">{schedules ? countWords(schedules.length, "schedule") : "On this computer"}</span>
        <h1>Schedules</h1>
        {client && form === undefined && (
          <button type="button" className="own-triggers-new" onClick={() => setForm(null)}>
            New
          </button>
        )}
      </header>
      <div className="listing own-triggers local-schedules">
        {!client ? (
          <div className="empty">
            <h2>The daemon on this computer is not connected</h2>
            <p>Its schedules are kept and run by the daemon. Connect it on This computer, then come back.</p>
          </div>
        ) : (
          <>
            {listed && !listed.at_login && <DaemonUpMark client={client} onChanged={reload} />}
            {form !== undefined && <ScheduleForm key={form?.name ?? "new"} client={client} editing={form} onDone={done} onCancel={() => setForm(undefined)} />}
            {error && !listed ? (
              <div className="banner error" role="alert">
                <p>The schedules could not be listed: {errorText(error)}.</p>
                <button type="button" onClick={() => void reload()}>
                  Try again
                </button>
              </div>
            ) : !schedules ? (
              <Loading what="the schedules" />
            ) : schedules.length === 0 ? (
              <div className="empty">
                <h2>No schedules on this computer</h2>
                <p>New puts a prompt on a schedule: the daemon starts a session on it at the times you choose, in a folder here, and stops it at its budget and turns.</p>
              </div>
            ) : (
              <ul className="own-trigger-list">
                {schedules.map((s) => (
                  <li key={s.name} className="own-trigger">
                    <h2>{s.name}</h2>
                    <p className="note">{localScheduleState(s)}.</p>
                    <p className="note">{localScheduleTerms(s)}.</p>
                    <p className="note">
                      {localLastRunWords(s)}.
                      {s.last_run?.session_id && (
                        <>
                          {" "}
                          <button type="button" className="link" onClick={() => onOpen(s.last_run!.session_id!)}>
                            Open the last run
                          </button>
                        </>
                      )}
                    </p>
                    <ScheduleControls schedule={s} client={client} onChanged={reload} onEdit={() => setForm(s)} onOpen={onOpen} />
                  </li>
                ))}
              </ul>
            )}
          </>
        )}
      </div>
    </>
  );
}
