// A person's connections: listed one row per server, removed, and named on
// a trigger of theirs, which is their yes. A plane from before them says nothing of them.

import assert from "node:assert/strict";
import { describe, it } from "node:test";
import {
  blankOwnTrigger,
  connectionRows,
  connectionState,
  connectionUse,
  connectionsYes,
  knowsConnections,
  needsYes,
  ownTriggerFields,
  ownTriggerPut,
  removeConnectionConfirm,
  triggerConnectionsLine,
} from "../src/index.js";
import type { OwnTrigger } from "../src/index.js";

describe("a person's connections, in words", () => {
  const listed = [
    { profile: "dev", server: "mail", slot: "mail", connected: true, updated_at: "2027-01-01T10:00:00Z", host: "mail.example.com", triggers: [{ team: "core", name: "triage" }] },
    { profile: "web", server: "mail", slot: "mail", connected: true, updated_at: "2027-01-01T10:00:00Z", host: "mail.example.com", triggers: [{ team: "core", name: "triage" }] },
    { profile: "dev", server: "chat", slot: "chat", connected: false },
  ];

  it("has one row a server, with the profiles that ask for it", () => {
    const rows = connectionRows(listed);
    assert.deepEqual(rows.map((r) => [r.server, r.profiles]), [
      ["chat", ["dev"]],
      ["mail", ["dev", "web"]],
    ]);
    assert.equal(connectionState(rows[0]!), "Not connected");
    assert.equal(connectionState(rows[1]!), "Connected since 1 Jan 2027");
    assert.equal(connectionUse(rows[1]!), "Used by core/triage");
    assert.ok(removeConnectionConfirm(rows[1]!).includes("core/triage"));
  });

  it("says what a yes on a trigger is", () => {
    assert.equal(connectionsYes([{ server: "mail", host: "mail.example.com" }]), "Runs of this trigger will act as you at Mail (mail.example.com), with nobody watching. Only you can open them.");
    const named = [{ server: "mail", host: null, approved: false }];
    assert.equal(needsYes(named), true);
    assert.equal(triggerConnectionsLine(named), "Its runs act as you at Mail (needs your yes).");
    assert.equal(triggerConnectionsLine([]), null);
    assert.equal(knowsConnections({ connections: true }), true);
    assert.equal(knowsConnections({}), false);
  });

  it("sends the connections when the ticks changed or one still wants the yes", () => {
    const fields = { ...blankOwnTrigger("dev", "core"), name: "triage", prompt: "Sort the mail." };
    assert.equal(ownTriggerPut(fields).connections, undefined);
    assert.deepEqual(ownTriggerPut({ ...fields, connections: ["mail"] }).connections, ["mail"]);

    const row = { team: "core", name: "triage", profile: "dev", cron: "0 7 * * 1-5", prompt: "Sort the mail.", budget_micros: 1_000_000, connections: [{ server: "mail", host: null, approved: true }] } as unknown as OwnTrigger;
    assert.equal(ownTriggerPut(ownTriggerFields(row), row).connections, undefined);
    const unapproved = { ...row, connections: [{ server: "mail", host: null, approved: false }] };
    assert.deepEqual(ownTriggerPut(ownTriggerFields(unapproved), unapproved).connections, ["mail"]);
    assert.deepEqual(ownTriggerPut({ ...ownTriggerFields(row), connections: [] }, row).connections, []);
  });
});
