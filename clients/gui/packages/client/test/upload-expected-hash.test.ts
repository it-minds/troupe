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

    const refused = await view.fsUpload("session:/notes.md", { content: "mine\n" }).then(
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
    const written = await view.fsUpload("session:/notes.md", { content: "both\n" });
    assert.equal(written.hash, agentHash("both\n"));
    await view.fsUpload("session:/notes.md", { content: "both, again\n" });
    assert.equal(uploads().at(-1)?.["expected_hash"], agentHash("both\n"));
  });

  it("writes over the change a person saw and chose to keep theirs over, and not over a later one (troupe #1351)", async () => {
    await start();
    const session = daemon.seed("/home/ada/repo");
    daemon.files.set("notes.md", "as read\n");
    const view = await client.open(session.id, {}, () => undefined);
    await view.fsRead("notes.md");
    daemon.files.set("notes.md", "the agent's\n");
    const seen = await view.fsUpload("notes.md", { content: "mine\n" }).then(
      () => assert.fail("the upload went over the agent's change"),
      (e: unknown) => uploadConflict(e)!,
    );

    // The agent writes again before the person chooses: what they saw is not what is there.
    daemon.files.set("notes.md", "the agent's, again\n");
    const again = await view.fsUpload("notes.md", { content: "mine\n" }, { over: seen.hash }).then(
      () => assert.fail("the upload went over a change the person did not see"),
      (e: unknown) => uploadConflict(e)!,
    );
    assert.equal(uploads().at(-1)?.["expected_hash"], seen.hash);
    assert.equal(again.content, "the agent's, again\n");

    const kept = await view.fsUpload("notes.md", { content: "mine\n" }, { over: again.hash });
    assert.equal(kept.hash, agentHash("mine\n"));
    assert.equal(daemon.files.get("notes.md"), "mine\n");
    // And the next save is held to what was written.
    await view.fsUpload("notes.md", { content: "mine, more\n" });
    assert.equal(uploads().at(-1)?.["expected_hash"], agentHash("mine\n"));
  });

  it("sends a new file no hash, nor any file to a server that does not name the capability", async () => {
    await start({ blobs: true, tools: true });
    const session = daemon.seed("/home/ada/repo");
    daemon.files.set("notes.md", "as read\n");
    const view = await client.open(session.id, {}, () => undefined);

    await view.fsUpload("session:/new.md", { content: "new\n" });
    await view.fsRead("notes.md");
    await view.fsUpload("session:/notes.md", { content: "mine\n" });

    assert.deepEqual(uploads().map((p) => "expected_hash" in p), [false, false]);
    assert.equal(daemon.files.get("notes.md"), "mine\n");
  });

  // troupe #1594: a file that is not text goes as the base64 of its bytes, no `content` beside
  // it, and the hash answered is kept for the next write of the path as a text upload's is.
  it("sends bytes in place of content, and keeps the hash it answered", async () => {
    await start();
    const session = daemon.seed("/home/ada/repo");
    const view = await client.open(session.id, {}, () => undefined);

    const written = await view.fsUpload("session:/logo.png", { bytes: "//4A" });
    assert.equal(uploads().at(-1)?.["bytes"], "//4A");
    assert.equal("content" in uploads().at(-1)!, false);
    assert.equal(written.bytes, 3);

    await view.fsUpload("session:/logo.png", { bytes: "//4B" });
    assert.equal(uploads().at(-1)?.["expected_hash"], written.hash);
  });
});

describe("uploadConflict", () => {
  it("is null for any other refusal", () => {
    assert.equal(uploadConflict(new Error("conflict")), null);
  });
});
