// How hard the model reasons, for this session, on a chip beside the agent's.
//
// The chip says the model and the effort the next call sends; its dialog offers the efforts
// the ceiling and the model allow, after the model's default, and says where the value
// comes from. What it shows is what `session.effort.get` answered, and a choice is
// `session.effort.set`, from the next turn: the transcript says it with the session's
// `session_effort_changed`. A server without the method says nothing, and there is no chip.
// A temperature is set with `/temperature`; one in force is shown on the chip.

import { useState } from "react";
import type { JSX } from "react";
import { errorText, TroupeRpcError } from "@troupe/client";
import type { SessionEffort } from "@troupe/client";
import type { SessionHandle } from "../hooks";
import { Dialog } from "./bits";

/** The chip's words after the model's name: the effort and the temperature in force. */
export function effortWords(e: SessionEffort): string[] {
  return [
    ...(e.effort.value !== null ? [e.effort.value] : []),
    ...(e.temperature.value !== null ? [`temperature ${e.temperature.value}`] : []),
  ];
}

/** Where the value the next call sends comes from, in words. */
export function effortSource(e: SessionEffort): string {
  const { chosen, value, source } = e.effort;
  if (value === null) return "The model's own default.";
  if (chosen !== null && chosen !== value) return `${value}, held from ${chosen} by the limit.`;
  if (source === "session") return "Set in this session.";
  if (source === "model") return "The model's setting.";
  return "The model's own default.";
}

export function EffortSwitch({
  view,
  canChange,
  open,
  onOpen,
}: {
  view: Pick<SessionHandle, "effort" | "setEffort">;
  canChange: boolean;
  open: boolean;
  onOpen: (open: boolean) => void;
}): JSX.Element | null {
  const [error, setError] = useState<string | null>(null);
  const e = view.effort;
  if (!e) return null;

  const words = effortWords(e);
  const close = (): void => {
    setError(null);
    onOpen(false);
  };
  const choose = async (effort: string | null): Promise<void> => {
    try {
      await view.setEffort({ effort });
      close();
    } catch (x) {
      setError(x instanceof TroupeRpcError && typeof x.data?.["reason"] === "string" ? x.data["reason"] : errorText(x));
    }
  };

  return (
    <div className="agent-switch effort-switch">
      <button
        type="button"
        className="agent-current chip"
        aria-haspopup="dialog"
        aria-expanded={open}
        aria-label="Reasoning effort"
        disabled={!canChange}
        title={canChange ? "How hard the model reasons in this session: change it from the next turn." : "You can read this session, not change how hard it reasons."}
        onClick={() => (open ? close() : onOpen(true))}
      >
        {e.model && (
          <span className="mono effort-model" title={e.model}>
            {e.model}
          </span>
        )}
        {e.model && words.length > 0 && <span aria-hidden="true">·</span>}
        {(words.length > 0 || !e.model) && <span className="mono">{words.length > 0 ? words.join(" · ") : "effort"}</span>}
        {canChange && <span aria-hidden="true"> ▾</span>}
      </button>
      {open && canChange && (
        <Dialog label="How hard the model reasons in this session" onClose={close}>
          <h1>Reasoning effort</h1>
          {e.effort.takes === false ? (
            <p className="note">This model does not reason.</p>
          ) : (
            <>
              <p className="note">{effortSource(e)} A change applies from the next turn.</p>
              <div className="agent-picker-group" role="listbox" aria-label="Efforts">
                {[null, ...e.effort.choices].map((choice) => (
                  <button
                    key={choice ?? ""}
                    type="button"
                    role="option"
                    className="agent-option"
                    aria-selected={e.effort.chosen === choice}
                    onClick={() => void choose(choice)}
                  >
                    {choice ?? "The model's default"}
                  </button>
                ))}
              </div>
              {e.effort.limit && (
                <p className="note">
                  {e.effort.limit_source === "organisation" ? "Your organisation allows" : "This session allows"} reasoning effort up to {e.effort.limit}.
                </p>
              )}
            </>
          )}
          {error && (
            <p className="micro error" role="alert">
              {error}
            </p>
          )}
          <div className="actions">
            <button type="button" onClick={close}>
              Close
            </button>
          </div>
        </Dialog>
      )}
    </div>
  );
}
