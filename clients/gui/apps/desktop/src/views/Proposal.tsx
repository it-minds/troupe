// What the harness proposes in a pod session (troupe #1208): a card in the stream where
// the turn that earned it ended. Its headline is the question; under it why, the schedule,
// the prompt (folded), and what a run is and costs; then Turn on, the one filled button,
// Not now and Never for this report. Nothing waits on it, so it wears the offer's quiet
// edge and none of the reserved colour. Only the session's owner answers: anybody else
// reads that the owner was asked. Once answered, a line in the past tense stands there; for
// the owner, where the plane lets them, it says whether the trigger the yes made is on, with
// Switch off or Switch on and Remove under it (troupe #1235).

import { useEffect, useState } from "react";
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
  runOnceLabel,
  proposalTriggerLine,
  runGoing,
  runsLine,
  scheduleOf,
  startsLine,
  triggerOfProposal,
} from "@troupe/client";
import type { Entry, ProposalDecision, ProposalResult, ScheduleChoice } from "@troupe/client";
import { copyText } from "../clipboard";
import { shell } from "../shell";
import { Mask } from "./brand";
import { OwnTriggerControls, useOwnTriggers } from "./OwnTriggers";
import type { OwnTriggerSource } from "./OwnTriggers";
import { ScheduleChooser } from "./Schedule";

type ProposalEntry = Extract<Entry, { kind: "proposal" }>;

/** What the owner may do with a proposal: say yes to the plane, or no to the session. */
export interface ProposalActions {
  accept: (id: string, edits: Record<string, unknown>, runNow: boolean) => Promise<ProposalResult | void>;
  answer: (id: string, decision: "later" | "never") => Promise<void>;
  /** The owner's own triggers, where the plane lets them switch off and remove what a yes made. */
  own?: OwnTriggerSource;
}

async function openExternal(url: string): Promise<void> {
  const open = shell()?.openExternal;
  if (open) await open(url);
  else globalThis.open?.(url, "_blank", "noopener,noreferrer");
}

export function ProposalCard({ entry, mine, actions }: { entry: ProposalEntry; mine: boolean; actions: ProposalActions | undefined }): JSX.Element {
  // Why the run a yes asked for did not start, which only the yes's own answer says.
  const [runError, setRunError] = useState<string | null>(null);
  const said = runError && <p className="also error">{runErrorLine(runError)}</p>;
  if (entry.decision) {
    return (
      <>
        <ProposalRecord entry={entry} mine={mine} own={mine ? actions?.own : undefined} />
        {said}
      </>
    );
  }
  if (!mine || !actions) return <p className="note proposal-note">{othersLine(entry)}</p>;
  return (
    <>
      <OpenProposal entry={entry} actions={actions} onRunError={setRunError} />
      {said}
    </>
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
      <header>
        <Mask size={20} />
        <h2>{entry.title}</h2>
      </header>
      <div className="panel-body">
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
      </div>
      <div className="answers">
        {runnable && (
          <button type="button" className="allow" disabled={busy !== null || problem !== null} onClick={() => void act("accepted")}>
            {busy === "accepted" ? "Turning on…" : "Turn on"}
          </button>
        )}
        <button type="button" className="deny" disabled={busy !== null} onClick={() => void act("later")}>
          Not now
        </button>
        <button type="button" className="scoped" disabled={busy !== null} onClick={() => void act("never")}>
          Never for this report
        </button>
      </div>
      {error && <p className="also error">{error}</p>}
    </section>
  );
}

function ProposalRecord({ entry, mine, own }: { entry: ProposalEntry; mine: boolean; own: OwnTriggerSource | undefined }): JSX.Element {
  const [copied, setCopied] = useState<string | null>(null);
  const result = entry.result;
  const yaml = result?.yaml;
  // What the yes made, as it stands: the owner's own, asked of the plane where it lets them
  // change it. Not in their list once listed is removed.
  const made = entry.decision === "accepted" && !yaml && result?.name ? own : undefined;
  const { triggers, reload } = useOwnTriggers(made);
  const trigger = triggers ? (triggerOfProposal(entry, triggers) ?? null) : undefined;
  const state = made ? proposalTriggerLine(trigger) : null;
  const ran = trigger ? checkRunLine(trigger) : null;
  const going = runGoing(trigger?.last_run);
  useEffect(() => {
    if (!going) return undefined;
    const every = setInterval(() => void reload(), 5000);
    return () => clearInterval(every);
  }, [going, reload]);
  return (
    <div className="proposal-record">
      <p className="note">
        {answeredLine(entry, mine)}
        {entry.decision === "accepted" && !yaml && (
          <>
            {" "}
            Each run asks you to review it.{" "}
            {made ? (
              ran ? `${state ?? ""} ${ran}` : state
            ) : result?.url ? (
              <>
                A team admin changes or stops it on the console's{" "}
                <button type="button" className="link" onClick={() => void openExternal(result.url!)}>
                  Triggers page
                </button>
                .
              </>
            ) : (
              "A team admin changes or stops it on the console's Triggers page."
            )}
          </>
        )}
      </p>
      {made && trigger && <OwnTriggerControls trigger={trigger} source={made} onChanged={reload} />}
      {yaml && mine && (
        <>
          <pre className="proposal-yaml">{yaml}</pre>
          <p className="note">
            <button
              type="button"
              className="link"
              onClick={() =>
                void copyText(yaml).then(
                  () => setCopied(`Copied: commit it as ${result?.path ?? "a file of the repository"}.`),
                  () => setCopied("It could not be copied; select it above."),
                )
              }
            >
              Copy the file
            </button>{" "}
            {copied ?? `Commit it as ${result?.path ?? "a file of the repository"}; a team admin names its principal. It is not on until it is committed and applied.`}
          </p>
        </>
      )}
    </div>
  );
}
