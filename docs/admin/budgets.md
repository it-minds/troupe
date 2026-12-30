# Budgets

How a plane counts and limits money: which ceilings exist and who sets each, the periods,
how a session reserves and spends, what happens at a cap, and what no budget reaches. This
is the one page for it; the other admin pages link here. Amounts are in micros, millionths
of a dollar, as everywhere on the plane. Zero is unlimited.

## The ceilings

| Ceiling | What it caps | Set by |
|---|---|---|
| **Deployment** | everything the plane spends in a month | the deployment: `TROUPE_DEPLOYMENT_BUDGET_MICROS`, Helm `plane.deploymentBudgetMicros`, default `0` ([configuration.md](configuration.md#a2-plane-troupe_plane)). The platform budget below may narrow it, never raise it |
| **Platform** | everything everybody spends in a month | a platform admin: `platform_budget_micros`, in the console's **Policy and settings** ([configuration.md Part C](configuration.md#part-c--platform-settings)) |
| **Person** | what one person spends in a month, in every team | a platform admin: the team-defaults setting that holds a person's monthly ceiling for every team at once, and `admin.person.budget` for one person's own cap |
| **Profile** | what the sessions on one worker profile spend in a month, whoever starts them and in whichever team | `budget_micros` on the profile: the console's profile editor, in dollars, through the usual preview and audit; `spec.budgetMicros` where [a repository holds profiles](gitops.md) |
| **Team** | what a team spends over its period | the team-defaults settings in force when the team is enabled (its budget and period), then `admin.team.update`: a platform admin, or the team's admin within the platform's ceilings ([roles-and-permissions.md](roles-and-permissions.md#2-the-admin-roles)) |
| **Session** | the slice one session reserves | `terms.budget_micros`, [below](#the-default-session-term) |

A session has to clear every ceiling above it. The profile's is asked after the person's and
before the team's, as their rung is, with the same reservations, so a person a profile
refuses can choose another profile. A profile that extends another has the lower of its own
and its parent's budget, a higher one is refused, and each profile's sessions count against
its own ceiling, not its parent's
([profile-options.md](profile-options.md#a-profile-that-extends-another)). A profile with no
`budget_micros`, or `0`, has no ceiling of its own.

To see them: `admin.budget.explain` says which ceiling binds and why, and with `profile`
lists that profile's, with `set_by` naming the profile whose budget is in effect.
`admin.person.budget` answers for one person. `admin.profile.get` answers `budget`, what is
spent and held on the profile this month. The console's **Budgets** page shows every team's
spend against its ceiling and, for a platform admin, which ceiling would refuse a person
first (their own cap, the team's, the platform's, each with what is left) and sets a person's
cap ([console.md](console.md#what-it-does)). The Overview lists a team at or near its
ceiling under *Needs attention*.

## Periods

A `monthly` team counts what it spent since midnight UTC on the 1st, and a team refused at
its ceiling can start sessions again from then. `never` counts everything. A person's cap,
the platform's and the deployment's are always monthly in the same way, whatever their
teams' periods: a person's counts what they spent this month in every team, the platform's
what everybody did. A profile's counts the calendar month in UTC. Change a team's period with
`admin.team.update` (`monthly` or `never`).

## Reservation, then spend

A session reserves a slice at activation (`terms.budget_micros` or the default); the ledger
records what model calls actually cost, one row per gateway request id. A reservation is
granted when spend plus reservations stays within the budget, is written before it is
granted, and is released when the session goes dormant. One budget actor per team, registered
cluster-wide, does the counting, which is why plane replicas must be clustered.

## The default session term

`session.create`, and so every trigger and A2A task, accepts `terms`
([the others](bundles-and-triggers.md#3-unattended-session-terms)). `terms.budget_micros`
is at least 1 and defaults to 5 000 000, about $5. It is capped to the least any ceiling
above it has left (team, person or platform); none left refuses the session with
`budget_exhausted`. It is reserved at each activation.

A session whose terms name `budget_micros` also stops at it: the pod starts no further model
call once the session's priced calls, its subagents' and summariser's included, add up to
it, over the session's whole life, sleep included. It stops and never asks, whatever
`approvals` says and also under full send, since a session may not raise its own terms. The
check comes before a call, so a run can pass its amount by the call in flight, and by one
for each subagent working at that moment; a turn that finishes its work with the money
spent ends as finished. A session whose terms name no `budget_micros` is not stopped by
money, the default being a reservation only, and a call nobody priced costs nothing.

## At the cap

- **A new session** is refused `budget_exhausted` with a `scope`. A refusal by a profile's
  ceiling says `scope: profile`, the profile's name and a sentence saying it is that
  profile's.
- **A webhook trigger** firing for a team with no budget left answers `402`
  ([bundles-and-triggers.md](bundles-and-triggers.md#2-triggers)).
- **An A2A task** whose session is refused or stopped by its budget is `failed`
  ([a2a.md](../a2a.md#the-mapping)).
- **An unattended run** with `max_turns`, `max_input_tokens`, `max_output_tokens` or
  `wall_clock_seconds` set ends `done` with `budget_exhausted`: every limit of the session
  stops it rather than asking. With none set, a spent limit asks the person attached, as on
  a laptop, and `approvals: deny` answers that no too. Its money limit, `budget_micros`,
  always stops it ([above](#the-default-session-term)). The run's record names the limit
  that ended it.
- **A GitHub run** that exhausts its budget counts as an ended run for a sweep's attempt
  count, and its budget, turns and wall clock stop it sooner than the three-red-rounds rule
  ([github-runs.md](github-runs.md#the-fix-loop)).

## Own triggers

A person's own trigger runs as their own principal, `svc:<team>/own-<handle>`. Its spend
lands on the sponsor's person budget, then the profile's, the team's and the platform's. Its
terms carry `budget_micros` 1 000 000 unless the owner changed it
([a person's own triggers](bundles-and-triggers.md#a-persons-own-triggers)).

## Unpriced calls

A call's cost is the gateway's (LiteLLM's, in a streamed call's usage or its cost header),
else the catalog's price or `models.prices`, and on a pod the profile's `llm.prices`. A
model priced nowhere counts as free: its call costs nothing on the ledger and no money
budget applies to it. Troupe keeps no price table of its own, and with no price from any
source the pod's log says so once a session. Once the gateway has the price, the reconcile
can [price them later](#pricing-unpriced-calls-later). A call with no gateway request id is recorded
as `seq:<session>:<n>`, which [the reconcile](#the-reconcile) counts as unmetered. How the
gateway names a cost, and what `llm.prices` takes, is in
[integrations.md §5](integrations.md#5-llm-gateway) and
[profiles-and-policy.md](profiles-and-policy.md#1-what-an-administrator-sets).

## The reconcile

`mix troupe.ledger.reconcile [--days N] [--database-url URL]` compares a window of recorded
usage with the gateway's `GET /spend/logs` by request id, exits non-zero over 1 000 000
micros of drift, and never repairs a disagreement. It reads `:troupe_plane, :gateway`
(`base_url` or `spend_url`, and `key`), which no configuration here sets, so it answers
`:no_gateway_configured` until someone does. Nothing runs it on a schedule
([backup-restore.md](backup-restore.md#3-what-it-does-not-provide)). A plane's log carries
`ledger drift of N micros` where a reconcile found disagreement
([monitoring.md](monitoring.md#5-logs)).

### Pricing unpriced calls later

When the gateway is given a model's price after its calls were recorded unpriced, and has
re-priced its own spend log, `mix troupe.ledger.reconcile --price-unpriced --days N` asks
the spend log for each unpriced call of the window by its request id and says how many it
would price and for how much, by team and month, and how many stay unpriced. It writes
nothing until it is run again with `--write`. Then each such call takes the gateway's
figure and reads as priced, and the run is one `ledger.reprice` entry in the audit trail
with the count and the total. A call recorded with a cost is never changed, and one the
gateway has no cost above zero for stays unpriced. A team's, a person's, a profile's and
the platform's spend for the period rise by the total, and the unpriced counts fall; a
session's own figure in a session list is the pod's running total and does not move.

## What budgets do not cover

- **Unpriced calls**, above.
- **A pod.** There is no money budget per pod. A profile's `max_sessions` caps sessions at
  once, and with none the team's budget is the only ceiling
  ([profiles-and-policy.md](profiles-and-policy.md#1-what-an-administrator-sets)).
- **A model call's size.** `llm.maxTokens` caps tokens per call on a pod, and
  `llm.maxEffort` how hard the model reasons in one.
- **A GitHub run's pushes.** `maxPushes`, `maxRuns` and `maxAttempts`
  ([github.md](github.md#7-how-far-a-run-may-go)).
- **Artifact storage**, which has a quota per team, shown beside spend on the console's
  **Budgets** page.
- **A person's machine.** An organisation can enforce `max_tokens`, `max_effort`, `max_turns`,
  `wall_clock_ms` and `max_depth` there ([client-config.md](client-config.md)).

## Out of the box

Every money budget starts unlimited. The platform settings *Budget a new team starts
with*, *Budget for each person* and *Budget for the platform* each default to 0, which is
no ceiling, until a platform administrator sets them; the first applies only to teams
enabled after it changes.

## Not yet documented

Nothing in these pages answers:

- Whether a ceiling above the session (team, person, profile or platform) is hard or soft
  mid-turn: what a turn already running does when spend crosses it after its session
  activated.
- Whether subagent, compaction and librarian calls on a plane are metered and capped like
  any other.
- What an organisation does if it needs a hard money limit on laptops.
- A control that refuses a model priced nowhere.
