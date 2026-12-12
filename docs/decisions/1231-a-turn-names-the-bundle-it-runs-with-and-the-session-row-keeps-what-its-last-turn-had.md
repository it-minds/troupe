---
number: 1231
title: A turn of a pod session names the configuration bundle it runs with in its per-turn ask, the session's row keeps what its last turn had, and the session list says whether that is the channel's current bundle
date: 2026-12-12
status: accepted
issue: 1562
paths:
  - apps/troupe_plane/lib/troupe/plane/sessions/toolkit.ex
  - apps/troupe_plane/lib/troupe/plane/sessions/session.ex
  - apps/troupe_plane/lib/troupe/plane/control/connection.ex
  - apps/troupe_plane/lib/troupe/plane/admin.ex
  - apps/troupe_plane/priv/repo/migrations/20261212001562_session_turn_bundle.exs
  - apps/troupe_worker/lib/troupe/worker/memory_read.ex
  - apps/troupe_worker/lib/troupe/worker/sessions.ex
  - apps/troupe_worker/lib/troupe/worker/session/manager.ex
symbols:
  - Troupe.Plane.Sessions.Toolkit.turn/2
  - Troupe.Plane.Sessions.Toolkit.last_turn/1
  - Troupe.Plane.Sessions.Toolkit.standing/1
  - Troupe.Worker.Sessions.bundle/1
  - Troupe.Worker.MemoryRead.check/2
gist: "session.memory.read carries bundle {version, hash}; kept on sessions.turn_bundle_*, moved on per turn, never a history; admin row toolkit {version, hash, at, standing}; current = hash of the pin's channel's current bundle now"
---

Issue #1562, for the console's redesign (chunk 75), where "toolkit" is the console's word for a
configuration bundle (Decision 1230). Beside Decision 947, which it mirrors: a turn records
what it ran under, so an administrator can tell what a session *had*, not what it would get now.

**The pod says it with the ask it already makes.** As the root agent's turn begins, the pod's
`session.memory.read` carries `bundle: {version, hash}`, the pin the session's tree runs on
(`Troupe.Worker.Sessions.bundle/1`, read from the session's manager, so a raise applied at
the root's rest moves it with the tree). Nothing of the session's words; a version and a hash
are none. One field on a request a turn makes anyway, with the same two-second budget: a turn
the plane does not answer records neither its memory nor its bundle, and the next does. A
session pinned to nothing (its channel has nothing published) names no bundle.

**The row keeps it.** `sessions.turn_bundle_version`, `turn_bundle_hash` and `turn_bundle_at`,
written by `Toolkit.turn/2` at each turn over what the turn before said: never a history, as
`memory_reads` is not, since the question is what the session had at its last turn. Columns on
the session's row rather than a table of its own, because every session that has a turn on a
pod has a row (a laptop's, which `memory_reads` is keyed by id for, never reports here), the
record goes with the row at erasure with nothing to prune, and a reader that holds the
session (the session list, an access check as of its last turn) needs no second read. The
row's `bundle_version` stays what it was: the pin the plane resolved at activation.

**Current or behind.** `admin.sessions.list` carries `toolkit: {version, hash, at, standing}`
for a session with a record, `null` for one with none, in any state: a dormant session had
a last turn too. `standing` is `current` when the hash equals the current bundle's hash of the
channel the session's pin names (its row's `bundle_channel`, else its profile's channel) at
the time of asking, else `behind`, a channel with nothing current among it. The word says
whether the channel has moved on since the turn, not whether the session may move: a session
pinned on purpose to an older version is behind, and stays so until its owner raises it.

**Not chosen.** A `session.bundle.read` of its own: a second round trip per turn for a
question the first already carries. Taking the pod's `bundle_hash` on its worker row: one pod
runs sessions on different versions, and the pod's hash is the newest it materialised.
Recording the channel the pod names: the row knows its pin's channel, and two words for one
channel would need reconciling where they differ.

**If undone.** Without the per-turn report, the row's pin says what a session was resolved
to, not what it ran with; without the channel's current hash read at listing time, the
word would go stale at every publish; a history instead of a row would grow a table by one
row a turn for a question about now.
