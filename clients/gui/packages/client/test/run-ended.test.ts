// A run of a trigger that names the person ended, and the trigger asks for them to hear
// (troupe #1312): the plane says so on the person's watch as `trigger.run_ended`, and the
// watch hands it on, once, beside the lists it already keeps.

import assert from "node:assert/strict";
import type { AddressInfo } from "node:net";
import { after, before, describe, it } from "node:test";
import { WebSocketServer, WebSocket as NodeWebSocket } from "ws";
import type { WebSocket as ServerSocket } from "ws";
import { watchRemote } from "../src/index.js";
import type { RunEnded } from "../src/index.js";

const ended: RunEnded = { run_id: "r-1", session_id: "s-run", team: "eng", trigger: "morning-prs", state: "done", ended_at: "2026-11-30T07:01:00Z" };

let wss: WebSocketServer;
let url = "";

/** Answer `initialize`, then say a run ended, and then something that is not one. */
function answerThenTell(ws: ServerSocket): void {
  ws.on("message", (raw) => {
    const msg = JSON.parse(String(raw)) as { id?: number; method?: string };
    if (msg.method !== "initialize") return;
    ws.send(JSON.stringify({ jsonrpc: "2.0", id: msg.id, result: { protocol_version: "1", server_info: { name: "troupe-plane" }, scopes: [], capabilities: { trigger_run_ended: true }, sessions: [] } }));
    ws.send(JSON.stringify({ jsonrpc: "2.0", method: "trigger.run_ended", params: ended }));
    ws.send(JSON.stringify({ jsonrpc: "2.0", method: "trigger.run_ended", params: { state: "done" } }));
  });
}

before(async () => {
  wss = new WebSocketServer({ port: 0, host: "127.0.0.1", path: "/v1/relay/watch" });
  await new Promise<void>((r) => wss.once("listening", () => r()));
  wss.on("connection", answerThenTell);
  url = `http://127.0.0.1:${(wss.address() as AddressInfo).port}`;
});

after(async () => {
  for (const c of wss.clients) c.terminate();
  await new Promise<void>((r) => wss.close(() => r()));
});

describe("a trigger's run that ended", () => {
  it("is handed on by the watch, and one that names no session is not", async () => {
    const told: RunEnded[] = [];
    const watch = watchRemote({ planeUrl: url, token: async () => "t", onSessions: () => undefined, onRunEnded: (e) => told.push(e), WebSocketImpl: NodeWebSocket as unknown as typeof WebSocket });
    try {
      for (let i = 0; i < 100 && told.length === 0; i += 1) await new Promise((r) => setTimeout(r, 10));
      await new Promise((r) => setTimeout(r, 50));
      assert.deepEqual(told, [ended]);
    } finally {
      watch.close();
    }
  });
});
