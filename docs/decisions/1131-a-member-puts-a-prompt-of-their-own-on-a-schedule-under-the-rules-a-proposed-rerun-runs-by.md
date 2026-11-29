---
number: 1131
title: "A member puts a prompt of their own on a schedule with `trigger.own.put`, made as a proposal's yes makes a rerun: their own sponsored principal, review required, approvals denied with only what the profile allows unasked, the five per team counting both kinds; a put of a name they put edits it, a rerun is not edited"
date: 2026-11-29
status: accepted
issue: 1281
paths:
  - apps/troupe_plane/lib/troupe/plane/triggers/own.ex
  - apps/troupe_plane/lib/troupe/plane/proposals.ex
  - apps/troupe_plane/lib/troupe/plane/harness.ex
  - clients/gui/packages/client/src/ownTriggers.ts
  - clients/gui/apps/desktop/src/views/OwnTriggers.tsx
  - clients/gui/apps/console/src/views/OwnTriggers.tsx
  - clients/tui/lib/troupe/client/own_triggers.ex
gist: "trigger.own.put {team,name,profile,agent,cron,prompt,budget_micros,allow} control; own principal made/reused via own; review required, notify caller, concurrency 1, visibility team, lifespan normal, approvals deny; allow ⊆ not asked/denied (rule named); budget ≤50M and ≤ person's; cap 5 = triggers under own principal; members_may_schedule; gitops = managed_by_gitops + yaml/path; same name edits own, rerun/others conflict; list kind rerun|own"
---

Issue #1281. Extends Decision 1111, whose yes is the only way a member made a trigger, and
Decision 1123, whose methods now list and stop what a put makes as well.

**The put.** `trigger.own.put` (control, a member of `team`) makes the trigger a yes would
from typed fields instead of a drafted rerun: the caller's own principal in the team, made
or reused and audited `principal.create` with `via: own`; a profile they start sessions on
through the team and an agent it offers, or none for its default; a five-field UTC cron; a
prompt of at most 64 KiB; a run's budget, 1 000 000 micros unless sent, at most 50 000 000
and at most the person's own budget; `allow`, at most 16 rules, none of which the profile
or one it extends asks before or denies (the proposal's own check, the rule named). The row
has `review: required`, `notify` the caller, `concurrency` 1, `visibility` team, `lifespan`
normal and `terms.approvals: deny`. Revised as an administrator's put is and audited
`trigger.put` with the person as actor and `via: own`.

**Refused as a yes is.** Where the team's `members_may_schedule` resolves off; at the sixth
the person would hold in the team, the five now counting every trigger under their own
principal, reruns and puts, on or off, so a proposal's check counts puts too; on a gitops
plane, `managed_by_gitops` carrying the `Trigger` resource to commit, the attempt audited.

**An edit is a put of the same name**, sending what changes; the switch stays where it was.
A name another trigger of the team has is `conflict`, and so is a rerun's: its prompt is the
session's draft, and editing it is a second yes. `trigger.own.list` says `kind` (`rerun`
where a yes made it, `own` where the person put it) and, for an own one, its `agent`,
`prompt` and `allow`, so the desktop's and console's Your triggers offer **New** and
**Edit**, and the terminal `/trigger new` and `/trigger edit NAME` in the person's editor.
`initialize`'s `own_triggers` stays the capability; a plane before puts answers
`method_not_found`, which each client says.

## Not chosen

- Members calling `admin.trigger.put`: its checks are a team admin's, not a sponsor's, and
  any trigger would spend the team's budget rather than the person's.
- A member's trigger without review, or with `approvals: auto`: a run nobody looks at, or one
  approving its own shell, is what an administrator's trigger is for.
- Counting puts apart from reruns: two caps of five would double what one person may run.

## If undone

A member again needs a report published first, or an administrator, to run a prompt on a
schedule, and the administrator's trigger spends the team's budget, not the person's.
