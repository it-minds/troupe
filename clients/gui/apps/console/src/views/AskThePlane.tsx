// Ask the plane: a card on Overview while the plane's own model may read the month's spend
// (the settings `assistant` and `assistant_usage_analysis`, which the overview says as
// `assistant.asks`). One button; while the plane is asking, it is disabled and says so;
// then the reading as text with the model and what the call cost under it, or the
// sentence the plane gave in its place. A second click within ten minutes is the same
// answer, which the plane kept and did not pay for again.

import { useState } from "react";
import type { JSX } from "react";
import type { AssistantUsage } from "@troupe/client";
import { moneyWords } from "@troupe/client";
import { describeError, useConsole } from "../console";
import { Region } from "./bits";

type Asked = { state: "idle" } | { state: "asking" } | { state: "answered"; answer: AssistantUsage } | { state: "failed"; error: string };

export function AskThePlane(): JSX.Element {
  const { admin } = useConsole();
  const [asked, setAsked] = useState<Asked>({ state: "idle" });

  const ask = async () => {
    setAsked({ state: "asking" });
    try {
      setAsked({ state: "answered", answer: await admin.assistantUsage({ period: "this_month" }) });
    } catch (e) {
      setAsked({ state: "failed", error: describeError(e) });
    }
  };

  return (
    <section className="card ask" aria-label="Ask the plane">
      <Region>Ask the plane</Region>
      <p className="hint">The plane's own model reads this month's figures from the ledger, never a person or a session, on the deployment's key.</p>
      <button type="button" className="primary" disabled={asked.state === "asking"} onClick={() => void ask()}>
        {asked.state === "asking" ? "Reading this month's spend…" : "Read this month's spend"}
      </button>
      {asked.state === "answered" && (
        <div className="answer">
          <p>{asked.answer.analysis}</p>
          <p className="hint">
            {asked.answer.model} · {asked.answer.priced ? moneyWords(asked.answer.cost_micros) : "cost not reported"}
          </p>
        </div>
      )}
      {asked.state === "failed" && (
        <p className="field-error" role="alert">
          {asked.error}
        </p>
      )}
    </section>
  );
}
