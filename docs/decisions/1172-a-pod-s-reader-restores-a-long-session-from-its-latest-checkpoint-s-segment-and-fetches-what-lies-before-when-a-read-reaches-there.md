---
number: 1172
title: A pod's reader restores a long session from its latest checkpoint's segment on and fetches what lies before when a read reaches there; nothing is answered as if the log began at seq 1 when it did not
date: 2026-12-04
status: accepted
issue: 1194
paths:
  - apps/troupe_worker/lib/troupe/worker/session/reader.ex
  - apps/troupe_worker/lib/troupe/worker/session/restore.ex
  - apps/troupe_core/lib/troupe/session/log/source.ex
  - apps/troupe_core/lib/troupe.ex
  - apps/troupe_core/lib/troupe/sessions/index.ex
  - apps/troupe_gateway/lib/troupe/gateway/dispatch.ex
  - apps/troupe_plane/lib/troupe/plane/harness.ex
symbols:
  - Troupe.Session.Log.Source
  - Troupe.Worker.Session.Restore.extend/3
  - Troupe.first_held/1
  - Troupe.last_of/2
gist: "session.read carries the row's checkpoint_seq; the reader restores the live segments from the one holding it on (log begins at that segment's first_seq), none or one storage lacks = all, never over a log on disk; Log.Source (history_source, the reader on a pod): every off-disk read reaches back first, extend = earlier segments prepended under with_log while the log is the reader's; from_seq 0 = from first_seq with first_seq in the answer; other cursors and session.events fetch back as far as needed, else unavailable; checkpoint/mounts searched to first_seq first; row, scratch, invitations reach seq 1"
---

Issue #1194. The plane kept a pod session's latest `checkpoint_seq` (1094), but the pod's
reader still restored every segment, and its log served every read on the pod assuming it
began at seq 1. Narrows 732: a reader's log may begin later and grows backwards.

**Restore.** `session.read` carries the row's `checkpoint_seq`. The reader restores the live
segments from the one holding it on; its log begins at that segment's first event. A row
with none, a seq no live segment holds, or a log already on the pod's disk restores all.

**Extending.** Every read of a log with nothing running (`Troupe.replay_from/2`,
`Troupe.events_between/3`) asks the core's history source (`:history_source`, the reader on
a pod, none on a laptop) for the events from the seq it needs. Before the first held, the
reader reads the segments back to the one holding it and writes them in front of the log at
once, under the restore's lock, only while the log is still the size it wrote and no
activation has registered, and keeps them. An activation restores every segment, as before.

**The reads, classed.**
- Served from what is held: `subscribe {from: "checkpoint"}` (the checkpoint is in the first
  segment held), the head, a page of `session.events` at or after the first held, and the
  existence check before a subscribe or a page, which reads no row.
- Searched back to the first held before reaching below it: the latest checkpoint, and the
  mount table a file read is confined by (the latest `mounts_resolved`).
- `from_seq: 0`: replayed from the first held, the answer saying `first_seq`; a client
  pages back with `session.events`. Any other cursor below it, and any page before it,
  fetches back as far as it needs; one that cannot is `unavailable`, never part.
- The client's transcript fold: from the checkpoint's facts and the events after `through`,
  equal to the fold of everything (1094's contract, its approvals, counts and calls).
- Reaching seq 1 first: the session's row (`session.get`, `session.list`), whose workspace,
  branch, parent, tokens, cost and status are folded by rules the checkpoint does not keep
  (a stopped call's usage, the root's open calls at a restart, a branch's parent); scratch
  documents, whose paths, sizes and hashes the facts leave out; invitations, never in them.

## Not chosen

- Restoring from the checkpoint event itself, mid-segment: a read back would split a segment.
- Seeding the row from the checkpoint: two folds of one row disagreeing in what they count.
- Serving `from_seq: 0` whole: every old client would fetch every segment.

## If undone

Every glance at a long dormant pod session downloads and decrypts its whole history again.
