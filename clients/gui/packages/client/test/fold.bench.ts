// How long folding a replay takes, by its length (troupe #1274): a synthetic log of turns,
// each an input, a model request, three tool calls with their answers, a reply and the
// turn's end, ten events and five entries. Folding it should cost the same per event at
// 40,000 events as at 2,000. Run with `pnpm --filter @troupe/client bench:fold`; not a test,
// since a time depends on the machine.

import { emptyTranscript, foldMany } from "../src/index.js";
import type { DurableEvent } from "../src/index.js";
import { SessionLog } from "./support/log.js";
import { longSession } from "./support/long.js";

function turns(events: number): DurableEvent[] {
  const log: DurableEvent[] = [];
  let seq = 0;
  const add = (type: string, data: Record<string, unknown>) => {
    seq += 1;
    log.push({ seq, prev_hash: null, ts: new Date(Date.UTC(2026, 10, 28, 9, 0, 0) + seq * 1000).toISOString(), actor: { kind: "user", subject: "ada" }, agent: ["root"], type, v: 1, data });
  };
  for (let t = 0; log.length < events; t++) {
    add("user_input", { source: "user", text: `turn ${t}` });
    add("llm_request", {});
    for (let c = 0; c < 3; c++) {
      const id = `call-${t}-${c}`;
      add("tool_call_started", { call_id: id, name: "read_file", args: { path: `src/${t}-${c}.ts` } });
      add("tool_call_completed", { call_id: id, ok: true, content: "export {};" });
    }
    add("llm_response", { message: { role: "assistant", content: [{ type: "text", text: `done with turn ${t}` }] }, model: "m" });
    add("turn_ended", {});
  }
  return log.slice(0, events);
}

/** The median of five folds of `log`, after one to warm up, and the entries it came to. */
function timed(log: readonly DurableEvent[]): { ms: number; entries: number } {
  foldMany(emptyTranscript, log, { now: 0 });
  const times: number[] = [];
  let entries = 0;
  for (let r = 0; r < 5; r++) {
    const start = performance.now();
    entries = foldMany(emptyTranscript, log, { now: 0 }).entries.length;
    times.push(performance.now() - start);
  }
  times.sort((a, b) => a - b);
  return { ms: Math.round(times[2]!), entries };
}

console.log("| Events | Entries | Fold time |");
console.log("|---|---|---|");
for (const n of [2_000, 8_000, 20_000, 40_000]) {
  const { ms, entries } = timed(turns(n));
  console.log(`| ${n.toLocaleString("en")} | ${entries.toLocaleString("en")} | ${ms} ms |`);
}

// The fake deployment's /home/ada/long: a thousand turns, from its first event.
const long = new SessionLog();
longSession(long, 1000);
// The log the fake daemon sends, which the client reads as durable events.
const { ms, entries } = timed(long.events as unknown as DurableEvent[]);
console.log(`\nThe fake deployment's long session: ${long.events.length.toLocaleString("en")} events, ${entries.toLocaleString("en")} entries, ${ms} ms`);
