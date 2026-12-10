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
  DELIVERY_STATE_WORDS,
  NOTIFY_EVENTS,
  channelWords,
  choicesFrom,
  deliveriesByChannel,
  instanceWords,
  knowsWebhooks,
  knowsNotifications,
  knowsOwnWebhooks,
  knowsPlaneEvents,
  ownMostFrom,
  planeDeliveries,
  planeEventTitle,
  planeEventWords,
  planeKnowsEvents,
  planeKnowsNotifications,
  planeNotifications,
  runEvent,
  setPlaneNotification,
  webhooksFrom,
  wantsNotification,
  watchRemote,
  withChoice,
} from "../src/index.js";
import type { Delivery, PlaneEvent } from "../src/index.js";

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

// The plane says its own sessions' news itself and records each delivery (troupe #1345): an
// event in one fixed shape on the watch, what a notification says of it, whether a plane
// does so, and the person's own list of what it sent.
describe("a plane session's event", () => {
  const event = { id: "s-1:call:c-1", event: "waiting", session_id: "s-1", team: "eng", trigger: null, state: "waiting", reason: "question", link: "/app#/session/s-1", at: "2026-12-03T10:00:00Z" };
  let wss: WebSocketServer;
  let url = "";

  before(async () => {
    wss = new WebSocketServer({ port: 0, host: "127.0.0.1", path: "/v1/relay/watch" });
    await new Promise<void>((r) => wss.once("listening", () => r()));
    wss.on("connection", (ws: ServerSocket) => {
      ws.on("message", (raw) => {
        const msg = JSON.parse(String(raw)) as { id?: number; method?: string };
        if (msg.method !== "initialize") return;
        ws.send(JSON.stringify({ jsonrpc: "2.0", id: msg.id, result: { protocol_version: "1", server_info: { name: "troupe-plane" }, scopes: [], capabilities: { notifications_event: true }, sessions: [] } }));
        // One it cannot read, then one it can.
        ws.send(JSON.stringify({ jsonrpc: "2.0", method: "notifications.event", params: { id: "x", event: "something_else", session_id: "s-1" } }));
        ws.send(JSON.stringify({ jsonrpc: "2.0", method: "notifications.event", params: event }));
      });
    });
    url = `http://127.0.0.1:${(wss.address() as AddressInfo).port}`;
  });

  after(async () => {
    for (const c of wss.clients) c.terminate();
    await new Promise<void>((r) => wss.close(() => r()));
  });

  it("is handed on by the watch in its fixed shape, and one this client cannot read is not", async () => {
    const told: PlaneEvent[] = [];
    const watch = watchRemote({ planeUrl: url, token: async () => "t", onSessions: () => undefined, onPlaneEvent: (e) => told.push(e), WebSocketImpl: NodeWebSocket as unknown as typeof WebSocket });
    try {
      for (let i = 0; i < 100 && told.length === 0; i += 1) await new Promise((r) => setTimeout(r, 10));
      await new Promise((r) => setTimeout(r, 30));
      assert.deepEqual(told, [event]);
    } finally {
      watch.close();
    }
  });

  it("is said in the words this computer says its own sessions' in, lifecycle only", () => {
    assert.equal(planeEventWords({ event: "waiting", reason: "question" }), "Waiting for you: a question");
    assert.equal(planeEventWords({ event: "waiting", reason: "approval" }), "Waiting for you: an approval");
    assert.equal(planeEventWords({ event: "turn_ended", reason: null }), "1 turn finished");
    assert.equal(planeEventWords({ event: "turn_ended", reason: "tool_failures" }), "The turn failed: a tool kept failing");
    assert.equal(planeEventWords({ event: "loop_stopped", reason: "goal_complete" }), "The loop is done: the goal is met");
    assert.equal(planeEventWords({ event: "loop_stopped", reason: "requested" }), "The loop stopped");
    assert.equal(planeEventTitle({ team: "eng" }), "A session in eng");
    assert.equal(planeEventTitle({ team: null }), "A session");
  });

  it("is sent by a plane whose initialize says notification_events, which lists what it sent the person", async () => {
    assert.equal(knowsPlaneEvents({ notification_events: true }), true);
    assert.equal(knowsPlaneEvents({ notifications: true }), false);
    assert.equal(knowsPlaneEvents(null), false);

    const asked: string[] = [];
    const sent = [{ id: "d-1", event: "waiting", instance: "app", state: "undelivered", attempts: 3, reason: "no app was open", session_id: "s-1", team: "eng", trigger: null, at: event.at }];
    const auth = {
      rpc: async <T>(method: string): Promise<T> => {
        asked.push(method);
        return (method === "initialize" ? { capabilities: { notification_events: true } } : { instances: ["app", "push"], deliveries: sent }) as T;
      },
    };
    assert.equal(await planeKnowsEvents(auth), true);
    assert.deepEqual(await planeDeliveries(auth), sent);
    assert.deepEqual(asked, ["initialize", "me.notifications.deliveries"]);
    assert.equal(instanceWords("push"), "in your browser");
    assert.equal(instanceWords("team-webhook"), "on team-webhook");
    assert.equal(instanceWords("slack-dm.0a1b2c3d"), "on slack-dm");
    assert.equal(DELIVERY_STATE_WORDS.undelivered, "Not told");
  });
});

describe("a plane's webhook channels (troupe #1346)", () => {
  it("reads each channel with its events, its default where the person chose nothing, and their handle", () => {
    const answer = {
      instances: ["app", "push", "core-teams", "everyone"],
      events: NOTIFY_EVENTS.map((event) => ({ event, channels: { app: true, push: true, "core-teams": event === "waiting", everyone: true } })),
      webhooks: [
        { name: "core-teams", scope: "team", team: "core", state: "ok", default_on: false, handle: "ada@example.com" },
        { name: "everyone", scope: "organisation", team: null, state: "gone", default_on: true, handle: null },
        { scope: "team" },
      ],
    };
    const [core, everyone, ...rest] = webhooksFrom(answer);
    assert.equal(rest.length, 0);
    assert.deepEqual(core, { name: "core-teams", scope: "team", team: "core", state: "ok", default_on: false, handle: "ada@example.com", events: { waiting: true, turn_ended: false, loop_stopped: false, run_ended: false, run_failed: false, feedback: false } });
    assert.equal(everyone?.state, "gone");
    assert.equal(everyone?.events.run_failed, true);
    // A plane from before them answers none, and says it has none.
    assert.deepEqual(webhooksFrom({ instances: ["app", "push"], events: [] }), []);
    assert.equal(knowsWebhooks({ notification_webhooks: true }), true);
    assert.equal(knowsWebhooks({ notifications: true }), false);
  });
});

describe("a person's own webhooks and deliveries by channel (troupe #1347)", () => {
  it("reads one of the person's own with the name they gave it and its host, never its URL", () => {
    const [own] = webhooksFrom({
      events: [{ event: "waiting", channels: { "slack-dm.0a1b2c3d": true } }],
      webhooks: [{ name: "slack-dm.0a1b2c3d", scope: "person", team: null, state: "ok", default_on: false, handle: null, label: "slack-dm", host: "hooks.slack.com", preset: "slack", template: null, gone_reason: null }],
      own_most: 3,
    });
    assert.equal(own?.scope, "person");
    assert.deepEqual(own?.own, { label: "slack-dm", host: "hooks.slack.com", preset: "slack", template: null, gone_reason: null });
    assert.equal(own?.events.waiting, true);
    assert.equal(own?.events.turn_ended, false);
    assert.equal(ownMostFrom({ own_most: 3 }), 3);
    assert.equal(ownMostFrom({ webhooks: [] }), null);
    assert.equal(knowsOwnWebhooks({ notification_own_webhooks: true }), true);
    assert.equal(knowsOwnWebhooks({ notification_webhooks: true }), false);
  });

  it("groups deliveries by the channel each went to, the channel last told first", () => {
    const d = (id: string, instance: string): Delivery => ({ id, event: "waiting", instance, state: "delivered", attempts: 1, reason: null, session_id: null, team: null, trigger: null, at: "" });
    const grouped = deliveriesByChannel([d("3", "slack-dm.0a1b2c3d"), d("2", "app"), d("1", "slack-dm.0a1b2c3d")]);
    assert.deepEqual(
      grouped.map((g) => [channelWords(g.instance), g.deliveries.map((x) => x.id)]),
      [
        ["slack-dm", ["3", "1"]],
        ["In the app", ["2"]],
      ],
    );
  });
});
