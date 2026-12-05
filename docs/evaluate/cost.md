# What it costs, and how spend is capped

Troupe is Apache-2.0 and has nothing to sign up for. You bring your own model key and pay
your provider, and on a plane you run the infrastructure ([running it](running-it.md)).

## Per-agent limits

Every agent has limits on model calls, tokens, working time and how deep it may delegate.
It is warned as it nears one, and at a limit it asks the person attached whether to go
on ([the keys and defaults](../user/configuration.md#budget)). An organisation can enforce
some of them on people's machines, as a guardrail. On a laptop these limits are the only
cap; there is no money budget there.

## Money budgets on a plane

A plane adds ceilings in money for the deployment, the platform, each person, each worker
profile and each team. A session reserves a slice of every ceiling above it when it
starts, and the ledger records what each model call cost. A new session is refused when a
ceiling has nothing left. Every money budget starts unlimited until a platform
administrator sets one. Who sets each, the periods and what happens at a cap are in
[budgets](../admin/budgets.md).

## Unpriced calls

A call's cost comes from the gateway, else the model catalog, else prices you set. A model
priced nowhere counts as free: no money budget applies to its calls. Troupe keeps no price
table of its own. The log says so once a session, and `troupe models` shows each model's
price and its source ([what a call costs](../user/models.md#what-a-call-costs)).

## Measure it first

`troupe bench --live` runs small tasks against your own provider and model, checks each
outcome, and reports what each cost and how long its calls took. It prints the most it can
spend and runs nothing until you say yes. Use it to compare two models, or handing a change
to subagents against making it directly ([bench](../user/bench.md)). After that, every
turn reports its own cost, and the session's log keeps it.

## Not documented yet

- Whether a ceiling stops a turn already running.
- Whether subagent, compaction and librarian calls on a plane are metered.
- How an administrator refuses a model priced nowhere.

## Reference

- [Configuration: budget](../user/configuration.md#budget)
- [Budgets](../admin/budgets.md)
- [Models: what a call costs](../user/models.md#what-a-call-costs)
- [What a task costs](../user/bench.md)
- [Security §7](../admin/security.md#7-an-organisations-limits-are-a-guardrail-not-a-lock)
