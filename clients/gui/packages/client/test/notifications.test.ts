// What a person chose to be told of (troupe #1329): the choices as the plane answers them,
// each on unless it was turned off; whether a plane keeps them; the two methods by name; and
// a change in another client, which the plane says on the person's watch and the watch
// hands on. The fake plane keeps them as the plane does, and tells a run's ending by them.

import assert from "node:assert/strict";
import type { AddressInfo } from "node:net";
import { after, before, describe, it } from "node:test";
import { WebSocketServer, WebSocket as NodeWebSocket } from "ws";
import type { WebSocket as ServerSocket } from "ws";
import {
  NOTIFY_EVENTS,
  choicesFrom,
  knowsNotifications,
  planeKnowsNotifications,
  planeNotifications,
  runEvent,
  setPlaneNotification,
  wantsNotification,
  watchRemote,
  withChoice,
} from "../src/index.js";

const answer = {
  kinds: ["app", "push"],
  events: [
    { event: "waiting", channels: { app: true, push: true } },
    { event: "turn_ended", channels: { app: false, push: true } },
    { event: "loop_stopped", channels: { app: true, push: true } },
    { event: "run_ended", channels: { app: true, push: false } },
    { event: "run_failed", channels: { app: true, push: true } },
  ],
};

describe("what a person chose to be told of", () => {
  it("is on for every event until it is turned off, a kind at a time", () => {
    for (const event of NOTIFY_EVENTS) assert.equal(wantsNotification({}, event), true);
    const choices = choicesFrom(answer);
    assert.equal(wantsNotification(choices, "turn_ended"), false);
    assert.equal(wantsNotification(choices, "turn_ended", "push"), true);
    assert.equal(wantsNotification(choices, "run_ended"), true);
    assert.equal(wantsNotification(choices, "run_ended", "push"), false);
    assert.equal(wantsNotification(choices, "waiting"), true);
    const off = withChoice(choices, "waiting", "app", false);
    assert.equal(wantsNotification(off, "waiting"), false);
    assert.equal(wantsNotification(off, "waiting", "push"), true);
    assert.equal(wantsNotification(choices, "waiting"), true);
  });

  it("reads nothing into an answer that is not one, or an event it does not know", () => {
    assert.deepEqual(choicesFrom(null), {});
    assert.deepEqual(choicesFrom({ events: "all" }), {});
    assert.deepEqual(choicesFrom({ events: [{ event: "mentions", channels: { app: false } }, null, { event: "waiting", channels: { app: "no", email: false } }] }), { waiting: {} });
  });

  it("takes a failed run for a row of its own", () => {
    assert.equal(runEvent({ state: "failed" }), "run_failed");
    assert.equal(runEvent({ state: "done" }), "run_ended");
  });

  it("is kept on the plane only where its initialize says notifications", async () => {
    assert.equal(knowsNotifications({ notifications: true }), true);
    assert.equal(knowsNotifications({ web_push: true }), false);
    assert.equal(knowsNotifications(null), false);
    assert.equal(await planeKnowsNotifications({ rpc: async <T,>(): Promise<T> => ({ capabilities: { notifications: true } }) as T }), true);
    assert.equal(await planeKnowsNotifications({ rpc: async <T,>(): Promise<T> => ({ capabilities: {} }) as T }), false);
  });

  it("is asked of the plane by its names", async () => {
    const asked: unknown[] = [];
    const auth = {
      rpc: async <T,>(method: string, params?: unknown): Promise<T> => {
        asked.push(params === undefined ? [method] : [method, params]);
        return answer as T;
      },
    };
    assert.deepEqual(await planeNotifications(auth), choicesFrom(answer));
    assert.deepEqual(await setPlaneNotification(auth, "run_failed", "app", false), choicesFrom(answer));
    assert.deepEqual(asked, [["me.notifications"], ["me.notifications.set", { event: "run_failed", kind: "app", enabled: false }]]);
  });
});

describe("a change made in another client", () => {
  let wss: WebSocketServer;
  let url = "";

  before(async () => {
    wss = new WebSocketServer({ port: 0, host: "127.0.0.1", path: "/v1/relay/watch" });
    await new Promise<void>((r) => wss.once("listening", () => r()));
    wss.on("connection", (ws: ServerSocket) => {
      ws.on("message", (raw) => {
        const msg = JSON.parse(String(raw)) as { id?: number; method?: string };
        if (msg.method !== "initialize") return;
        ws.send(JSON.stringify({ jsonrpc: "2.0", id: msg.id, result: { protocol_version: "1", server_info: { name: "troupe-plane" }, scopes: [], capabilities: { notifications_changed: true }, sessions: [] } }));
        ws.send(JSON.stringify({ jsonrpc: "2.0", method: "notifications.changed", params: answer }));
      });
    });
    url = `http://127.0.0.1:${(wss.address() as AddressInfo).port}`;
  });

  after(async () => {
    for (const c of wss.clients) c.terminate();
    await new Promise<void>((r) => wss.close(() => r()));
  });

  it("is handed on by the watch, whole", async () => {
    const told: unknown[] = [];
    const watch = watchRemote({ planeUrl: url, token: async () => "t", onSessions: () => undefined, onNotifications: (chosen) => told.push(chosen), WebSocketImpl: NodeWebSocket as unknown as typeof WebSocket });
    try {
      for (let i = 0; i < 100 && told.length === 0; i += 1) await new Promise((r) => setTimeout(r, 10));
      assert.deepEqual(told, [answer]);
      assert.equal(wantsNotification(choicesFrom(told[0]), "turn_ended"), false);
    } finally {
      watch.close();
    }
  });
});
