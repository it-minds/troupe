// `session.effort.get` and `session.effort.set` from the client, and what the transcript says
// of the change: one line for each of the two that moved. The daemon is the fake the desktop
// app's tests use, over a real socket.

import assert from "node:assert/strict";
import { after, before, describe, it } from "node:test";
import { DaemonClient, ErrorCodes, SessionView, TroupeRpcError, emptyTranscript, fold, limitSentences, type DurableEvent, type ProfileView } from "../src/index.js";
import { FakeDaemon } from "./support/daemon.js";

const lines = (events: DurableEvent[]): string[] =>
  events.reduce((state, e) => fold(state, e), emptyTranscript).entries.map((x) => (x as { text?: string }).text ?? "");

describe("session.effort", () => {
  let daemon: FakeDaemon;
  let client: DaemonClient;

  before(async () => {
    daemon = new FakeDaemon({ osUser: "ada" });
    await daemon.start();
    client = new DaemonClient({ transport: "ws", port: daemon.port, token: daemon.token });
  });

  after(async () => {
    client.disconnect();
    await daemon.stop();
  });

  it("sets and drops the choice, and the transcript says what moved", async () => {
    const session = daemon.seed("/home/ada/repo");
    const view = new SessionView(await client.connection(), session.id);
    assert.equal((await view.getEffort()).effort.chosen, null);

    await view.setEffort({ effort: "high" });
    await view.setEffort({ effort: null });
    const call = daemon.calls.filter((c) => c.method === "session.effort.set")[1]!;
    assert.equal(call.params["effort"], null);
    assert.equal(typeof call.params["command_id"], "string");

    const changes = session.log.events.filter((e) => e.type === "session_effort_changed") as unknown as DurableEvent[];
    assert.deepEqual(lines(changes), ["Reasoning effort is now high.", "Reasoning effort is the model's default again."]);
  });

  it("is refused as conflict, with the reason, above the ceiling", async () => {
    daemon.effortModel = { ...daemon.effortModel, limit: "medium", limitSource: "organisation" };
    const session = daemon.seed("/home/ada/repo");
    const view = new SessionView(await client.connection(), session.id);
    await assert.rejects(view.setEffort({ effort: "high" }), (e: unknown) => {
      assert.ok(e instanceof TroupeRpcError);
      assert.equal(e.code, ErrorCodes.conflict);
      assert.equal(e.data?.["reason"], "Your organisation allows reasoning effort up to medium.");
      return true;
    });
    assert.equal(session.log.events.some((e) => e.type === "session_effort_changed"), false);
  });

  it("says a profile's ceiling in its limits' sentences", () => {
    const view = { limits: { max_effort: "medium" } } as unknown as ProfileView;
    assert.deepEqual(limitSentences(view), ["Reasoning effort goes up to medium."]);
  });
});
