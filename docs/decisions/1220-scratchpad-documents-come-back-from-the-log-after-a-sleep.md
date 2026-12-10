---
number: 1220
title: "A scratchpad document a sleep, a move or a read from storage took is written again from the log's own calls when the pad is listed, each version held to its logged hash; one that cannot be is listed as `lost` and refused as lost"
date: 2026-12-10
status: accepted
issue: 1543
supersedes: [870]
paths:
  - apps/troupe_core/lib/troupe/scratch.ex
  - apps/troupe_gateway/lib/troupe/gateway/dispatch.ex
symbols:
  - Troupe.Scratch.list/1
  - Troupe.Scratch.readable/2
gist: "list/1 rewrites missing scratch files from show/patch calls in the log, hash-checked; else lost: true; fs.read of scratch:/ needs no working tree"
---

Supersedes only the last bullet of Decision 870, that a session restored on another
device or pod "reads a document only where it was written". On a pod that was every wake:
dormancy erases the directory beside the log, the scratchpad with it, and a wake brings
back the log and the workspace, so a listed document no longer opened and `patch` failed
on it.

**What there is.** Listing a session's documents (`Troupe.Scratch.list/1`, so `show`,
`patch`, `read_file`, `scratch.list` and a client's `fs.read` of `scratch:/<name>`) writes
each listed document whose file is missing, or not its last version's size, from the
log: a `show` call's content, then each `patch` call's change by the rule `patch` writes
by, the call found by the agent and the id its `scratch_updated` names. Every version must
hash as its `scratch_updated` says, or the document is lost until a `show` writes it whole
again. A lost one is listed with `lost: true`; `read_file` and `patch` refuse it saying it
was lost while the session slept and to show it again; `fs.read` answers `not_found` with
that reason. A document that is fine gains no field. `fs.read` of `scratch:/` resolves
against the scratchpad alone, so a read from storage, which restores no working tree,
reads one too.

**Not chosen: archiving the scratch directory with the workspace.** It would cover a wake
on the same pod or another, but not a read from storage, which restores the log and no
archive; it would add a second object per sleep, encrypted and cached, with its own
failure handling; and every session already dormant on a pod with a document would stay
broken, since nothing archived its files. The log has the words already, every call kept
whole: a compaction puts a pointer in the conversation, never in the log, so it does not
stand in the way. The log is the one source a wake, a move, a read and a fork all have.

**The cost.** A listing replays the log, as it did, and now stats each document's file;
a rebuild applies every `show` and `patch` once. A private session's sealed log holds no
call's words, so its documents restored elsewhere are lost, said as such.

**What breaks if undone.** A wake leaves listed documents that do not open, and the agent
reads a failed `patch` as a wrong name and writes the document again from memory.
