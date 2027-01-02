// Web Push (troupe #1315): the methods the client asks by name, whether a plane has them, the
// key a browser subscribes with as bytes, and what a notification of a run that ended says,
// which the open app and the service worker both say.

import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { PlaneClient, applicationServerKey, knowsWebPush, planeKnowsWebPush, runEndedWords } from "../src/index.js";
import type { RunEnded } from "../src/index.js";

const ended: RunEnded = { run_id: "r-1", session_id: "s-run", team: "eng", trigger: "morning-prs", state: "done", ended_at: "2026-11-30T07:01:00Z" };

describe("Web Push", () => {
  it("is offered only where the plane's initialize says web_push", async () => {
    assert.equal(knowsWebPush({ web_push: true }), true);
    assert.equal(knowsWebPush({ own_triggers: true }), false);
    assert.equal(await planeKnowsWebPush({ rpc: async <T,>(): Promise<T> => ({ capabilities: { web_push: true } }) as T }), true);
    assert.equal(await planeKnowsWebPush({ rpc: async <T,>(): Promise<T> => ({ capabilities: {} }) as T }), false);
  });

  it("is asked of the plane by its names", async () => {
    const asked: unknown[] = [];
    const fetchImpl = (async (_url: string, init: { body: string }) => {
      const body = JSON.parse(init.body) as { id: number; method: string; params: unknown };
      asked.push([body.method, body.params]);
      return new Response(JSON.stringify({ jsonrpc: "2.0", id: body.id, result: {} }), { status: 200 });
    }) as unknown as typeof fetch;
    const plane = new PlaneClient("http://plane.test", fetchImpl);
    const subscription = { endpoint: "https://fcm.googleapis.com/fcm/send/abc", keys: { p256dh: "BCVx", auth: "BTBZ" } };
    await plane.pushAbout("t");
    await plane.pushSubscribe("t", subscription);
    await plane.pushUnsubscribe("t", subscription.endpoint);
    assert.deepEqual(asked, [
      ["me.push", {}],
      ["me.push.subscribe", subscription],
      ["me.push.unsubscribe", { endpoint: subscription.endpoint }],
    ]);
  });

  it("subscribes with the plane's key as the 65 bytes it is", () => {
    const key = applicationServerKey("BP4z9KsN6nGRTbVYI_c7VJSPQTBtkgcy27mlmlMoZIIgDll6e3vCYLocInmYWAmS6TlzAC8wEqKK6PBru3jl7A8");
    assert.equal(key.length, 65);
    assert.equal(key[0], 4);
    assert.equal(key[64], 0x0f);
  });

  it("says a run that ended by its trigger and team, and how it went", () => {
    assert.deepEqual(runEndedWords(ended), { title: "morning-prs in eng", body: "The run is done" });
    assert.deepEqual(runEndedWords({ ...ended, team: null, pull_request: "https://github.com/o/r/pull/1" }), {
      title: "morning-prs",
      body: "The run is done, and opened https://github.com/o/r/pull/1",
    });
    assert.equal(runEndedWords({ ...ended, state: "failed", failed_reason: "the budget ran out" }).body, "The run failed: the budget ran out");
    assert.equal(runEndedWords({ ...ended, state: "failed", done_reason: "stopped" }).body, "The run failed: stopped");
    assert.equal(runEndedWords({ ...ended, state: "failed" }).body, "The run failed");
    assert.equal(runEndedWords({ ...ended, problems: 0 }).body, "The run is done");
    assert.equal(runEndedWords({ ...ended, problems: 1 }).body, "The run is done, with 1 failed call");
  });
});
