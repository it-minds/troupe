// A session its pods could not wake (troupe #1459): the line both web apps say it in, read
// from the row's `activation_error`, and the time until the next try as `ago` says the past.

import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { activationErrorOf, inWords, notWokenFor, notWokenWords } from "../src/index.js";

const now = Date.parse("2026-12-07T12:00:00Z");
const error = {
  class: "object_missing",
  message: "its workspace archive is missing from storage",
  attempts: 2,
  last_at: "2026-12-07T11:59:30Z",
  next_at: "2026-12-07T12:00:30Z",
};

describe("a session that could not be woken", () => {
  it("is read from its row, and a row without it is none", () => {
    assert.deepEqual(activationErrorOf({ activation_error: error }), error);
    assert.equal(activationErrorOf({ activation_error: null }), null);
    assert.equal(activationErrorOf({}), null);
    assert.deepEqual(notWokenFor({ state: "pending", raw: { activation_error: error } }), { error, parked: false });
    assert.deepEqual(notWokenFor({ state: "read_only", raw: { activation_error: error } }), { error, parked: true });
  });

  it("says what failed, how many times and when it is tried next", () => {
    assert.equal(notWokenWords({ error, parked: false }, now), "Could not wake: its workspace archive is missing from storage. Tried 2 times, next in 30 s.");
    assert.equal(
      notWokenWords({ error: { ...error, attempts: 1, next_at: null }, parked: false }, now),
      "Could not wake: its workspace archive is missing from storage. Tried 1 time, next now.",
    );
  });

  it("says a parked one is read-only, without a next try", () => {
    assert.equal(
      notWokenWords({ error: { ...error, attempts: 3 }, parked: true }, now),
      "Could not wake: its workspace archive is missing from storage. Tried 3 times, and it is read-only now.",
    );
  });
});

describe("inWords", () => {
  it("says the time until a moment as ago says the time since one", () => {
    assert.equal(inWords(now + 12_000, now), "in 12 s");
    assert.equal(inWords(now + 125_000, now), "in 3 min");
    assert.equal(inWords(now + 2 * 3_600_000, now), "in 2 h");
    assert.equal(inWords(now + 3 * 86_400_000, now), "in 3 days");
    assert.equal(inWords(now - 1_000, now), "now");
    assert.equal(inWords("not a time", now), "—");
  });
});
