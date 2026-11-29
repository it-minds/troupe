// A pod session parked because its pod would not run it as its agent (troupe #1267): the row
// says so, a wake is refused naming the agent that is gone and the ones to move to, and its
// owner moves it to one of those, after which it is asleep and named by the new agent.

import assert from "node:assert/strict";
import { test } from "node:test";
import { TroupeRpcError, moveAsk, moveRefusal, movedSentence, parkedFor, parkedRefusal, parkedSentence, rowFromPlane } from "../src/index.js";
import type { SessionRow } from "../src/index.js";
import { startHarness } from "./support/harness.js";

test("a parked row says which agent is gone, and the words say what to do", () => {
  const row = rowFromPlane({ id: "s-1", profile: "dev", state: "read_only", failed_reason: "agent_not_here", agent: "pr-reviewer" } as SessionRow);
  const parked = parkedFor(row);
  assert.deepEqual(parked, { agent: "pr-reviewer", profile: "dev", hasPrompt: false });
  assert.equal(parkedSentence(parked!), "This session ran as pr-reviewer, which dev no longer offers, so it is read-only. Everything it did is still here.");
  assert.equal(moveAsk(parked!, true), "Move it to an agent dev offers to carry on: it wakes as that agent when you send.");
  assert.equal(moveAsk(parked!, false), "Its owner can move it to an agent dev offers.");
  assert.equal(movedSentence("triager"), "Moved to triager. It is asleep; sending wakes it as triager.");

  // One that never ran still holds the prompt it waited with, and says so rather than that it ran.
  const unrun = parkedFor(rowFromPlane({ id: "s-4", profile: "dev", state: "read_only", failed_reason: "agent_not_here", agent: "pr-reviewer", has_prompt: true } as SessionRow));
  assert.deepEqual(unrun, { agent: "pr-reviewer", profile: "dev", hasPrompt: true });
  assert.equal(parkedSentence(unrun!), "This session was to run as pr-reviewer, which dev no longer offers, so it is read-only. It still has the prompt you gave it.");

  // Read-only for another reason, or asleep, is not parked for its agent.
  assert.equal(parkedFor(rowFromPlane({ id: "s-2", profile: "dev", state: "read_only" } as SessionRow)), null);
  assert.equal(parkedFor(rowFromPlane({ id: "s-3", profile: "dev", state: "dormant", agent: "build" } as SessionRow)), null);
  assert.equal(moveRefusal(new TroupeRpcError("session.agent.set", { code: -32601, message: "method_not_found" })), "It was not moved: this plane does not move a session to another agent yet.");
});

test("a wake of a parked session names the agents to move to, and its owner moves it", async (t) => {
  const h = await startHarness();
  t.after(() => h.stop());
  const auth = await h.signIn();

  const created = await auth.withToken((plane, token) => plane.createSession(token, { profile: "dev" }));
  h.plane.park(created.session_id, "pr-reviewer");

  const refused = await auth.withToken((plane, token) => plane.openSession(token, created.session_id, "activate")).then(
    () => null,
    (e: unknown) => e,
  );
  const named = parkedRefusal(refused);
  assert.ok(named, "the wake is refused as parked for its agent");
  assert.equal(named.agent, "pr-reviewer");
  assert.ok(named.agents.length > 0, "the agents to move to");
  const to = named.agents[0]!;

  const notOffered = await auth.withToken((plane, token) => plane.setSessionAgent(token, created.session_id, "pr-reviewer")).then(
    () => null,
    (e: unknown) => e,
  );
  assert.ok(notOffered instanceof TroupeRpcError && notOffered.code === -32602, "an agent the profile does not offer is refused");

  const moved = await auth.withToken((plane, token) => plane.setSessionAgent(token, created.session_id, to));
  assert.equal(moved.state, "dormant");
  assert.equal(moved.agent, to);
  assert.equal(moved.failed_reason ?? null, null);
  assert.deepEqual(h.plane.agentMoves, [{ session_id: created.session_id, agent: to, by: "alice@example.com" }]);
});
