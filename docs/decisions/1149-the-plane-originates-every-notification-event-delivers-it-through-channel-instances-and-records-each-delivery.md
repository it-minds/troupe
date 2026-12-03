---
number: 1149
title: The plane originates every notification event, delivers it through channel instances behind one behaviour, and records each delivery
date: 2026-12-03
status: accepted
issue: 1345
supersedes: [1140, 1143, 1145]
paths:
  - apps/troupe_plane/lib/troupe/plane/notifications.ex
  - apps/troupe_plane/lib/troupe/plane/notifications/*.ex
  - apps/troupe_plane/lib/troupe/plane/push.ex
  - apps/troupe_plane/lib/troupe/plane/remote/watch.ex
  - apps/troupe_plane/lib/troupe/plane/triggers/notify.ex
  - apps/troupe_worker/lib/troupe/worker/session/manager.ex
  - clients/gui/apps/desktop/src/notify.ts
  - clients/gui/apps/desktop/public/sw.js
gist: pod sends session.lifecycle; plane builds one fixed payload, records a delivery per person and instance, delivers via Channel (app, push), 3 tries; clients stop deriving pod news
---

- **The plane sends all five events.** A pod reports `waiting` (an approval or a question
  asked), `turn_ended` (the root's) and `loop_stopped` as `session.lifecycle {session_id,
  epoch, event, key, state, reason}`, one report each, as the session logs it; the plane
  tells the session's owner. Not chosen: deriving them from `session.status`, which is sent
  at most twice a second and folds a turn that ended and began again into none.
- **One fixed payload**, `{id, event, session_id, team, trigger, state, reason, link, at}`,
  lifecycle only (1140's rule stands: never what a session said). `id` names the occurrence
  and is the idempotency key; a run's ending carries `run` beside it, so `trigger.run_ended`
  and its push stay what they were.
- **A channel is an instance behind `Notifications.Channel`**: `reaches?/1` and
  `deliver(person, instance, event) :: :ok | {:error, :retry | {:retry, why} | :gone | term}`.
  `app` (the watch) and `push` (Web Push) are the two built in. A channel fails open; the
  plane owns three attempts for a retry, ten and thirty seconds apart, and the terminal state.
- **Every delivery is recorded** in `notification_deliveries` before it is tried, unique per
  occurrence, person and instance, so nobody is told one thing twice. `app` is delivered when
  a watch of the person's acknowledges taking the frame: the watch protocol has no answer
  from a client. The person reads their own (`me.notifications.deliveries`); an
  administrator reads none.
- **A preference names an instance** (narrows 1145): the `kind` column holds the instance's
  name, `me.notifications.set` takes `instance` or `kind`, and `app` and `push` mean what they
  meant. Additive: no column renamed.
- **Clients stop deriving a pod session's news** where `initialize` says
  `notification_events`; a relayed laptop session and the daemon's own stay client-said
  (1145's per-computer rule stands). Push now carries a session's events too (narrows 1143).
- **Supersedes 1140's "Not chosen: e-mail or chat"** in so far as the plane may deliver
  lifecycle events to channels an administrator or the person configures; the rest of 1140
  (the flag, whom a run tells, the watch frame) stands. No such channel is built here.

Undone, a channel that is not a client (a webhook, a chat tool) has nobody to send it
`waiting`; an app reading a pod session says its news a second time beside the plane's; and
"was anybody told" has no answer.
