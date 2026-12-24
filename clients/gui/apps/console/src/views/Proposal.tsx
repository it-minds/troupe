// What the harness proposes in a pod session (troupe #1208), in the console's session
// view as the desktop draws it: the question as the headline, why, the schedule, the prompt
// folded, what a run is and costs; Turn on, the one filled button, Not now and Never for
// this report. Nothing waits on it, so it has none of the approval's waiting colour. Only
// the session's owner answers; anybody else reads that the owner was asked. Once answered,
// a line in the past tense, with the trigger's page.

import { useEffect, useRef, useState } from "react";
import type { JSX } from "react";
import {
  answeredLine,
  checkRunLine,
  cronOf,
  cronProblem,
  editsOf,
  leftOutLine,
  mayLine,
  othersLine,
  proposalRefusal,
  runErrorLine,
  runGoing,
  runOnceLabel,
  runsLine,
  scheduleOf,
  startsLine,
  triggerOfProposal,
} from "@troupe/client";
import type { Entry, OwnTrigger, ProposalDecision, ProposalResult, ScheduleChoice } from "@troupe/client";
import { ScheduleChooser } from "./Schedule";

type ProposalEntry = Extract<Entry, { kind: "proposal" }>;

/** The owner's own triggers, as the record asks for them. */
export interface OwnTriggerSource {
  list: () => Promise<OwnTrigger[]>;
}

/** What the owner may do with a proposal: say yes to the plane, or no to the session. */
export interface ProposalActions {
  accept: (id: string, edits: Record<string, unknown>, runNow: boolean) => Promise<ProposalResult | void>;
  answer: (id: string, decision: "later" | "never") => Promise<void>;
  /** The owner's own triggers, so the record says how the trigger's last run stands. */
  own?: OwnTriggerSource;
}


/** How the run of the trigger a yes made stands, asked again every five seconds while it is going. */
function CheckRun({ entry, own }: { entry: ProposalEntry; own: OwnTriggerSource }): JSX.Element | null {
  const [triggers, setTriggers] = useState<OwnTrigger[] | null>(null);
  // The source is a new object on every draw of the session; the list is asked once, then by the clock.
  const source = useRef(own);
  source.current = own;
  const trigger = triggers ? triggerOfProposal(entry, triggers) : undefined;
  const ran = trigger ? checkRunLine(trigger) : null;
  const going = runGoing(trigger?.last_run);
  useEffect(() => {
    let alive = true;
    const ask = (): void => {
      // A plane that lists none of one's own leaves the line out.
      void source.current.list().then(
        (list) => alive && setTriggers(list),
        () => undefined,
      );
    };
    ask();
    const every = going ? setInterval(ask, 5000) : null;
    return () => {
      alive = false;
      if (every) clearInterval(every);
    };
  }, [going]);
  return ran ? <span className="meta"> {ran}</span> : null;
}

/** A proposal in the transcript, as an item of its list. */
export function ProposalItem({ entry, mine, actions }: { entry: ProposalEntry; mine: boolean; actions: ProposalActions | undefined }): JSX.Element {
  // Why the run a yes asked for did not start, which only the yes's own answer says.
  const [runError, setRunError] = useState<string | null>(null);
  const said = runError && <p className="also error">{runErrorLine(runError)}</p>;
  if (entry.decision) {
    const yaml = entry.result?.yaml;
    return (
      <li className="decision proposal-record">
        {answeredLine(entry, mine)}
        {entry.decision === "accepted" && !yaml && (
          <>
            {" "}
            Each run asks you to review it. A team admin changes or stops it on the{" "}
            {entry.result?.url ? <a href={entry.result.url}>Triggers page</a> : "Triggers page"}.
          </>
        )}
        {entry.decision === "accepted" && !yaml && mine && actions?.own && entry.result?.name && <CheckRun entry={entry} own={actions.own} />}
        {said}
        {yaml && mine && (
          <>
            <pre className="proposal-yaml">{yaml}</pre>
            <span className="meta">Commit it as {entry.result?.path ?? "a file of the repository"}; a team admin names its principal. It is not on until it is committed and applied.</span>
          </>
        )}
      </li>
    );
  }
  if (!mine || !actions) return <li className="decision">{othersLine(entry)}</li>;
  return (
    <li className="proposal-item">
      <OpenProposal entry={entry} actions={actions} onRunError={setRunError} />
      {said}
    </li>
  );
}

function OpenProposal({ entry, actions, onRunError }: { entry: ProposalEntry; actions: ProposalActions; onRunError: (why: string | null) => void }): JSX.Element {
  const draft = entry.draft;
  const [schedule, setSchedule] = useState<ScheduleChoice>(() => scheduleOf(draft.source.cron));
  const [prompt, setPrompt] = useState(draft.prompt_template);
  const [budget, setBudget] = useState(() => String((draft.terms?.budget_micros ?? 1_000_000) / 1_000_000));
  const [busy, setBusy] = useState<ProposalDecision | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [runNow, setRunNow] = useState(false);

  const cron = cronOf(schedule);
  const budgetMicros = Math.round(Number(budget) * 1_000_000);
  const budgetProblem = Number.isFinite(budgetMicros) && budgetMicros >= 1 ? null : "A run's budget is an amount above nothing, in dollars.";
  const problem = (schedule.every === "custom" ? cronProblem(cron) : null) ?? budgetProblem;
  const runnable = entry.mode !== "unavailable" && entry.options.includes("accepted");
  // A yes that hands over a file makes nothing, so there is nothing to run.
  const offersRun = runnable && draft.starts_from === "session" && entry.mode === "direct";

  const act = async (decision: ProposalDecision): Promise<void> => {
    if (busy) return;
    setBusy(decision);
    setError(null);
    try {
      if (decision === "accepted") {
        const made = await actions.accept(entry.id, editsOf(draft, cron, prompt, budgetMicros), offersRun && runNow);
        onRunError(made?.run_error ?? null);
      } else await actions.answer(entry.id, decision);
    } catch (e) {
      setError(proposalRefusal(e, decision));
    } finally {
      setBusy(null);
    }
  };


  return (
    <section className="proposal" aria-label={entry.title}>
      <h3>{entry.title}</h3>
      {entry.why && <p className="consequence">{entry.why}</p>}
      {entry.mode === "unavailable" && entry.reason && <p className="consequence">It cannot run here unattended: {entry.reason}.</p>}
      {entry.mode === "gitops" && <p className="consequence">Triggers on this plane are kept in a repository: Turn on gives you the file to commit there, and makes nothing yet.</p>}
      {runnable && <ScheduleChooser schedule={schedule} onChange={setSchedule} />}
      {runnable && (
        <details className="proposal-prompt">
          <summary>What each run is asked</summary>
          <textarea aria-label="What each run is asked" value={prompt} onChange={(e) => setPrompt(e.target.value)} rows={6} />
        </details>
      )}
      {runnable && (
        <label className="proposal-budget">
          Up to $
          <input aria-label="Budget of one run, in dollars" inputMode="decimal" value={budget} onChange={(e) => setBudget(e.target.value)} />a run
        </label>
      )}
      <p className="consequence">{runsLine(draft, Number.isFinite(budgetMicros) ? budgetMicros : undefined)}</p>
      {runnable && startsLine(draft) && <p className="consequence">{startsLine(draft)}</p>}
      {runnable && mayLine(draft) && <p className="consequence">{mayLine(draft)}</p>}
      {runnable && leftOutLine(draft) && <p className="consequence">{leftOutLine(draft)}</p>}
      {offersRun && (
        <label className="inline">
          <input type="checkbox" checked={runNow} onChange={(e) => setRunNow(e.target.checked)} /> {runOnceLabel(budgetMicros)}
        </label>
      )}
      {problem && <p className="also error">{problem}</p>}
      <div className="answers">
        {runnable && (
          <button type="button" className="primary" disabled={busy !== null || problem !== null} onClick={() => void act("accepted")}>
            {busy === "accepted" ? "Turning on…" : "Turn on"}
          </button>
        )}
        <button type="button" disabled={busy !== null} onClick={() => void act("later")}>
          Not now
        </button>
        <button type="button" disabled={busy !== null} onClick={() => void act("never")}>
          Never for this report
        </button>
      </div>
      {error && <p className="also error">{error}</p>}
    </section>
  );
}
