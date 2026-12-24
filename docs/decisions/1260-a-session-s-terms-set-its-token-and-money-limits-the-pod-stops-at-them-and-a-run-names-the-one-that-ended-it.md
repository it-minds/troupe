---
number: 1260
title: A session's terms set its token limits as they set its turns and time, its `budget_micros` stops it on the pod before the next model call, and a run's record names the limit that ended it
date: 2026-12-24
status: accepted
issue: 1610
supersedes: [1010]
paths:
  - apps/troupe_core/lib/troupe/agent/server.ex
  - apps/troupe_worker/lib/troupe/worker/session/restore.ex
  - apps/troupe_worker/lib/troupe/worker/session/manager.ex
  - apps/troupe_worker/lib/troupe/worker/plane/commands.ex
  - apps/troupe_plane/lib/troupe/plane/harness.ex
  - apps/troupe_plane/lib/troupe/plane/triggers.ex
  - apps/troupe_plane/lib/troupe/plane/gitops/triggers.ex
  - charts/troupe/crds/trigger.yaml
gist: "terms max_input_tokens/max_output_tokens are contracts; terms.budget_micros stops before the next call, never asks, sum from the log; done_limit {limit, amount} words the run's record"
---

Issue #1610. A run could not be given more than 2,000,000 input tokens, spent several times
its `budget_micros`, and was then recorded as having spent the budget its trigger gave it.

**Token limits are terms.** `max_input_tokens` (10,000 to 100,000,000) and
`max_output_tokens` (1,000 to 10,000,000) join `max_turns` and `wall_clock_seconds`. Setting
any of the four makes every limit of the session a stop, so 1010's rule stands with two more
keys in it.

**Money stops on the pod.** 1010 left `budget_micros` to the plane's ledger, and 257 counted
on the ledger to stop a run. The ledger only records, and a reservation is looked at when a
session starts or wakes. The agent now compares what the session has spent with the term
before each model call, for the root and every subagent, ahead of `full_send`.

- It never asks: a session cannot raise its own terms, so the question had one answer.
- Alone, it does not make the other limits stop. They still ask.
- The sum is the session's own projection, folded from its log, so sleep and restarts do not
  give the money back. The session index starts a resumed session at zero.
- A call is priced once it has answered, so a run can pass its amount by the calls in flight.
- A session with no `budget_micros` term is not stopped by its default reservation.

**The record names the limit.** `agent_done` and `budget_exhausted` say the limit's `amount`
beside its name, the pod reports both as `done_limit`, and the plane writes the sentence on
the run. `done_reason` stays `budget_exhausted`, which clients compare against.

**Not chosen.** Stopping from the plane as usage arrives: usage comes in batches, and a pod
cut off from the plane would go on spending. A fifth dimension in `Troupe.Budget`: its limits
belong to one agent and are shared out to children, and money is the session's. A column for
the limit: the record's sentence is what outlives the session. A field on the profile: a
profile carries no terms.

**If undone.** A run on an expensive model costs what its token limit allows, whatever its
trigger says, and its owner raises the wrong number.
