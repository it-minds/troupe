---
number: 1211
title: "A person runs a trigger of their own now with `trigger.own.run`, as one ordinary run of it fired by hand the way an administrator's console run is; one that is off is refused, and one with a run going is refused naming that run, except the person's own click less than a minute before"
date: 2026-12-08
status: accepted
issue: 1490
paths:
  - apps/troupe_plane/lib/troupe/plane/triggers/own.ex
  - apps/troupe_plane/lib/troupe/plane/triggers.ex
  - apps/troupe_plane/lib/troupe/plane/harness.ex
  - apps/troupe_plane/lib/troupe/plane/admin.ex
  - clients/gui/packages/client/src/ownTriggers.ts
  - clients/gui/apps/desktop/src/views/OwnTriggers.tsx
  - clients/gui/apps/console/src/views/OwnTriggers.tsx
  - clients/tui/lib/troupe/client/own_triggers.ex
gist: "trigger.own.run {trigger} control, owner only: Triggers.run_by_hand (manual, window manual:<id>:<subject>:) = admin.trigger.run's path; audit trigger.own.run {window, via own, principal}; off = forbidden; a live run = conflict {run, session_id}, the same person's click <60 s = that run; answer {run, session_id, state, trigger}, no token; gitops not refused; clients ask once more"
---

Issue #1490. Extends Decision 1123 and 1131, whose methods list, put, switch and remove a
person's own triggers; a run of one waited for its schedule.

**The run.** `trigger.own.run` (control, the person whose own trigger it is, refused as
`trigger.own.disable` refuses anybody else) fires the trigger through
`Triggers.run_by_hand/3`, the path `admin.trigger.run` now takes too: source `manual`, the
window `manual:<trigger>:<subject>:` with Decision 930's minute, the event naming the person.
So it is one ordinary run: the trigger's budget and terms, its own row in `trigger_runs`,
the review it asks for and `trigger.run_ended` at its end. Audited `trigger.own.run` with the
window, `via: own` and the principal. The answer is the run, its session and state and the
row as the list gives it, without the endpoint's token, which is the principal's.

**Off, or going.** An own trigger runs one at a time (concurrency 1), so a run still live
by the cap's count refuses the next with `conflict` naming the run and its session, and the
clients offer to open it; nothing is queued, since a queued run would start at a moment the
person did not choose, on a budget they meant for the one going. The person's own click less
than a minute before is not refused: as Decision 930 has it, it is answered with that run.
One switched off is `forbidden`: switching it on is a schedule, which Decision 1131 governs.
A repository that holds the triggers does not refuse it: a run changes nothing the trigger is.

**Not chosen.** A "test run" that spends nothing: a run with no model calls tells nothing a
real run would, and one with them spends. Letting `admin.trigger.run` serve people: it takes
a team administrator, and widening it would let any member fire any trigger of the team.

**If undone,** a person waits for the schedule, or asks an administrator, to see a change to
a prompt of theirs work; and a second way to fire would drift from the first.
