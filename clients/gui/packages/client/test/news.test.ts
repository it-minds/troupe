// Platform news: the messages as the plane answers them, held to the clock here since
// nothing is sent when a time passes; whether a plane keeps news; the methods by name; a
// change, which the watch hands on; and the fake plane keeping messages and dismissals as
// the plane does, for the desktop app's and the console's own tests.

import assert from "node:assert/strict";
import { after, before, describe, it } from "node:test";
import { WebSocket as NodeWebSocket } from "ws";
import { AdminApi, dismissNews, knowsNews, newsFrom, newsState, nextNewsChange, planeKnowsNews, planeNews, showingNews, watchRemote } from "../src/index.js";
import type { NewsListing, NewsNow, NewsRow } from "../src/index.js";
import { exampleAdmin } from "./support/admin.js";
import { FakeIdp } from "./support/idp.js";
import { FakePlane } from "./support/plane.js";
import { FakeWorker } from "./support/worker.js";

const at = Date.parse("2026-12-02T12:00:00Z");
const answer = {
  news: [
    { id: "n-1", title: "Maintenance on Friday", body: "From **18:00**.", tone: "important", show_from: "2026-12-01T08:00:00Z", retire_at: "2026-12-02T13:00:00Z", by: "Alice Example" },
    { id: "n-2", title: "A new profile", body: "", tone: "info", show_from: "2026-12-02T08:00:00Z", retire_at: null, by: null },
  ],
  next_at: "2026-12-02T12:30:00Z",
};

describe("platform news, as a client reads it", () => {
  it("reads the messages, and nothing into an answer that is not one", () => {
    const now = newsFrom(answer);
    assert.deepEqual(
      now.news.map((n) => [n.id, n.tone, n.by]),
      [
        ["n-1", "important", "Alice Example"],
        ["n-2", "info", null],
      ],
    );
    assert.equal(now.next_at, "2026-12-02T12:30:00Z");
    assert.deepEqual(newsFrom(null), { news: [], next_at: null });
    assert.deepEqual(newsFrom({ news: "all" }), { news: [], next_at: null });
    // A row without an id or a title is left out; a tone it does not know is a card.
    assert.deepEqual(
      newsFrom({ news: [null, { id: "x" }, { title: "No id" }, { id: "n-3", title: "Loud", tone: "urgent" }] }).news.map((n) => [n.id, n.tone, n.body]),
      [["n-3", "info", ""]],
    );
  });

  it("holds a message to its end, and says when to look again", () => {
    const now = newsFrom(answer);
    assert.deepEqual(showingNews(now, at).map((n) => n.id), ["n-1", "n-2"]);
    // The next message begins before the first one ends.
    assert.equal(nextNewsChange(now, at), Date.parse("2026-12-02T12:30:00Z"));
    assert.equal(nextNewsChange({ ...now, next_at: null }, at), Date.parse("2026-12-02T13:00:00Z"));
    const later = Date.parse("2026-12-02T13:00:00Z");
    assert.deepEqual(showingNews(now, later).map((n) => n.id), ["n-2"]);
    assert.equal(nextNewsChange({ ...now, next_at: null }, later), null);
  });

  it("works a message's state out from its two times, as the plane does", () => {
    assert.equal(newsState({ show_from: "2026-12-03T00:00:00Z", retire_at: null }, at), "scheduled");
    assert.equal(newsState({ show_from: "2026-12-01T00:00:00Z", retire_at: null }, at), "showing");
    assert.equal(newsState({ show_from: "2026-12-01T00:00:00Z", retire_at: "2026-12-02T12:00:00Z" }, at), "retired");
  });

  it("is asked only of a plane whose initialize says news, by its names", async () => {
    assert.equal(knowsNews({ news: true }), true);
    assert.equal(knowsNews({ notifications: true }), false);
    assert.equal(knowsNews(null), false);
    assert.equal(await planeKnowsNews({ rpc: async <T,>(): Promise<T> => ({ capabilities: { news: true } }) as T }), true);
    assert.equal(await planeKnowsNews({ rpc: async <T,>(): Promise<T> => ({ capabilities: {} }) as T }), false);

    const asked: unknown[] = [];
    const auth = {
      rpc: async <T,>(method: string, params?: unknown): Promise<T> => {
        asked.push(params === undefined ? [method] : [method, params]);
        return answer as T;
      },
    };
    assert.deepEqual(await planeNews(auth), newsFrom(answer));
    assert.deepEqual(await dismissNews(auth, "n-1"), newsFrom(answer));
    assert.deepEqual(asked, [["me.news"], ["me.news.dismiss", { id: "n-1" }]]);
  });
});

describe("the fake plane keeps news as the plane does", () => {
  let idp: FakeIdp;
  let worker: FakeWorker;
  let plane: FakePlane;
  let older: FakePlane;
  const admin = exampleAdmin();
  const result = <T,>(a: { result: unknown } | { error: unknown }): T => {
    assert.ok("result" in a, JSON.stringify(a));
    return a.result as T;
  };
  const refusal = (a: { result: unknown } | { error: { message: string; data?: unknown } }): { message: string; data?: unknown } => {
    assert.ok("error" in a, JSON.stringify(a));
    return a.error;
  };

  before(async () => {
    idp = await FakeIdp.start();
    worker = await FakeWorker.start();
    plane = await FakePlane.start({ idp, worker, admin });
    older = await FakePlane.start({ idp, worker, beforeNews: true });
  });
  after(async () => {
    await older.stop();
    await plane.stop();
    await worker.stop();
    await idp.stop();
  });

  it("shows a message written by a platform admin to everybody, until each puts it away", async () => {
    const put = result<{ news: NewsRow; created: boolean }>(await admin.call("alice@example.com", "admin.news.put", { attrs: { title: "Maintenance on Friday", body: "From **dusk** on.", tone: "important" } }));
    assert.equal(put.created, true);
    assert.equal(put.news.state, "showing");

    for (const subject of ["bob@example.com", "carol@example.com"]) {
      const now = newsFrom(result(plane.rpcAs(subject, "me.news", {})));
      assert.deepEqual(now.news.map((n) => [n.title, n.tone]), [["Maintenance on Friday", "important"]]);
    }

    const after = newsFrom(result(plane.rpcAs("bob@example.com", "me.news.dismiss", { id: put.news.id })));
    assert.deepEqual(after.news, []);
    assert.equal(newsFrom(result(plane.rpcAs("carol@example.com", "me.news", {}))).news.length, 1);

    const listed = result<NewsListing>(await admin.call("alice@example.com", "admin.news.list", {}));
    assert.equal(listed.news.find((n) => n.id === put.news.id)?.dismissed, 1);
    assert.equal(admin.audit.at(-1)?.action, "news.put");
    assert.ok(!JSON.stringify(admin.audit.at(-1)).includes("dusk"));
  });

  it("keeps a scheduled message from everybody, saying when it begins, and retires one now", async () => {
    const soon = new Date(Date.now() + 3_600_000).toISOString();
    const put = result<{ news: NewsRow }>(await admin.call("alice@example.com", "admin.news.put", { attrs: { title: "Later", show_from: soon } }));
    assert.equal(put.news.state, "scheduled");
    const now = newsFrom(result(plane.rpcAs("dana@example.com", "me.news", {})));
    assert.ok(!now.news.some((n) => n.title === "Later"));
    assert.equal(now.next_at, soon);
    assert.equal(refusal(plane.rpcAs("dana@example.com", "me.news.dismiss", { id: put.news.id })).message, "not_found");

    const retired = result<{ news: NewsRow }>(await admin.call("alice@example.com", "admin.news.retire", { id: put.news.id }));
    assert.equal(retired.news.state, "retired");
    assert.equal(newsFrom(result(plane.rpcAs("dana@example.com", "me.news", {}))).next_at, null);
  });

  it("refuses what the plane refuses, and anybody who is not a platform admin", async () => {
    assert.deepEqual(refusal(await admin.call("alice@example.com", "admin.news.put", { attrs: { body: "No title." } })).data, { field: "title", reason: "is needed for a new message" });
    assert.deepEqual(refusal(await admin.call("alice@example.com", "admin.news.put", { attrs: { title: "Loud", tone: "urgent" } })).data, { field: "tone", reason: "is one of info, important" });
    assert.equal(refusal(await admin.call("alice@example.com", "admin.news.put", { id: "nobody's", attrs: { title: "x" } })).message, "not_found");
    for (const method of ["admin.news.list", "admin.news.put", "admin.news.retire"]) {
      assert.equal(refusal(await admin.call("bob@example.com", method, { id: "x", attrs: { title: "Mine" } })).message, "forbidden");
    }
  });

  it("tells every open watch of a message, and a person's own of their dismissal", async () => {
    const told: Record<string, NewsNow[]> = { bob: [], carol: [] };
    const watching = (subject: string, into: NewsNow[]) =>
      watchRemote({
        planeUrl: plane.baseUrl,
        token: async () => plane.tokenFor(subject),
        onSessions: () => undefined,
        onNews: (news) => into.push(newsFrom(news)),
        WebSocketImpl: NodeWebSocket as unknown as typeof WebSocket,
      });
    const watches = [watching("bob@example.com", told["bob"]!), watching("carol@example.com", told["carol"]!)];
    const until = async (done: () => boolean): Promise<void> => {
      for (let i = 0; i < 200 && !done(); i += 1) await new Promise((r) => setTimeout(r, 10));
      assert.ok(done());
    };
    try {
      await until(() => plane.watches.size === 2);
      const api = new AdminApi(async <T,>(method: string, params: unknown): Promise<T> => result<T>(await admin.call("alice@example.com", method, params as Record<string, unknown>)));
      const put = await api.putNews({ title: "Told at once" });
      await until(() => told["bob"]!.length === 1 && told["carol"]!.length === 1);
      assert.ok(told["carol"]![0]!.news.some((n) => n.id === put.news.id));

      plane.rpcAs("carol@example.com", "me.news.dismiss", { id: put.news.id });
      await until(() => told["carol"]!.length === 2);
      assert.ok(!told["carol"]![1]!.news.some((n) => n.id === put.news.id));
      assert.equal(told["bob"]!.length, 1);

      await api.retireNews(put.news.id);
      await until(() => told["bob"]!.length === 2);
      assert.ok(!told["bob"]![1]!.news.some((n) => n.id === put.news.id));
    } finally {
      for (const w of watches) w.close();
    }
  });

  it("is a plane without news where it is from before it", () => {
    const hello = result<{ capabilities?: Record<string, unknown> }>(older.rpcAs("bob@example.com", "initialize", { protocol_version: "1" }));
    assert.equal(knowsNews(hello.capabilities), false);
    assert.equal(refusal(older.rpcAs("bob@example.com", "me.news", {})).message, "method_not_found");
    assert.equal(knowsNews(result<{ capabilities?: Record<string, unknown> }>(plane.rpcAs("bob@example.com", "initialize", { protocol_version: "1" })).capabilities), true);
  });
});
