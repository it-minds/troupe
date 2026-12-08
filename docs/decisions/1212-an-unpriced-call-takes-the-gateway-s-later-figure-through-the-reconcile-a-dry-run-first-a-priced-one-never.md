---
number: 1212
title: "An unpriced call takes the gateway's later figure: `mix troupe.ledger.reconcile --price-unpriced` asks the spend log by request id, is a dry run without `--write`, and never touches a call recorded with a cost"
date: 2026-12-08
status: accepted
issue: 1466
supersedes: [146]
paths:
  - apps/troupe_plane/lib/troupe/plane/reconcile.ex
  - apps/troupe_plane/lib/mix/tasks/troupe.ledger.reconcile.ex
  - apps/troupe_plane/lib/troupe/plane/ledger.ex
  - apps/troupe_plane/lib/troupe/plane/ledger/usage_record.ex
  - apps/troupe_plane/lib/troupe/plane/ledger/cache.ex
symbols:
  - Troupe.Plane.Reconcile.price_unpriced/4
  - Troupe.Plane.Reconcile.fetch_requests/2
  - Troupe.Plane.Ledger.price_unpriced/3
gist: "Only priced = false rows are written, in the statement that checks it; gateway figure > 0 only; dry run unless --write; one ledger.reprice audit entry per writing run, in the same transaction; repriced_at set"
---

Issue #1466. Narrows Decision 146, "reports and never repairs": an unpriced row is not a
disagreement. The ledger recorded that nobody said what the call cost, so taking the
gateway's figure for it loses no evidence. Disagreements between two figures are still
only reported.

- **What is written.** `--price-unpriced` asks the gateway's spend log for each unpriced
  call of the window by its request id (not `seq:` ids, which no gateway has), and keeps
  only the record for that id. A row with `priced = false` whose request the log gives a
  cost above zero takes that cost, `priced = true` and `repriced_at`, the instant it was
  written; the update checks `priced = false` itself, so a row with a cost, or one priced
  by an earlier run, is never rewritten. A figure of zero is no price: it is what a
  gateway that does not know the model records.
- **Before anything is written.** Without `--write` the answer is the same, how many calls
  and how much by team and month and how many stay unpriced, and nothing changes.
- **The trail.** Every run with `--write` is one `ledger.reprice` audit entry by
  `system:ledger.reconcile` with the count, the total, what stays unpriced and the split by
  team and month, written in the transaction that changes the rows.
- **What follows.** Every sum read from the ledger: a team's and a person's spend for the
  period, a profile's, the platform's, the unpriced counts, a session's ledger cost. The
  teams' remembered sums are forgotten on the node that wrote; on another node they are at
  most a minute behind (Decision 300's one writer is still the only one that inserts). A session row's `cost_micros`, the pod's running total, does not
  follow: the pod writes it.
- **`repriced_at`** (one column) narrows Decision 1073's "not saying where the cost came
  from per row" for these rows only: a repriced row must not read as one the pod priced.

Not chosen: leaving unpriced rows at zero (the month's spend stays understated and the
unpriced line never clears until the period turns); letting the reconcile repair
disagreements too (146's reason stands: which figure is right is a question about the
incident); a periodic pass on the plane (the issue asks for a way an administrator runs;
nothing configures the gateway on a plane today).

Undone, a month whose model had no price at first stays understated by what the gateway
later billed for it, every ceiling counts those calls as free, and the unpriced line
clears only when the period turns.
