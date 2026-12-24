---
number: 1270
title: A rerun's runs form a chain, each started on a copy of the files the last run that published left, with the head on the plane's row and kept from the sweep
date: 2026-12-24
status: accepted
issue: 1623
supersedes: [1110, 1111]
paths:
  - apps/troupe_plane/lib/troupe/plane/triggers/chain.ex
  - apps/troupe_plane/lib/troupe/plane/triggers.ex
  - apps/troupe_plane/lib/troupe/plane/proposals.ex
  - apps/troupe_plane/lib/troupe/plane/sessions/lifespan.ex
  - apps/troupe_plane/lib/troupe/plane/control/connection.ex
  - apps/troupe_protocol/lib/troupe/sessions/fork.ex
  - apps/troupe_worker/lib/troupe/worker/plane/commands.ex
  - apps/troupe_worker/lib/troupe/worker/session/manager.ex
gist: Head = session + archive seq on trigger_proposals, moved when a run that published sleeps; copy to seq 0, no log; the sweep skips heads; never in the resource
---

Issue #1623. Supersedes in part 1111, whose yes made runs that start empty, and 1110, whose
sweep kept a session only for its own state.

**Two kinds.** A trigger is a prompt on a schedule or a rerun of a session. Lists, the card and
the run's record say which.

**The chain.** The first run starts on the files the session had when the card was made. Each
later run starts on those of the last run that published, as they were when it went to sleep.
A run that published nothing moves nothing. No conversation is carried and the source is not
changed.

**The head** is a session id and an archive seq on the `trigger_proposals` row. The plane moves
it at the pod's `session.dormant`, which names the archive. It is run state: it is in no
revision and no `Trigger` resource. On a plane whose repository holds the triggers, the row
waits under the team and the trigger's name until a commit makes the trigger.

**The copy** is the fork's, by the pod, from the source's key to the run's, sent as the fork's
instruction with `reason: rerun`. No client may give that reason. It is written at seq 0,
since a wake takes the highest archive and a run's log starts at 1. No log is copied.

**The sweep** leaves a head alone, whatever its lifespan, until the head moves or the trigger
goes. A head somebody erased fails the next run with a sentence.

**The yes covers the files.** A run's session is its principal's, which a team administrator can
open, so the card says who can read the copy.

## Not chosen

- An archive in a prefix of the trigger's own: a key for what is no session, a second erasure
  path, and a second copy of every version.
- Pinning the head, or changing its lifespan: both are its owner's settings.
- The head on the trigger's document: every run would be a revision, and a commit could move it.
- Moving the head at the publish: there may be no archive of the files yet.
- Starting empty where the head is gone: the report would lose its history unannounced.

## If undone

A weekly report has no last week. A copy under the source's seq brings old files back at each
wake. A head the sweep takes stops the rerun a day after its review.
