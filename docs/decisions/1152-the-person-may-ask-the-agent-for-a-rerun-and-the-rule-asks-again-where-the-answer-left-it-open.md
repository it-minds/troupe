---
number: 1152
title: "A rerun is proposed by the rule unasked or, when the person asks, by the agent through `propose_rerun`, checked by the plane as the rule's is; the rule asks about an artifact again where the last answer left it open, a proposal that could make nothing does not count, a publish that led to none says why in a line, and the audit trail keeps each ask and answer"
date: 2026-12-03
status: accepted
issue: 1355
paths:
  - apps/troupe_core/lib/troupe/session/proposals.ex
  - apps/troupe_core/lib/troupe/session/proposals/trigger_rule.ex
  - apps/troupe_core/lib/troupe/tools/propose_rerun.ex
  - apps/troupe_core/lib/troupe/proposals.ex
  - apps/troupe_plane/lib/troupe/plane/proposals.ex
  - apps/troupe_plane/lib/troupe/plane/control/connection.ex
  - apps/troupe_worker/lib/troupe/worker/proposals.ex
  - clients/gui/apps/console/src/views/Sessions.tsx
gist: "propose_rerun {artifact, schedule, instruction?}: pod + person-started only, person's turn only, rule's draft, plane's check, card only where direct else the plane's reason; rule: one open per kind, later → next publish of it, gitops/unavailable don't count (asked again once direct), never/yes-made close; config_note key proposals says why once; proposal.made/answer audited under the session, admin.sessions.list proposals"
---

Issue #1355. Narrows Decision 1111's "once per session per kind" and its "never during a
turn"; "never by the agent" stands for a proposal nobody asked for.

**The person's request.** The tool `propose_rerun {artifact, schedule, instruction?}` is
offered where a proposal can be made: a host that installed `Troupe.Proposals` (a pod, never a
person's machine) and a session a person started (not a trigger's run, not another agent's
session). It is refused in a turn no words of the person began. It writes the same
`proposal_made` with the same draft the rule writes (the instruction, else what the person
said in the turn that published the artifact; the sources read; the publish line; the
terms), at the call, for any artifact the session published, on the schedule named in words
or five-field cron; the plane checks it as the rule's, and refuses an unreadable cron. A card
is made only where a yes would turn the rerun on (`mode: direct`); `propose: false`,
`gitops` and `unavailable` answer the agent with the reason, which it relays. It is not held
to the rule's once; it is refused while a card for the same artifact is open.

**The rule's once.** One open card of a kind at a time. About an artifact again only where
the last answer left it open: after `later`, at the artifact's next publish (a publish, not
a period: the moment the person is looking at the report again, with no timer to keep across
dormancy); after a yes that handed over a file to commit, at a later publish once the plane,
asked then and never from what the session remembers, answers `direct`. `never`, and a yes
that made the trigger, close it.

**A reason.** Where a publish at a rest could have led to a proposal and did not, a
`config_note` with key `proposals` says why: answered never on a date, a trigger turned on
from it, a file handed over while triggers are still a repository's, the session is
sensitive, or the plane's own sentence. Each sentence once a session.

**Audit.** The pod tells the plane (`session.proposal.record`) each proposal made (`by`
`rule` or `request`, `mode`) and each `later` or `never`: `proposal.made` and
`proposal.answer` under the session as its owner. A yes is recorded by the plane where it is
carried out. `admin.sessions.list` reads them back per row as `proposals`, and the console's
Sessions page shows the last one.

## Not chosen

- The agent scheduling anything itself, or turning a rerun on: the card stays the person's.
- The rule proposing on the agent's initiative, or the agent offering unasked.
- A gitops card from the tool: the person asked for a schedule, and a file is not one.
- A column on the session row: the audit trail already holds who did what when.

## If undone

The person who asks is sent to fill in a form elsewhere; a long session asked once is never
asked again, nor told why; an administrator cannot say whether a session was offered a rerun.
