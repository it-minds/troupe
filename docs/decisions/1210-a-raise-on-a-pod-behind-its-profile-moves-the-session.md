---
number: 1210
title: "A raise on a pod the operator reports behind its profile moves the session to a pod on the current revision: put to sleep there and woken on a current pod, or pending for one; a session owed a raise is placed only on a current pod; the answer's `moved` and the audit row say from where to where"
date: 2026-12-08
status: accepted
issue: 1482
supersedes: [726, 1092]
paths:
  - apps/troupe_plane/lib/troupe/plane/harness.ex
  - apps/troupe_plane/lib/troupe/plane/placement.ex
  - apps/troupe_plane/lib/troupe/plane/control/connection.ex
  - clients/gui/packages/client/src/bundle.ts
  - clients/gui/apps/desktop/src/views/Session.tsx
  - clients/gui/apps/console/src/views/Yours.tsx
  - clients/tui/lib/troupe/client/bundle.ex
symbols:
  - Troupe.Plane.Harness.at_rest/2
  - Troupe.Plane.Placement.reserve/3
gist: "Raise on an upgrade_pending pod: sleep it there, wake on a current pod or pending; busy moves at rest; owed raise → current pods only; moved + audit"
---

Issue #1482. Narrows Decision 1092, whose running raise restarts the tree in place, and
Decision 726, whose placement takes a pod behind when no current pod has room. A pod behind
(`workers.upgrade_pending`) holds the old revision's half of a change: an identity in
`mcpIdentities` arrives with the pod, the bundle's server at once. A restart there says the
raise worked and leaves the new server without its identity.

- **The move.** At rest on a pod behind, the raise owes the version as before, pushes
  `session.dormant` to that pod (the seal and workspace upload an archive makes), and wakes
  the session as an open does. Its tree starts on a current pod on the new pin.
- **No room.** No current pod with room: the wake waits for a place (Decision 1081), the row
  `pending`, and the scaler admits it on a current pod. At the ceiling, or on a spent budget,
  it sleeps owing the raise. Nothing accepted today is refused.
- **Working.** While the agent thinks or acts (the row's `status`) the raise is kept and
  answered `conflict` with `raise_to`, nothing pushed. The pod's next at-rest `session.status`
  moves it (`Harness.at_rest/2`), with one audit row `session.moved` (`from`, `to`, `raised_to`).
- **Placement.** A session owed a raise (`bundle_raise_to`) is placed only on a current pod,
  at a wake and at an admission; with none that has room it waits.
- **Said.** The answer is the row with `moved`: `from` and `to` pods, `to` null while it
  waits, and `reason` in the plane's words. The audit row gains `moved_from`/`moved_to`
  (worker ids). On a current pod the answer and the audit row are as before.

## Not chosen

- The operator replacing the pod under a live session: it would cut every session on it, not
  only the one raised, and the plane alone knows when a pod is empty.
- Refusing the raise on a pod behind: the person would be told to wait for something they
  cannot see, and an idle session can sit on that pod for as long as it is open.
- Leaving the session asleep after the move: the wake would wait for somebody to open it,
  while a pending one is admitted by the scaler when a current pod has room.

## If undone

The raise says it worked and the new configuration's server is missing, with the reason only
in the worker's log and the profile's condition.
