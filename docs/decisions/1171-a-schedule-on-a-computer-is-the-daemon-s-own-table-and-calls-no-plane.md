---
number: 1171
title: A schedule on a person's computer is the daemon's own table, fired by its clock while it is up, each run a headless session under Local only with its allow list as a rule layer and its spend and turns capped; it is not a trigger and calls no plane
date: 2026-12-04
status: accepted
issue: 1282
paths:
  - apps/troupe_core/lib/troupe/schedules.ex
  - apps/troupe_core/lib/troupe/schedules/clock.ex
  - apps/troupe_gateway/lib/troupe/gateway/schedules.ex
  - apps/troupe_gateway/lib/troupe/gateway/local_only.ex
  - apps/troupe_protocol/lib/troupe/protocol/cron.ex
  - clients/tui/lib/troupe/client/schedules.ex
  - clients/gui/packages/client/src/schedules.ts
  - clients/gui/apps/desktop/src/views/LocalSchedules.tsx
gist: "schedules.json beside the index; Clock fires on the minute while up, no catch-up, skip while awake (last_skip); run = headless session, allow as :schedule rule layer, approvals deny, auto_approve forced off, max_turns + budget_asks false, spend summed and cancelled; LocalOnly.scheduled before start; origin schedule; schedule.* + daemon.login.set daemon-only; one cron parser in troupe_protocol; narrows nothing of 1111"
---

Issue #1282. `Troupe.Schedules` keeps `<state_dir>/schedules.json`, written atomically:
`{name, cron, workspace, agent, prompt, allow, budget_micros, max_turns, enabled,
created_at, last_run, last_skip}`, names lower-case letters, digits and hyphens.
`Troupe.Schedules.Clock`, in the daemon's tree after `Lifespan`, fires each schedule that is
on at the minute its cron names (five fields, UTC), once, while the daemon is up; a minute
it was down is not caught up. A firing while the last run's session is awake starts nothing
and writes `last_skip` ("previous run awake"), so how the last run ended stays.

**A run** is a session started as `troupe run --headless` is: the prompt as its task,
`client: headless`, `approvals: deny`, `auto_approve` forced off whatever a file says, the
schedule's `allow` as one more layer of per-tool rules (layer `schedule`, its scope naming
the schedule), `max_turns` with `budget_asks: false`. The clock follows its log, sums what
each call cost and cancels the turn once it reaches `budget_micros`; an unpriced call costs
nothing there. Its end, from the root's events, is written as `last_run.ended` (done,
refused, over_budget, turns_spent, failed, cancelled, interrupted). Its id is handed to
`LocalOnly.scheduled/1` before the session exists, so its first turn is under Local only.
Its origin is `{kind: schedule, schedule: NAME}`, written by `Origin.schedule/2` with
`trigger_fired`, and the index carries it to every session row.

**Not a trigger.** A trigger is the plane's row, runs on a pod as a principal and spends a
team's budget; a schedule here is the person's machine running its own work, with nobody to
ask and no plane to ask. `schedule.*` and `daemon.login.set` answer only where the clock
runs, and a pod answers `forbidden`. This narrows nothing of Decision 1111: the proposer
stays on pods, and nothing here proposes or moves a schedule to the plane. The cron reading
is one module, `Troupe.Protocol.Cron`, which the plane's triggers delegate to.

**Where it departs from the issue.** A skip is its own field, not the last run. Run now is
added, on or off, for trying one. The desktop app may turn start at login on
(`daemon.login.set`), which only onboarding did. `/schedules` is a page in the terminal.

## Not chosen

- The operating system's scheduler running `troupe run --headless --auto-approve`: approval
  is all or nothing, nothing records the runs, and nothing caps the spend.
- The session's own budget question: with nobody there, a question is a run that never ends.
- Catching up missed minutes: a laptop opened on Monday would run the weekend's at once.

## If undone

Without the rule layer and `approvals: deny` a run approves its own shell or hangs on a
question nobody sees; without `LocalOnly.scheduled` before the start a Local-only person's
run reaches the plane; without the skip two runs of one schedule work one checkout at once.
