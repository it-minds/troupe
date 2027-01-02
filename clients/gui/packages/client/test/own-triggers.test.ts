// A person's own triggers (troupe #1235, #1281, #1490): the words both apps say them in, the
// methods the client asks by name, whether a plane has them, the form a person puts one of
// their own with, and the fake plane answering as the real one does: the owner's own put,
// switched off, on, run now and removed, anybody else's refused.

import assert from "node:assert/strict";
import { after, before, describe, it } from "node:test";
import {
  PlaneClient,
  TroupeRpcError,
  autoRules,
  blankOwnTrigger,
  editableOwnTrigger,
  knowsOwnTriggers,
  checkRunLine,
  kindWords,
  lastRunWords,
  ownTriggerFields,
  ownRunGoing,
  ownRunRefusal,
  ownRunWords,
  ownTriggerProblem,
  ownTriggerPut,
  ownTriggerPutRefusal,
  ownTriggerYaml,
  ownTriggerRefusal,
  ownTriggerState,
  planeKnowsOwnTriggers,
  proposalTriggerLine,
  removeConfirm,
  runNowConfirm,
  triggerOfProposal,
  utcWords,
  runFinishParts,
  runActionsLines,
  runOutcomeWords,
  runPublishedWords,
  runSessionLink,
} from "../src/index.js";
import type { OwnTrigger, OwnTriggerRan } from "../src/index.js";
import { FakeIdp } from "./support/idp.js";
import { nextCronRun } from "./support/ownTriggers.js";
import { FakePlane } from "./support/plane.js";
import { FakeWorker } from "./support/worker.js";

const own: OwnTrigger = {
  id: "trg-1",
  team: "core",
  name: "rerun-weekly-numbers",
  principal: "svc:core/own-ada",
  enabled: true,
  source: { kind: "schedule", cron: "0 6 * * 1" },
  cron: "0 6 * * 1",
  next_run_at: "2026-11-30T06:00:00Z",
  last_run: { fired_at: "2026-11-23T06:00:00Z", state: "done", session_id: "s-run" },
  budget_micros: 1_000_000,
  profile: "dev",
  session_id: "s-1",
  artifact_id: "art-1",
};

describe("a person's own triggers, in words", () => {
  it("say whether each is on, when it runs next and how its last run went, in UTC", () => {
    assert.equal(utcWords("2026-11-30T06:00:00Z"), "Mon 30 Nov, 06:00 UTC");
    assert.equal(ownTriggerState(own), "On, every Monday at 06:00 UTC; next Mon 30 Nov, 06:00 UTC");
    assert.equal(ownTriggerState({ ...own, enabled: false, next_run_at: null }), "Off: it does not run until you switch it on");
    assert.equal(lastRunWords(own), "Last ran Mon 23 Nov, 06:00 UTC: finished");
    assert.equal(lastRunWords({ last_run: { fired_at: "2026-11-23T06:00:00Z", state: "skipped", session_id: null, reason: "one at a time" } }), "Last ran Mon 23 Nov, 06:00 UTC: skipped, one at a time");
    assert.equal(lastRunWords({ last_run: null }), "Not run yet");
    assert.match(removeConfirm(own), /^Remove “rerun-weekly-numbers”\? .*cannot be undone\.$/);
  });

  it("put the trigger's state on the proposal's record line, and nothing where the list is not known", () => {
    const accepted = { result: { team: "core", name: "rerun-weekly-numbers" } };
    assert.equal(triggerOfProposal(accepted, [own]), own);
    assert.equal(triggerOfProposal({ result: { team: "eng", name: "rerun-weekly-numbers" } }, [own]), undefined);
    assert.equal(proposalTriggerLine(own), "It is on; next run Mon 30 Nov, 06:00 UTC.");
    assert.equal(proposalTriggerLine({ ...own, enabled: false }), "It is switched off.");
    assert.equal(proposalTriggerLine(null), "It has been removed.");
    assert.equal(proposalTriggerLine(undefined), null);
  });

  it("say which kind each is, how a run a yes asked for stands, and why one failed", () => {
    assert.equal(kindWords({ kind: "own" }), "A prompt of yours");
    assert.equal(kindWords({ kind: "rerun", starts_from: { session_id: "s-1", seq: 3 } }), "Rerun of a session");
    assert.equal(kindWords({ kind: "rerun", starts_from: null }), "Rerun of a session, starts with no files");
    // A plane from before says nothing of where a rerun starts, and nothing is claimed.
    assert.equal(kindWords({ kind: "rerun" }), "Rerun of a session");
    const failed = { fired_at: "2026-11-23T06:00:00Z", state: "failed", session_id: null, reason: "the session its files come from was erased" };
    assert.equal(lastRunWords({ last_run: failed }), "Last ran Mon 23 Nov, 06:00 UTC: failed, the session its files come from was erased");
    assert.equal(runOutcomeWords(failed), "failed: the session its files come from was erased");
    assert.equal(checkRunLine({ last_run: { ...failed, state: "running", reason: null } }), "Its run is going.");
    assert.equal(checkRunLine({ last_run: null }), null);
    assert.equal(checkRunLine({ last_run: { fired_at: "2026-12-24T10:12:00Z", state: "done", outcome: "done", session_id: "s", artifact_id: "art-1", artifact_version: 4 } }), "Last ran Thu 24 Dec, 10:12 UTC: finished. Published art-1, version 4.");
  });

  it("say why a change did not go through, and what to do on a plane without them", () => {
    const older = new TroupeRpcError("trigger.own.disable", { code: -32601, message: "method_not_found", data: { method: "trigger.own.disable" } });
    assert.match(ownTriggerRefusal(older, "off"), /^It was not switched off: this plane does not let you change your own triggers yet; a team admin can/);
    const theirs = new TroupeRpcError("trigger.own.delete", { code: -32004, message: "forbidden", data: { reason: "core/nightly runs as svc:core/nightly, not as your own principal svc:core/own-ada" } });
    assert.equal(ownTriggerRefusal(theirs, "remove"), "It was not removed: core/nightly runs as svc:core/nightly, not as your own principal svc:core/own-ada.");
  });

  it("ask once more before a run now, and say what it answered", () => {
    assert.equal(runNowConfirm(own), "Run “rerun-weekly-numbers” now? It is one run of it, as its schedule starts one, on your budget: up to $1.00 a run. Its schedule stays as it is.");
    assert.equal(ownRunWords("weekly", { state: "created", run: { id: "r-1", source: "manual", fired_at: "2026-12-08T09:00:00Z", state: "created", session_id: "s-1" } }), "weekly started.");
    assert.equal(
      ownRunWords("weekly", { state: "skipped", run: { id: "r-1", source: "manual", fired_at: "2026-12-08T09:00:00Z", state: "skipped", session_id: null, reason: "weekly allows 1 run at once (concurrency), and one is going" } }),
      "weekly did not start: weekly allows 1 run at once (concurrency), and one is going.",
    );
    const going = new TroupeRpcError("trigger.own.run", { code: -32006, message: "conflict", data: { run: "r-1", session_id: "s-going", reason: "a run of it is still going, and a trigger of yours runs one at a time" } });
    assert.equal(ownRunRefusal(going, "weekly"), "weekly did not start: a run of it is still going, and a trigger of yours runs one at a time.");
    assert.equal(ownRunGoing(going), "s-going");
    const off = new TroupeRpcError("trigger.own.run", { code: -32004, message: "forbidden", data: { reason: "it is switched off; switch it on to run it" } });
    assert.equal(ownRunRefusal(off, "weekly"), "weekly did not start: it is switched off; switch it on to run it.");
    assert.equal(ownRunGoing(off), null);
    const older = new TroupeRpcError("trigger.own.run", { code: -32601, message: "method_not_found", data: { method: "trigger.own.run" } });
    assert.match(ownRunRefusal(older, "weekly"), /^weekly did not start: this plane does not run a trigger of yours by hand yet; a team admin can/);
  });

  it("are offered only where the plane's initialize says own_triggers", async () => {
    assert.equal(knowsOwnTriggers({ own_triggers: true }), true);
    assert.equal(knowsOwnTriggers({ lifespans: true }), false);
    assert.equal(await planeKnowsOwnTriggers({ rpc: async <T,>(): Promise<T> => ({ capabilities: { own_triggers: true } }) as T }), true);
    assert.equal(await planeKnowsOwnTriggers({ rpc: async <T,>(): Promise<T> => ({ capabilities: {} }) as T }), false);
  });

  it("are asked of the plane by their names", async () => {
    const asked: unknown[] = [];
    const fetchImpl = (async (_url: string, init: { body: string }) => {
      const body = JSON.parse(init.body) as { id: number; method: string; params: unknown };
      asked.push([body.method, body.params]);
      return new Response(JSON.stringify({ jsonrpc: "2.0", id: body.id, result: {} }), { status: 200 });
    }) as unknown as typeof fetch;
    const plane = new PlaneClient("http://plane.test", fetchImpl);
    await plane.listOwnTriggers("t");
    await plane.switchOwnTrigger("t", "trg-1", false);
    await plane.switchOwnTrigger("t", "trg-1", true);
    await plane.removeOwnTrigger("t", "trg-1");
    await plane.putOwnTrigger("t", { team: "core", name: "morning", cron: "0 7 * * 1-5" });
    await plane.runOwnTrigger("t", "core/morning");
    assert.deepEqual(asked, [
      ["trigger.own.list", {}],
      ["trigger.own.disable", { trigger: "trg-1" }],
      ["trigger.own.enable", { trigger: "trg-1" }],
      ["trigger.own.delete", { trigger: "trg-1" }],
      ["trigger.own.put", { team: "core", name: "morning", cron: "0 7 * * 1-5" }],
      ["trigger.own.run", { trigger: "core/morning" }],
    ]);
  });
});

describe("a trigger of the person's own, the form", () => {
  const mine: OwnTrigger = { ...own, kind: "own", name: "morning", cron: "0 7 * * 1-5", agent: null, prompt: "Summarise the night's pull requests.", allow: ["webfetch"], budget_micros: 2_000_000, session_id: null, artifact_id: null };

  it("puts a new one whole, and an edit as the name and what changed", () => {
    const fields = { ...blankOwnTrigger("dev", "core"), name: "morning", prompt: "Summarise the night's pull requests.", budget: "2", allow: ["webfetch"] };
    assert.deepEqual(ownTriggerPut(fields), { team: "core", name: "morning", profile: "dev", agent: null, cron: "0 7 * * 1-5", prompt: "Summarise the night's pull requests.", budget_micros: 2_000_000, allow: ["webfetch"] });
    const edit = { ...ownTriggerFields(mine), prompt: "Only the merged ones." };
    assert.deepEqual(ownTriggerPut(edit, mine), { team: "core", name: "morning", prompt: "Only the merged ones." });
    assert.deepEqual(ownTriggerPut(ownTriggerFields(mine), mine), { team: "core", name: "morning" });
  });

  it("sends a lifespan only where it is not throwaway, the default, and an edit only where it changed (troupe #1536)", () => {
    const fields = { ...blankOwnTrigger("dev", "core"), name: "morning", prompt: "Go." };
    assert.equal(fields.lifespan, "throwaway");
    assert.equal("lifespan" in ownTriggerPut(fields), false);
    assert.equal(ownTriggerPut({ ...fields, lifespan: "normal" }).lifespan, "normal");
    // One from before the field, whose runs were normal, stays normal unless changed.
    assert.equal(ownTriggerFields(mine).lifespan, "normal");
    assert.deepEqual(ownTriggerPut({ ...ownTriggerFields(mine), lifespan: "persistent" }, mine), { team: "core", name: "morning", lifespan: "persistent" });
  });

  it("asks to be told when a run ends only when ticked, so a plane from before it takes the rest", () => {
    const fields = { ...blankOwnTrigger("dev", "core"), name: "morning", prompt: "Go." };
    assert.equal(fields.tell, false);
    assert.equal("notify_on_end" in ownTriggerPut(fields), false);
    assert.equal(ownTriggerPut({ ...fields, tell: true }).notify_on_end, true);
    assert.deepEqual(ownTriggerPut({ ...ownTriggerFields(mine), tell: true }, mine), { team: "core", name: "morning", notify_on_end: true });
    const told = { ...mine, notify_on_end: true };
    assert.equal(ownTriggerFields(told).tell, true);
    assert.deepEqual(ownTriggerPut({ ...ownTriggerFields(told), tell: false }, told), { team: "core", name: "morning", notify_on_end: false });
  });

  it("says what is wrong before anything is sent", () => {
    const fields = { ...blankOwnTrigger("dev", "core"), name: "morning", prompt: "Go." };
    assert.equal(ownTriggerProblem(fields), null);
    assert.match(ownTriggerProblem({ ...fields, name: "Morning PRs" }) ?? "", /^A name is lowercase letters/);
    assert.match(ownTriggerProblem({ ...fields, prompt: " " }) ?? "", /^Say what each run is asked/);
    assert.match(ownTriggerProblem({ ...fields, budget: "0" }) ?? "", /^A run's budget/);
    assert.match(ownTriggerProblem({ ...fields, schedule: { every: "custom", hour: 6, day: 1, cron: "0 7 *" } }) ?? "", /^A schedule is five fields/);
  });

  it("offers the profile's own allow rules to tick, and edits only what a person put", () => {
    assert.deepEqual(
      autoRules([
        { tool: "webfetch", pattern: null, access: "allow", from: "profile" },
        { tool: "shell", pattern: "git push *", access: "ask", from: "profile" },
        { tool: "shell", pattern: "ls *", access: "allow", from: "profile" },
      ]),
      ["webfetch", "shell(ls *)"],
    );
    assert.equal(editableOwnTrigger(mine), true);
    assert.equal(editableOwnTrigger(own), false);
    assert.equal(editableOwnTrigger({ kind: "rerun" }), false);
  });

  it("says a refusal in the plane's words, and what an older or a gitops plane means", () => {
    const refused = new TroupeRpcError("trigger.own.put", { code: -32602, message: "invalid_params", data: { field: "allow", reason: "shell(git push x): the profile dev asks before shell(git push *)" } });
    assert.equal(ownTriggerPutRefusal(refused, false), "It was not made: shell(git push x): the profile dev asks before shell(git push *).");
    const older = new TroupeRpcError("trigger.own.put", { code: -32601, message: "method_not_found", data: { method: "trigger.own.put" } });
    assert.match(ownTriggerPutRefusal(older, true), /^It was not saved: this plane does not take a trigger of your own yet/);
    const gitops = new TroupeRpcError("trigger.own.put", { code: -32015, message: "managed_by_gitops", data: { yaml: "kind: Trigger\n", path: "triggers/core/morning.yaml" } });
    assert.match(ownTriggerPutRefusal(gitops, false), /commit the file below there, as triggers\/core\/morning\.yaml\.$/);
    assert.equal(ownTriggerYaml(gitops), "kind: Trigger\n");
    assert.equal(ownTriggerYaml(refused), null);
  });
});

describe("the fake plane's own triggers", () => {
  let idp: FakeIdp;
  let worker: FakeWorker;
  let plane: FakePlane;
  let older: FakePlane;

  before(async () => {
    idp = await FakeIdp.start();
    worker = await FakeWorker.start();
    plane = await FakePlane.start({ idp, worker });
    older = await FakePlane.start({ idp, worker, beforeOwnTriggers: true });
  });
  after(async () => {
    await older.stop();
    await plane.stop();
    await worker.stop();
    await idp.stop();
  });

  it("lists the owner's own, switches them and removes them, and refuses anybody else", () => {
    plane.seedOwnTrigger("ada@example.com", { name: "weekly", team: "core" });
    plane.seedOwnTrigger("bea@example.com", { name: "beas", team: "core" });

    const listed = plane.rpcAs("ada@example.com", "trigger.own.list", {}) as { result: { triggers: OwnTrigger[] } };
    assert.deepEqual(
      listed.result.triggers.map((t) => t.name),
      ["weekly"],
    );
    assert.ok(listed.result.triggers[0]?.next_run_at);

    const off = plane.rpcAs("ada@example.com", "trigger.own.disable", { trigger: "core/weekly" }) as { result: { trigger: OwnTrigger } };
    assert.equal(off.result.trigger.enabled, false);
    assert.equal(off.result.trigger.next_run_at, null);

    const theirs = plane.rpcAs("ada@example.com", "trigger.own.delete", { trigger: "beas" }) as { error: { message: string; data: { reason: string } } };
    assert.equal(theirs.error.message, "forbidden");
    assert.match(theirs.error.data.reason, /runs as svc:core\/own-bea-example-com, not as your own principal/);

    assert.deepEqual((plane.rpcAs("ada@example.com", "trigger.own.delete", { trigger: "weekly" }) as { result: unknown }).result, { team: "core", name: "weekly", deleted: true });
    assert.deepEqual(
      plane.ownTriggerAudit.map((a) => [a.action, a.subject, a.detail["via"]]),
      [
        ["trigger.put", "core/weekly", "own"],
        ["trigger.delete", "core/weekly", "own"],
      ],
    );
  });

  it("puts one of the person's own under a yes's rules, and refuses what a run could not do", () => {
    const put = (params: Record<string, unknown>): { result?: { trigger: OwnTrigger; created: boolean }; error?: { message: string; data: Record<string, unknown> } } =>
      plane.rpcAs("cy@example.com", "trigger.own.put", { team: "core", name: "morning", profile: "dev", cron: "0 7 * * 1-5", prompt: "Summarise.", ...params }) as never;
    const made = put({ allow: ["webfetch"] });
    assert.equal(made.result?.created, true);
    assert.equal(made.result?.trigger.kind, "own");
    assert.equal(made.result?.trigger.principal, "svc:core/own-cy-example-com");
    assert.deepEqual(made.result?.trigger.allow, ["webfetch"]);
    assert.equal(put({ prompt: "Only the merged ones." }).result?.created, false);
    const asked = put({ allow: ["shell(git push origin)"] });
    assert.equal(asked.error?.message, "invalid_params");
    assert.equal(asked.error?.data["rule"], "shell(git push origin)");
    assert.equal(put({ agent: "nobody" }).error?.data["field"], "agent");
    for (const n of [2, 3, 4, 5]) put({ name: `t${n}` });
    assert.equal(put({ name: "sixth" }).error?.data["limit"], 5);
    plane.ownTriggersNoScheduling.add("core");
    assert.match(String(put({ name: "morning" }).error?.data["reason"]), /^core does not let members schedule/);
    plane.ownTriggersNoScheduling.delete("core");
  });

  it("runs the owner's own now, once while one is going, never while it is off or anybody else's", () => {
    plane.seedOwnTrigger("dee@example.com", { name: "nightly", team: "core" });
    plane.seedOwnTrigger("eve@example.com", { name: "eves", team: "core" });

    const ran = plane.rpcAs("dee@example.com", "trigger.own.run", { trigger: "nightly" }) as { result: OwnTriggerRan };
    assert.equal(ran.result.run.source, "manual");
    assert.equal(ran.result.trigger.last_run?.state, "running");
    assert.equal(ran.result.trigger.last_run?.session_id, ran.result.session_id);

    const again = plane.rpcAs("dee@example.com", "trigger.own.run", { trigger: "core/nightly" }) as { error: { message: string; data: { session_id: string; run: string } } };
    assert.equal(again.error.message, "conflict");
    assert.equal(again.error.data.session_id, ran.result.session_id);
    assert.equal(again.error.data.run, ran.result.run.id);

    const theirs = plane.rpcAs("dee@example.com", "trigger.own.run", { trigger: "eves" }) as { error: { message: string } };
    assert.equal(theirs.error.message, "forbidden");

    plane.rpcAs("eve@example.com", "trigger.own.disable", { trigger: "eves" });
    const off = plane.rpcAs("eve@example.com", "trigger.own.run", { trigger: "eves" }) as { error: { message: string; data: { reason: string } } };
    assert.equal(off.error.message, "forbidden");
    assert.equal(off.error.data.reason, "it is switched off; switch it on to run it");

    assert.deepEqual(
      plane.ownTriggerAudit.filter((a) => a.action === "trigger.own.run").map((a) => [a.actor, a.subject, a.detail["via"]]),
      [["dee@example.com", "core/nightly", "own"]],
    );
  });

  it("is a method the older plane does not have", () => {
    assert.equal((older.rpcAs("ada@example.com", "trigger.own.list", {}) as { error: { message: string } }).error.message, "method_not_found");
  });

  it("works a schedule's next minute out as the plane does", () => {
    assert.equal(nextCronRun("0 6 * * 1", new Date("2026-11-28T10:15:30Z")), "2026-11-30T06:00:00Z");
    assert.equal(nextCronRun("*/15 * * * *", new Date("2026-11-28T23:59:00Z")), "2026-11-29T00:00:00Z");
    assert.equal(nextCronRun("0 6 * * 1-5", new Date("2026-11-28T10:00:00Z")), "2026-11-30T06:00:00Z");
  });
});

describe("a run's record (troupe #1536)", () => {
  it("says how a run ended from its record, and how it stands while it runs", () => {
    assert.equal(runOutcomeWords({ state: "done", outcome: "done", reason: null }), "finished");
    assert.equal(runOutcomeWords({ state: "failed", outcome: "interrupted", reason: "the pod lost it" }), "interrupted: the pod lost it");
    assert.equal(runOutcomeWords({ state: "running", outcome: null, reason: null }), "running");
    assert.equal(runOutcomeWords({ state: "skipped", reason: "a run is going" }), "skipped: a run is going");
    assert.equal(lastRunWords({ last_run: { fired_at: "2026-11-23T06:00:00Z", state: "done", outcome: "stopped", reason: "its loop was stopped: requested", session_id: null } }), "Last ran Mon 23 Nov, 06:00 UTC: stopped: its loop was stopped: requested");
  });

  it("says what a run did by server and tool, and that a done run with a failed call has problems", () => {
    const actions = [
      { server: "mail", tool: "send", ok: 7, failed: 1, refused: 0, stopped: 0 },
      { server: "mail", tool: "search", ok: 1, failed: 0, refused: 0, stopped: 0 },
      { server: null, tool: "shell", ok: 0, failed: 0, refused: 2, stopped: 1 },
      { server: null, tool: "*", ok: 3, failed: 0, refused: 0, stopped: 0 },
    ];
    assert.deepEqual(runActionsLines({ actions }), ["mail: send 7 done, 1 failed; search 1 done", "built-in: shell 2 refused, 1 stopped", "others: further tools 3 done"]);
    assert.deepEqual(runActionsLines({}), []);
    assert.equal(runOutcomeWords({ state: "done", outcome: "done", problems: 1 }), "finished with problems");
    assert.equal(runOutcomeWords({ state: "done", outcome: "done", problems: 0 }), "finished");
    assert.equal(lastRunWords({ last_run: { fired_at: "2026-11-23T06:00:00Z", state: "done", outcome: "done", session_id: null, problems: 2 } }), "Last ran Mon 23 Nov, 06:00 UTC: finished with problems, 2 failed calls");
  });

  it("greys a link to an erased session, and says what a run published and its finish in order", () => {
    assert.deepEqual(runSessionLink({ session_id: "s-1", session_erased: true }), { id: "s-1", erased: true });
    assert.deepEqual(runSessionLink({ session_id: "s-1" }), { id: "s-1", erased: false });
    assert.equal(runSessionLink({ session_id: null }), null);
    assert.equal(runPublishedWords({ artifact_id: "art-1", artifact_version: 2 }), "Published art-1, version 2");
    assert.equal(runPublishedWords({ artifact_id: null }), null);
    assert.deepEqual(runFinishParts({ finish: { needs: "none", summary: "done", cut: "x" } }), [
      { part: "summary", text: "done" },
      { part: "needs", text: "none" },
    ]);
    assert.deepEqual(runFinishParts({ finish: null }), []);
  });
});
