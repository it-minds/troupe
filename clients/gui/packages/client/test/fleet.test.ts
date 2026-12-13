// The merge. One list from several sources, with the properties that matter when one
// of them is a plane on the other side of a network and the others are not.

import assert from "node:assert/strict";
import { describe, it } from "node:test";
import {
  awaitingYou,
  claimable,
  describeUnseen,
  filterRows,
  FleetStore,
  hasUnseen,
  invitationsFrom,
  invitationWords,
  onThisComputer,
  rowFromDaemon,
  rowFromInvite,
  rowFromPlane,
  syncState,
  syncWords,
  unseenSummary,
} from "../src/index.js";
import type { FleetRow, FleetSource, Invitation, SessionKind, SessionRow } from "../src/index.js";

function planeRow(id: string, over: Partial<SessionRow> = {}): SessionRow {
  return {
    id,
    owner: "alice",
    profile: "dev",
    visibility: "team",
    state: "active",
    epoch: 1,
    title: null,
    last_active_at: "2026-09-13T10:00:00Z",
    last_seq: 3,
    head_hash: null,
    object_bytes: null,
    workspace_bytes: null,
    pinned: false,
    status: "idle",
    done_reason: null,
    pending_approvals: 0,
    cost_micros: 0,
    origin: { kind: "user" },
    terms: null,
    reviewed_by: null,
    reviewed_at: null,
    your_role: "owner",
    ...over,
  };
}

class StubSource implements FleetSource {
  rows: FleetRow[] = [];
  fail: string | null = null;
  calls = 0;
  constructor(
    readonly id: string,
    readonly kind: SessionKind,
  ) {}
  async list(): Promise<FleetRow[]> {
    this.calls += 1;
    if (this.fail) throw new Error(this.fail);
    return this.rows;
  }
}

const row = (id: string, kind: SessionKind, over: Partial<FleetRow> = {}): FleetRow => ({
  ...rowFromPlane(planeRow(id)),
  kind,
  source: kind,
  ...over,
});

describe("the fleet store", () => {
  it("puts every source in one list, pinned first and newest next", async () => {
    const team = new StubSource("plane", "team");
    const local = new StubSource("daemon", "local");
    team.rows = [row("a", "team", { lastActiveAt: "2026-09-13T09:00:00Z" })];
    local.rows = [
      row("b", "local", { lastActiveAt: "2026-09-13T11:00:00Z" }),
      row("c", "local", { lastActiveAt: "2026-09-13T08:00:00Z", pinned: true }),
    ];

    const store = new FleetStore([team, local]);
    await store.refresh();
    assert.deepEqual(
      store.current.rows.map((r) => r.id),
      ["c", "b", "a"],
    );
    assert.deepEqual(
      store.current.rows.map((r) => r.kind),
      ["local", "local", "team"],
    );
  });

  it("keeps a failing source's last rows and records why", async () => {
    const team = new StubSource("plane", "team");
    const local = new StubSource("daemon", "local");
    team.rows = [row("a", "team")];
    local.rows = [row("b", "local")];

    const store = new FleetStore([team, local]);
    await store.refresh();
    assert.equal(store.current.rows.length, 2);

    // A plane that has gone away must not take the local sessions off the screen.
    team.fail = "the plane is unreachable";
    await store.refresh();
    assert.equal(store.current.rows.length, 2);
    assert.match(store.current.sources["plane"]!.error!, /unreachable/);
    assert.equal(store.current.sources["daemon"]!.error, null);
  });

  it("joins a private session's two rows, with the daemon's copy winning", async () => {
    // Stage 3's shape, proven now so the store does not have to change for it: the
    // plane lists a private session it cannot read, and the daemon has the real one.
    const plane = new StubSource("plane", "team");
    const daemon = new StubSource("daemon", "private");
    plane.rows = [row("p", "private", { source: "plane", title: null, status: null, sync: null })];
    daemon.rows = [row("p", "private", { source: "daemon", title: "a private thing", status: "thinking", sync: "behind" })];

    const store = new FleetStore([plane, daemon]);
    await store.refresh();
    assert.equal(store.current.rows.length, 1);
    const merged = store.current.rows[0]!;
    assert.equal(merged.title, "a private thing");
    assert.equal(merged.status, "thinking");
    assert.equal(merged.sync, "behind");
  });

  it("applies live news onto a row without a round trip", async () => {
    const team = new StubSource("plane", "team");
    team.rows = [row("a", "team", { status: "idle", pendingApprovals: 0 })];
    const store = new FleetStore([team]);
    await store.refresh();

    // What a worker's summary subscription says about a session that is open.
    store.patch("a", { status: "waiting", pendingApprovals: 1 });
    assert.equal(store.current.rows[0]!.status, "waiting");
    assert.equal(team.calls, 1, "a patch went back to the server");
  });

  it("keeps a list a watched source pushed while an ask of it was still out", async () => {
    // A source that is told what changes and also asked: the ask's answer is held until
    // the test lets it go, as a plane's answer is held by the road it travels.
    const got: { answer?: (rows: FleetRow[]) => void; push?: (rows: FleetRow[]) => void } = {};
    const remote: FleetSource = {
      id: "remote",
      kind: "remote",
      list: () => new Promise<FleetRow[]>((resolve) => (got.answer = resolve)),
      watch: (push, live) => {
        got.push = push;
        live(true);
        return () => undefined;
      },
    };
    const store = new FleetStore([remote]);
    const stop = store.poll(60_000);
    const asked = store.refresh();
    assert.ok(got.push && got.answer, "the source is watched and asked");
    got.push([row("s-laptop", "remote", { state: "offline" })]);
    assert.equal(store.current.rows[0]!.state, "offline", "the push is on the list at once");

    got.answer([row("s-laptop", "remote", { state: "active" })]);
    await asked;
    assert.equal(store.current.rows[0]!.state, "offline", "the older answer did not put the laptop back online");
    assert.equal(store.current.sources["remote"]?.error, null, "the ask still counted as hearing from the source");

    // An answer with no push in the meantime is the list, as it always was.
    const again = store.refresh();
    got.answer([row("s-laptop", "remote", { state: "active" })]);
    await again;
    assert.equal(store.current.rows[0]!.state, "active");
    stop();
  });

  it("asks a source added later alone, and one that replaces another under its name", async () => {
    const team = new StubSource("plane", "team");
    team.rows = [row("a", "team")];
    const store = new FleetStore([team]);
    await store.refresh();
    assert.equal(team.calls, 1);

    const local = new StubSource("daemon", "local");
    local.rows = [row("b", "local")];
    store.addSource(local);
    await store.refreshUnheard();
    assert.equal(local.calls, 1, "the new source was asked");
    assert.equal(team.calls, 1, "the one heard from already was not");
    assert.deepEqual(store.current.rows.map((r) => r.id).sort(), ["a", "b"]);

    // The same plane, signed in to as somebody else: a source of its own, not yet heard.
    const other = new StubSource("plane", "team");
    other.rows = [row("c", "team")];
    store.addSource(other);
    await store.refreshUnheard();
    assert.equal(other.calls, 1);
    assert.equal(local.calls, 1);
    assert.deepEqual(store.current.rows.map((r) => r.id).sort(), ["b", "c"]);
  });

  it("filters and counts approvals", () => {
    const rows = [
      row("a", "team", { status: "waiting", pendingApprovals: 2, costMicros: 100 }),
      row("b", "local", { status: "idle", pendingApprovals: 0, costMicros: 50, profile: "ux" }),
      row("c", "team", { status: "idle", pendingApprovals: 1, costMicros: null, title: "nightly build" }),
    ];

    assert.deepEqual(filterRows(rows, { kind: "team" }).map((r) => r.id), ["a", "c"]);
    assert.deepEqual(filterRows(rows, { profile: "ux" }).map((r) => r.id), ["b"]);
    assert.deepEqual(filterRows(rows, { needsApproval: true }).map((r) => r.id), ["a", "c"]);
    assert.deepEqual(filterRows(rows, { query: "NIGHTLY" }).map((r) => r.id), ["c"]);
  });

  // The inbox is every session waiting on its person, whichever way it asked.
  it("puts a session waiting on a question in the inbox beside one waiting on an approval", () => {
    const rows = [
      row("a", "team", { status: "waiting", pendingApprovals: 1 }),
      row("b", "local", { status: "waiting", pendingQuestions: 1 }),
      row("c", "local", { status: "idle" }),
      row("d", "team", { status: "waiting", pendingApprovals: 1, pendingQuestions: 2 }),
    ];

    assert.deepEqual(awaitingYou(rows).map((r) => r.id), ["a", "b", "d"]);
    assert.deepEqual(filterRows(rows, { needsApproval: true }).map((r) => r.id), ["a", "d"]);
  });

  it("reads the plane's row without inventing anything", () => {
    const r = rowFromPlane(planeRow("z", { title: "t", pending_approvals: 3, pending_questions: 2, cost_micros: null, status: null }));
    assert.equal(r.kind, "team");
    assert.equal(r.pendingApprovals, 3);
    assert.equal(r.pendingQuestions, 2);
    // A plane from before the column says nothing, which is none open.
    assert.equal(rowFromPlane(planeRow("y")).pendingQuestions, 0);
    assert.equal(r.costMicros, null, "a cost nobody reported is not zero");
    assert.equal(r.status, null);
    assert.equal(r.sync, null, "a team session has no sync state");
  });

  it("reads a turn the harness stopped off a plane's row, by its reason alone (Decision 750)", () => {
    // A plane holds no content, so there is no `detail`: the reason is all it says.
    assert.deepEqual(rowFromPlane(planeRow("f", { failed_reason: "tool_failures" })).failed, { reason: "tool_failures", detail: null });
    assert.deepEqual(rowFromPlane(planeRow("g", { state: "dormant", failed_reason: "agent_failed" })).failed, { reason: "agent_failed", detail: null });
    assert.equal(rowFromPlane(planeRow("h", { failed_reason: null })).failed, null);
    assert.equal(rowFromPlane(planeRow("i")).failed, null, "a plane from before the column says nothing failed");
  });
});

// A private session as the daemon's `session.list` says it (troupe Decision
// 785), and one waiting to be erased as a plane's row says it (Decision 756).
describe("a private session", () => {
  const daemonRow = (over: Record<string, unknown> = {}) =>
    rowFromDaemon({ id: "p", workspace: "/home/ada/diary", branch: null, profile: null, state: "active", status: "idle", created_at: null, last_active_at: null, ...over });

  it("is private, with how its sealing stands, where the daemon says so", () => {
    const sealed = daemonRow({ kind: "private", sync: "current", device: null });
    assert.equal(sealed.kind, "private");
    assert.equal(sealed.sync, "current");
    assert.equal(claimable(sealed), false);

    for (const sync of ["behind", "paused", "erasure_pending"] as const) {
      assert.equal(daemonRow({ kind: "private", sync }).sync, sync);
    }

    // A daemon from before it says nothing, which is a local session, and a state this
    // client does not know is said as nothing rather than as something it is not.
    assert.equal(daemonRow().kind, "local");
    assert.equal(daemonRow().sync, null);
    assert.equal(daemonRow({ kind: "private", sync: "being-shipped" }).sync, null);
    assert.equal(daemonRow({ kind: "local", sync: "current" }).sync, null, "a local session has no sync");
  });

  it("another device holds is named, and claimable here", () => {
    const held = daemonRow({ kind: "private", sync: "elsewhere", device: "ada-laptop" });
    assert.equal(held.sync, "elsewhere");
    assert.equal(held.device, "ada-laptop");
    assert.equal(claimable(held), true);
    assert.deepEqual(syncWords("elsewhere", "ada-laptop"), {
      label: "On ada-laptop",
      detail: "ada-laptop sealed it last; claim it to seal it from this computer",
    });
    assert.equal(syncWords("elsewhere", null).label, "On another device");
  });

  it("is said in the same words wherever it is listed", () => {
    assert.deepEqual(
      (["current", "behind", "paused", "local_only", "erasure_pending"] as const).map((s) => syncWords(s).label),
      ["Synced", "Syncing", "Not syncing", "Not syncing", "Waiting to be erased"],
    );
    assert.equal(syncWords("local_only").detail, "Under Local only; nothing is sealed until a client not in Local only gives it work");
    assert.equal(claimable(daemonRow({ kind: "private", sync: "local_only" })), false);
    assert.equal(syncState("erasure_pending"), "erasure_pending");
    assert.equal(syncState("local_only"), "local_only");
    assert.equal(syncState(undefined), null);
  });

  it("a plane lists as private, and as waiting to be erased where it is", () => {
    const pending = rowFromPlane(planeRow("p", { kind: "private", state: "erasure_pending", device: "ada-laptop" }));
    assert.equal(pending.kind, "private");
    assert.equal(pending.state, "erasure_pending");
    assert.equal(pending.sync, "erasure_pending");
    assert.equal(claimable(pending), false);
    // The plane cannot say how this computer's copy stands, only that it is private.
    assert.equal(rowFromPlane(planeRow("q", { kind: "private" })).sync, null);
    assert.equal(rowFromPlane(planeRow("t", { kind: "team", state: "erasure_pending" })).sync, null);
  });

  it("waiting to be erased is believed from the plane before the daemon has heard", async () => {
    const plane = new StubSource("plane", "team");
    const daemon = new StubSource("daemon", "local");
    plane.rows = [rowFromPlane(planeRow("p", { kind: "private", state: "erasure_pending" }))];
    daemon.rows = [daemonRow({ kind: "private", sync: "paused" })];
    const store = new FleetStore([plane, daemon]);
    await store.refresh();
    const [merged] = store.current.rows;
    assert.equal(merged!.kind, "private");
    assert.equal(merged!.sync, "erasure_pending");
  });
});

describe("what happened while nobody was reading (issue #119)", () => {
  const daemonRow = (unseen?: Record<string, unknown>) =>
    rowFromDaemon({ id: "s", workspace: "/w", branch: null, profile: null, state: "active", status: "idle", created_at: null, last_active_at: null, pending_questions: 1, ...(unseen ? { unseen } : {}) } as never);

  it("reads a daemon's `unseen`, and a daemon from before it as nothing to say", () => {
    const counted = daemonRow({ turns: 2, approvals: 0, questions: 1, since: "2026-09-27T12:02:00Z" });
    assert.deepEqual(counted.unseen, { turns: 2, approvals: 0, questions: 1, since: "2026-09-27T12:02:00Z" });
    assert.equal(hasUnseen(counted.unseen), true);
    assert.equal(daemonRow().unseen, null);
    assert.equal(hasUnseen(daemonRow().unseen), false);
    assert.equal(hasUnseen(daemonRow({ turns: 0, approvals: 0, questions: 0, since: null }).unseen), false);
    assert.equal(unseenSummary(daemonRow()), null);
  });

  it("says it in a line: waiting while still open, asked once it ended, since when on the local clock", () => {
    const since = new Date(2026, 8, 27, 14, 2);
    const row = { unseen: { turns: 2, approvals: 1, questions: 1, since: since.toISOString() }, pendingApprovals: 0, pendingQuestions: 1 };
    assert.equal(unseenSummary(row, new Date(2026, 8, 27, 15, 0)), "2 turns finished, 1 approval asked, 1 question waiting since 14:02");
    assert.equal(describeUnseen({ turns: 1, approvals: 0, questions: 0 }), "1 turn finished");
    // Not today: the day goes in front of the clock.
    const day = since.toLocaleDateString(undefined, { day: "numeric", month: "short" });
    assert.equal(unseenSummary(row, new Date(2026, 8, 28, 9, 0)), `2 turns finished, 1 approval asked, 1 question waiting since ${day} 14:02`);
  });

  it("reads a turn the root failed off a daemon's row, and says the last turn failed (Decision 727)", () => {
    const failed = rowFromDaemon({
      id: "s",
      workspace: "/w",
      branch: null,
      profile: null,
      state: "dormant",
      status: "idle",
      created_at: null,
      last_active_at: null,
      failed: { reason: "agent_failed", detail: "** (RuntimeError) boom" },
    });
    assert.deepEqual(failed.failed, { reason: "agent_failed", detail: "** (RuntimeError) boom" });
    assert.equal(daemonRow().failed, null, "a daemon from before it says nothing failed");

    const since = new Date(2026, 8, 27, 14, 2);
    const row = { unseen: { turns: 1, approvals: 0, questions: 0, since: since.toISOString() }, pendingApprovals: 0, pendingQuestions: 0, failed: failed.failed };
    assert.equal(unseenSummary(row, new Date(2026, 8, 27, 15, 0)), "1 turn failed since 14:02");
    assert.equal(describeUnseen({ turns: 3, approvals: 0, questions: 0 }, row), "3 turns ended, the last one failed");
  });
});

describe("invitations by name (troupe #765)", () => {
  const invitation = (over: Partial<Invitation> = {}): Invitation => ({
    session_id: "s-pod",
    kind: "team",
    title: "incident review",
    profile: "dev",
    state: "active",
    owner: "ada@example.com",
    owner_name: "Ada",
    role: "observe",
    invited_by: "ada@example.com",
    invited_by_name: "Ada",
    invited_at: "2026-10-25T10:00:00Z",
    ...over,
  });

  it("marks the row the plane lists with who invited the person, and lists a private one of its own", async () => {
    const plane = new StubSource("plane", "team");
    plane.rows = [rowFromPlane(planeRow("s-pod", { your_role: "viewer", cost_micros: 1200 }))];
    const remote = new StubSource("remote", "remote");
    remote.rows = [rowFromInvite(invitation()), rowFromInvite(invitation({ session_id: "s-priv", kind: "private", role: "control", profile: null }))];
    const store = new FleetStore([plane, remote]);
    await store.refresh();

    const pod = store.current.rows.find((r) => r.id === "s-pod")!;
    assert.equal(pod.kind, "team", "the plane's row, not replaced");
    assert.equal(pod.costMicros, 1200, "with what the plane said of it");
    assert.equal(pod.invitation?.invited_by_name, "Ada");

    const priv = store.current.rows.find((r) => r.id === "s-priv")!;
    assert.equal(priv.kind, "invited");
    assert.equal(priv.yourRole, "control");
    assert.equal(onThisComputer(priv.kind), false, "read from the sealed copy, not run here");
    assert.equal(invitationWords(priv.invitation!), "Ada invited you to steer it");
  });

  it("a pod session's invitation alone is a team row the plane opens, as a viewer or a collaborator", () => {
    assert.equal(rowFromInvite(invitation()).kind, "team");
    assert.equal(rowFromInvite(invitation()).yourRole, "viewer");
    assert.equal(rowFromInvite(invitation({ role: "control" })).yourRole, "collaborator");
  });

  it("reads only the well-formed invitations a plane sent", () => {
    assert.deepEqual(invitationsFrom(undefined), []);
    assert.equal(invitationsFrom([invitation(), { session_id: 3 }, null]).length, 1);
  });
});
