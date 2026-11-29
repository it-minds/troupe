---
number: 1130
title: "A session is `active` on a pod only once that pod has answered the `session.activate` that started or restored it: until then the row is `pending` naming the pod, open and mint answer waiting with `step: pod_starting`, and the clients say the pod is starting it"
date: 2026-11-29
status: accepted
issue: 1289
paths:
  - apps/troupe_plane/lib/troupe/plane/harness.ex
  - apps/troupe_plane/lib/troupe/plane/sessions.ex
symbols:
  - Troupe.Plane.Sessions.place/2
  - Troupe.Plane.Sessions.unstarted/1
gist: "place writes worker + pending, admitted (after the pod's answer) writes active, on every path: waited create, waited wake, create and wake with room; active counts and demand count pending-with-pod once; pending_for skips it; open/mint answer waiting step pod_starting (reason, 1 s retry); join waits for active; a refusal releases and requeues; sweep sleeps one unwritten a minute; clients say the pod is starting it"
---

Issue #1289. `Placement.reserve/2` wrote the row `active` on the chosen pod before the plane
pushed `session.activate`, so for as long as the pod took to make the session (15.6 s on a
cold pod with three MCP servers) every reader took it for running: `token.mint`, `session.open`
and `join` handed out the pod's endpoint and the pod answered `not_found`.

- **The row.** `Sessions.place/2` writes `worker_id` and `pending`. `Sessions.admitted/1`
  writes `active` once the pod has answered: after `start_on_pod` for a create that waited
  (as before), after `restore_on_pod` for a wake that waited, and now also for a create and
  a wake with room, so the rule holds on every path. No new state: every reader that needs
  the difference reads `worker_id` beside `pending`.
- **Counted once.** `active_counts_by_worker` counts a pending row with a pod, so placement,
  scale-down and upgrades see the slot taken; `demand_for` counts it once, as pending;
  `pending_for` skips it, so the scaler never places it on a second pod.
- **Answers.** `token.mint`, `session.open` in either mode, and a wake's `join` answer it as
  waiting with `step: "pod_starting"`, `reason: "the pod is starting the session"` and
  `retry_after_ms: 1000`; a wait for a place says `step: "waiting_for_a_pod"`. `join` waits
  for `active` on a pod, never for `worker_id` alone, and answers waiting once the row is
  `pending`.
- **Failures.** A pod that refuses gives its slot back and leaves a session that waited
  waiting (`on_failure: :requeue`, unchanged). One nobody wrote back as started for a minute
  (`Sessions.unstarted/1`: the replica waiting for the pod went away) the sweep puts to sleep
  on that pod. This narrows Decision 1072, which left every `pending` row to the scaler.
- **Clients.** `SessionAttachment` says `starting` with the plane's reason on `pod_starting`;
  the desktop's session screen and new-session step say "The pod is starting the session in
  <profile>", the TUI's casting step, notice and wake note the same, and `troupe run` prints it.

Not chosen: the clients treating a pod's `not_found` as "not ready yet" and retrying (it hides
a pod that restarted and keeps the plane's answer untrue); a `starting` state (every reader of
`pending` would need it, and none needs to tell the two apart beyond `worker_id`); placing a
stale one again (the pod may have it, and two pods would run one epoch).

Undone, the row says `active` before its pod has the session and a client that opens it in that
window is answered `not_found` by the pod, for a quarter of a minute on a cold pod.
