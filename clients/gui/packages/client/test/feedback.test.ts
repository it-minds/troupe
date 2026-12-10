// Feedback: what a client sends, a sensitive session's report carrying the id and the words
// alone; the prefilled new-issue link, encoded, and the body left out of it past the limit;
// the first draft an administrator edits; the methods by name; and the fake plane and
// admin keeping a row, scoping it, and telling the person on raised and closed.

import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { AdminApi, ISSUE_LINK_LIMIT, factLines, feedbackFacts, issueDraft, issueLink, knowsFeedback, planeEventFrom, planeEventTitle, planeEventWords, sendFeedback } from "../src/index.js";
import { exampleAdmin } from "./support/admin.js";
import { FakeIdp } from "./support/idp.js";
import { FakePlane } from "./support/plane.js";
import { FakeWorker } from "./support/worker.js";

const facts = { client: "desktop", client_version: "0.62.0", plane_version: "0.62.0-beta", profile: "dev", model: "claude-sonnet" };

function asking(answer: unknown = { feedback: { id: "f-1", kind: "general", state: "new" } }) {
  const asked: Array<[string, unknown]> = [];
  return {
    asked,
    auth: {
      rpc<T>(method: string, params?: unknown): Promise<T> {
        asked.push([method, params]);
        return Promise.resolve(answer as T);
      },
    },
  };
}

describe("sending feedback", () => {
  it("sends the words, the facts and the turn of a session report", async () => {
    const { auth, asked } = asking();
    const sent = await sendFeedback(auth, { kind: "session", text: "  It ran the tests twice.  ", facts: { ...facts, model: " " }, session_id: "s-1", seq: 42 });
    assert.deepEqual(sent, { id: "f-1", kind: "general", state: "new" });
    assert.deepEqual(asked, [
      [
        "me.feedback.send",
        { kind: "session", text: "It ran the tests twice.", facts: { client: "desktop", client_version: "0.62.0", plane_version: "0.62.0-beta", profile: "dev" }, session_id: "s-1", seq: 42 },
      ],
    ]);
  });

  it("sends a sensitive session's id and the words, and neither its facts nor its turn", async () => {
    const { auth, asked } = asking();
    await sendFeedback(auth, { kind: "session", text: "It read a secret.", facts, session_id: "s-1", seq: 42 }, true);
    assert.deepEqual(asked[0], ["me.feedback.send", { kind: "session", text: "It read a secret.", facts: {}, session_id: "s-1" }]);
    assert.deepEqual(feedbackFacts(facts, true), {});
  });

  it("is offered only where the plane says feedback", () => {
    assert.equal(knowsFeedback({ feedback: true }), true);
    assert.equal(knowsFeedback({ news: true }), false);
    assert.equal(knowsFeedback(null), false);
  });
});

describe("the new-issue link", () => {
  const repository = "https://github.com/example/repo";

  it("carries the title, the body and the labels, each encoded", () => {
    const { url, bodyInLink } = issueLink(`${repository}/`, { title: "Palette & search: 50% slower?", body: "## What happened\n\n> it #broke", labels: ["bug", " gui ", ""] });
    assert.equal(bodyInLink, true);
    assert.equal(url, `${repository}/issues/new?title=Palette%20%26%20search%3A%2050%25%20slower%3F&body=%23%23%20What%20happened%0A%0A%3E%20it%20%23broke&labels=bug%2Cgui`);
    const parsed = new URL(url);
    assert.equal(parsed.searchParams.get("title"), "Palette & search: 50% slower?");
    assert.equal(parsed.searchParams.get("body"), "## What happened\n\n> it #broke");
    assert.equal(parsed.searchParams.get("labels"), "bug,gui");
  });

  it("leaves the body out past the limit, for it to be copied, and the labels out where there are none", () => {
    const body = "x".repeat(ISSUE_LINK_LIMIT);
    const { url, bodyInLink } = issueLink(repository, { title: "Long", body, labels: [] });
    assert.equal(bodyInLink, false);
    assert.equal(url, `${repository}/issues/new?title=Long`);
    assert.ok(url.length <= ISSUE_LINK_LIMIT);
  });

  it("drafts the issue from a row with the headings, the words quoted and the facts, naming nobody", () => {
    const draft = issueDraft({ kind: "session", text: "The palette forgets my search.\nEvery time.", facts, seq: 7 });
    assert.equal(draft.title, "The palette forgets my search.");
    assert.deepEqual(draft.labels, ["bug"]);
    assert.match(draft.body, /^## What happened\n\n> The palette forgets my search\.\n> Every time\.\n\n## What was expected/);
    assert.ok(draft.body.includes("- Client: desktop\n- Client version: 0.62.0\n- Plane version: 0.62.0-beta\n- Profile: dev\n- Model: claude-sonnet\n- Reported at turn 7"));
    assert.deepEqual(issueDraft({ kind: "general", text: "Hi", facts: {}, seq: null }).labels, []);
    assert.deepEqual(factLines({}), []);
  });
});

describe("the methods, and the fake plane and admin", () => {
  it("names the admin methods", async () => {
    const asked: Array<[string, unknown]> = [];
    const admin = new AdminApi((method, params) => {
      asked.push([method, params]);
      return Promise.resolve({} as never);
    });
    await admin.feedback({ state: "new" });
    await admin.feedbackRow("f-1");
    await admin.markFeedback("f-1", "closed");
    await admin.feedbackRaised("f-1", "https://github.com/example/repo/issues/1");
    assert.deepEqual(asked, [
      ["admin.feedback.list", { state: "new" }],
      ["admin.feedback.get", { id: "f-1" }],
      ["admin.feedback.mark", { id: "f-1", state: "closed" }],
      ["admin.feedback.raised", { id: "f-1", issue_url: "https://github.com/example/repo/issues/1" }],
    ]);
  });

  it("keeps a row, scopes it to the team's admin, and tells the person on raised and closed", async () => {
    const idp = await FakeIdp.start();
    const worker = await FakeWorker.start();
    const admin = exampleAdmin();
    const plane = await FakePlane.start({ idp, worker, admin, memberOf: { "carol@example.com": ["core"] } });
    try {
      const told: Array<Record<string, unknown>> = [];
      const tell = admin.feedback.onTold;
      admin.feedback.onTold = (subject, payload) => {
        told.push(payload);
        tell(subject, payload);
      };
      const sent = plane.rpcAs("carol@example.com", "me.feedback.send", { kind: "general", text: "Hello", facts: { client: "web" } });
      assert.ok("result" in sent, JSON.stringify(sent));
      const id = (sent.result as { feedback: { id: string } }).feedback.id;
      assert.equal(admin.feedback.rows.find((r) => r.id === id)?.team, "core");

      // Core's administrator lists it; design's does not find it.
      const listed = (await admin.call("dan@example.com", "admin.feedback.list", {})) as { result: { feedback: Array<{ id: string }> } };
      assert.deepEqual(listed.result.feedback.map((r) => r.id), [id]);
      const other = (await admin.call("bob@example.com", "admin.feedback.get", { id })) as { error?: { message: string } };
      assert.equal(other.error?.message, "not_found");

      await admin.call("dan@example.com", "admin.feedback.mark", { id, state: "read" });
      await admin.call("dan@example.com", "admin.feedback.raised", { id, issue_url: "https://github.com/example/repo/issues/9" });
      await admin.call("dan@example.com", "admin.feedback.mark", { id, state: "closed" });
      assert.deepEqual(
        told.map((t) => [t["event"], t["state"], t["link"]]),
        [
          ["feedback", "raised", "https://github.com/example/repo/issues/9"],
          ["feedback", "closed", null],
        ],
      );
      assert.deepEqual(
        admin.audit.map((a) => a.action).filter((a) => a.startsWith("feedback.")),
        ["feedback.read", "feedback.raised", "feedback.closed"],
      );
      assert.ok(!JSON.stringify(admin.audit).includes("Hello"));
      assert.deepEqual(
        (plane.deliveries.get("carol@example.com") ?? []).map((d) => d["event"]),
        ["feedback", "feedback"],
      );

      // The app reads the event, about no session, and says it as feedback.
      const event = planeEventFrom(told[0]);
      assert.ok(event);
      assert.equal(event.session_id, "");
      assert.equal(planeEventTitle(event), "Your feedback");
      assert.equal(planeEventWords(event), "Raised as an issue");
    } finally {
      await plane.stop();
      await worker.stop();
      await idp.stop();
    }
  });
});
