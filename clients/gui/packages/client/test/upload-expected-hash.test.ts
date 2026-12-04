// `fs.upload` carries the hash of what the view last read or wrote of the file (troupe #1349):
// one over somebody else's change since is refused with `conflict` and what the file holds
// now, and a server that does not name the capability is sent no hash.

import assert from "node:assert/strict";
import { afterEach, describe, it } from "node:test";
import { DaemonClient, uploadConflict } from "../src/index.js";
import { FakeDaemon } from "./support/daemon.js";
import { agentHash } from "./support/agents.js";

describe("an upload carries the hash it read (troupe #1349)", () => {
  let daemon: FakeDaemon;
  let client: DaemonClient;

  const start = async (capabilities?: Record<string, unknown>): Promise<void> => {
    daemon = new FakeDaemon({ osUser: "ada", ...(capabilities ? { capabilities } : {}) });
    await daemon.start();
    client = new DaemonClient({ transport: "ws", port: daemon.port, token: daemon.token });
  };

  afterEach(async () => {
    client.disconnect();
    await daemon.stop();
  });

  const uploads = (): Array<Record<string, unknown>> => daemon.calls.filter((c) => c.method === "fs.upload").map((c) => c.params);

  it("sends what fs.read answered, and a refusal says what the file holds now", async () => {
    await start();
    const session = daemon.seed("/home/ada/repo");
    daemon.files.set("notes.md", "as read\n");
    const view = await client.open(session.id, {}, () => undefined);

    const read = await view.fsRead("notes.md");
    daemon.files.set("notes.md", "the agent's\n");

    const refused = await view.fsUpload("session:/notes.md", "mine\n").then(
      () => assert.fail("the upload went over the agent's change"),
      (e: unknown) => uploadConflict(e),
    );
    assert.equal(uploads().at(-1)?.["expected_hash"], read.hash);
    assert.deepEqual(refused, {
      reason: "notes.md changed since it was read; nothing was written",
      path: "notes.md",
      hash: agentHash("the agent's\n"),
      size: 12,
      content: "the agent's\n",
    });
    assert.equal(daemon.files.get("notes.md"), "the agent's\n");

    // Read again, it goes, and the next carries the hash of what was written.
    await view.fsRead("notes.md");
    const written = await view.fsUpload("session:/notes.md", "both\n");
    assert.equal(written.hash, agentHash("both\n"));
    await view.fsUpload("session:/notes.md", "both, again\n");
    assert.equal(uploads().at(-1)?.["expected_hash"], agentHash("both\n"));
  });

  it("sends a new file no hash, nor any file to a server that does not name the capability", async () => {
    await start({ blobs: true, tools: true });
    const session = daemon.seed("/home/ada/repo");
    daemon.files.set("notes.md", "as read\n");
    const view = await client.open(session.id, {}, () => undefined);

    await view.fsUpload("session:/new.md", "new\n");
    await view.fsRead("notes.md");
    await view.fsUpload("session:/notes.md", "mine\n");

    assert.deepEqual(uploads().map((p) => "expected_hash" in p), [false, false]);
    assert.equal(daemon.files.get("notes.md"), "mine\n");
  });
});

describe("uploadConflict", () => {
  it("is null for any other refusal", () => {
    assert.equal(uploadConflict(new Error("conflict")), null);
  });
});
