---
number: 1160
title: A write to a session file carries the hash it read, and a stale one is refused with the file as it is now; the agent's file tools follow the same rule
date: 2026-12-04
status: accepted
issue: 1349
paths:
  - apps/troupe_core/lib/troupe/paths.ex
  - apps/troupe_core/lib/troupe/session/writers.ex
  - apps/troupe_core/lib/troupe/tools/stale.ex
  - apps/troupe_gateway/lib/troupe/gateway/dispatch.ex
  - apps/troupe_worker/lib/troupe/worker/session/restore.ex
  - clients/tui/lib/troupe/remote/worker.ex
  - clients/gui/packages/client/src/session.ts
  - charts/troupe/crds/workerprofile.yaml
gist: "fs.upload expected_hash (sha256:<hex>) -> conflict {reason, path, hash, size, content<=1 MiB text}, nothing written; idempotency_key per session, 1 h, in memory, same upload answers the first; capability fs_upload_expected_hash; one locked compare-and-write (Paths.write_if) for uploads, agent tools and agents.put; write_file/edit_file refuse a file changed since the agent read or wrote it, content shown counts as read; refuse_stale_writes / spec.refuseStaleWrites false turns the agent side off"
---

A person's save could land over what the agent wrote a second earlier, and the reverse.

- **The upload.** `fs.upload` takes `expected_hash`, the `sha256:<hex>` of the file as the
  client read it. A file that holds anything else, or is gone, is not written: the answer is
  `conflict` with `reason`, `path`, `hash` and `size` of what is there now, and its `content`
  where that is text of at most 1 MiB, so the writer can merge and send again in one round
  trip. Without `expected_hash` an upload writes as before. The answer now carries `hash`.
- **One step.** `Troupe.Paths.write_if/4` reads, compares and writes under the path's
  lock; uploads, the agent's tools and `agents.put` (852) all write through it, so no write
  lands between another's compare and its write. A daemon and a pod run the same code.
- **Retries.** `idempotency_key` sent again with the same path, hash and bytes answers
  what the first answered and writes nothing; with another upload it is `invalid_params`.
  Kept per session for an hour, in memory, never on disk: a restart forgets them.
- **The agent.** `read_file` and each successful write record the hash the agent saw, per
  agent and file. `write_file` and `edit_file` refuse a file that changed since, with the
  same facts as text; content shown whole counts as read, so the model writes from it. A
  file the agent never read is written as before. `refuse_stale_writes: false`, on a pod
  the worker profile's `refuseStaleWrites: false` sent at every activation, turns it off.
- **Clients.** The TUI and `@troupe/client` send the hash of what they last read or wrote
  of the path, only to a server naming `fs_upload_expected_hash`, and say a refusal in
  words. Nothing merges: an editor (the next slice) does.

Not chosen: locks a writer holds while it edits (a client that goes away holds the file,
and an agent cannot be asked to let go); refusing writes while an agent is running (a
person's save is refused for minutes, and the agent's own writes are not protected);
last-writer-wins, which is what this replaces; merging on the server (a text merge is wrong
for most files, and the writer has both texts); keeping keys on disk (a retry comes within
seconds, and a key outliving a restart answers for a file that may have changed since).

Undone, a person's upload and the agent's write overwrite each other without a word, and a
retried upload is written twice.
