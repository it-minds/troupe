---
number: 1241
title: A private session's sealing follows the person's word on this computer, paused under Local only and restored from the plane's copy on a diverged claim they ask for
date: 2026-12-13
status: accepted
issue: 1052
supersedes: [785, 951]
paths:
  - apps/troupe_gateway/lib/troupe/gateway/private.ex
  - apps/troupe_gateway/lib/troupe/gateway/local_only.ex
  - apps/troupe_gateway/lib/troupe/gateway/dispatch.ex
  - apps/troupe_protocol/lib/troupe/protocol/schema.ex
  - clients/tui/lib/troupe/client/daemon.ex
  - clients/tui/lib/troupe/ui/tui/server.ex
  - clients/gui/packages/client/src/fleet.ts
  - clients/gui/apps/desktop/src/views/Sessions.tsx
gist: "Local only pauses a private session's sealer from the turn (sync local_only, link leaves it, claim forbidden); session.claim restore: true keeps this copy aside under diverged/, writes the plane's copy as the log, then claims; never silently"
---

Issue #1052. Two things Decisions 785 and 951 named and left: a private session made
elsewhere and later given work by a Local-only client kept sealing to the plane, against
that client's promise; and a claim refused `diverged` had no way through, though the one
way was named.

**Under Local only, a private session stops sealing from the turn that put it there.**
`LocalOnly.worked/2` and `client/3` answer what entered and left, and the caller, before
the work, calls `Private.pause/1` or `Private.carry_on/1`: pausing seals what came before
the mark, under the promise that held then, and stops the sealer; the listing says
`local_only` (a sixth `sync`, said in both clients as "not syncing" with its own
sentence); `resume/1` leaves such a session alone and asks the plane nothing about it;
`session.claim` on it is `forbidden` with `local_only: true`. Carrying on forgets the mark
and, where a token is held, seals from where the plane has it, what happened under Local
only included: a private session's storage is the plane's copy, and taking it out of Local
only is the person's choice to keep it there. A `session.create` that fails after the mark
takes the mark back (`never_started/1`).

**A diverged claim goes through only at the person's word.** `session.claim` takes
`restore: true`; `Private.restore/2` claims as before and, on `diverged`, reads the row,
reads every live segment of the sealed copy back with the owner's own keys (every
generation), stops the session here, moves this computer's copy whole into
`diverged/<utc time>/events.jsonl` under the session's own directory (the offsets side
file dropped), writes the plane's events as the log, and claims again. The answer's
`aside` names where this copy was kept, `null` where nothing had diverged. Read first,
moved only once read: a plane or key manager not reached leaves the copy as it was. The
kept copy goes with the session's directory at erasure and at no other time. The terminal
offers it in the refusal and `c` again asks for it; the desktop's Claim becomes Restore
and claim after the refusal, and a banner says where the copy was kept.

Not chosen: merging the two histories (no order between them is true); restoring without
asking (the person's copy may be the one they wanted); deleting the kept copy at a later
successful seal (nothing on this disk is deleted but by an erasure); sealing what happened
under Local only at once when the mark lifts without a token (a link does it, as it does
for every paused session); keeping a session under Local only out of the listing (its row
says why it is not syncing instead).
