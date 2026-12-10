---
number: 1221
title: A trigger's run is a temporary session by default, linked to its trigger and run, and the run's record, which outlives the session, carries how it ended, why, what it published and its finish
date: 2026-12-10
status: accepted
issue: 1536
paths:
  - apps/troupe_plane/lib/troupe/plane/triggers.ex
  - apps/troupe_plane/lib/troupe/plane/triggers/*.ex
  - apps/troupe_plane/lib/troupe/plane/fleet/sweeper.ex
  - apps/troupe_plane/lib/troupe/plane/gitops/trigger*.ex
  - apps/troupe_plane/priv/repo/migrations/20261210001536_run_record.exs
  - apps/troupe_worker/lib/troupe/worker/session/manager.ex
  - charts/troupe/crds/trigger.yaml
  - clients/gui/packages/client/src/ownTriggers.ts
gist: "trigger lifespan default throwaway for new rows (migration sets no row; gitops spec.lifespan absent = new throwaway, existing kept); sessions.trigger_id/run_id; trigger_runs outcome done|failed|stopped|interrupted, reason, ended_at, artifact_id/version, finish (root's agent_done report, trigger origin, not sensitive, owner reads only); state_of reads the record once the session is not awake; Sweeper ends a working run no pod holds; trigger.own.runs, trigger.own.list session_id, admin.runs.list from_session"
---

Issue #1536. A trigger's runs were normal sessions that piled up in the owner's list, and
how a run went lived in its session, so a card could say nothing once the session was gone.

*Lifespan.* A trigger's `lifespan` defaults to `throwaway` for a row made from now on;
the owner sets normal or persistent where the trigger is made or edited (desktop, console,
`admin.trigger.put`, a `Trigger` resource's `spec.lifespan`). The migration changes the
column's default and no row: an existing trigger keeps its runs as they were. A resource
that leaves `lifespan` out does the same, which is the one field a repository leaving it
out does not reset (Decision 1131's "lifespan normal" for own puts no longer holds).
Review still holds a throwaway run's session until it is read (1110).

*What a run is.* Not a branch (646), a fork (812), a sibling (897) or a child under a
delegation (847): a run starts from the trigger's prompt and no session's history, so it
has no parent. The session keeps `trigger_id` and `run_id`; the trigger keeps the session
its yes came from (Made). Session → trigger → runs is the link, and the record holds what
a reader needs once the session is erased.

*The record.* Written by the plane as the pod reports the root's turn or loop ending
(`session.lifecycle`) and a status that ends it: `done`, `failed` (a reason as a
sentence), `stopped` (a loop stopped, or its session erased or read-only before the end)
or `interrupted`. The finish in D847's parts is the root's own `agent_done` report, sent
in `session.status` only for a trigger's session that is not sensitive, cut to 4 KiB a
part; the only words of the session that leave the pod, kept for the trigger's owner
(`trigger.own.runs`), never in an administrator's listing. Its note is the record in a
delegation's shape, which Continue in the first session copies. A publish from the run's
session sets the artifact and version. The fleet's sweep ends a run still working whose
session no pod holds after the adrift window (`interrupted`, audited `trigger.run.end`):
the pass after 1072 put the session to sleep, beside 930's for a run that never got one.

*Not chosen.* A child-session relation: it would make every run a session under another
and bring the parent's history and lifespan rules with it. Keeping runs normal: the list
fills with sessions nobody returns to.

*What breaks if undone.* A run's card and the console's Runs page say nothing of an
erased run; a run whose pod was lost stays `running` for ever and holds its concurrency.
