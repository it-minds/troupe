---
number: 1201
title: A session its pods cannot wake is said so, and tried again with a doubling wait
date: 2026-12-07
status: accepted
paths:
  - apps/troupe_worker/lib/troupe/worker/session/manager.ex
  - apps/troupe_plane/lib/troupe/plane/harness.ex
  - apps/troupe_plane/lib/troupe/plane/sessions.ex
  - apps/troupe_plane/lib/troupe/plane/fleet/scaler.ex
  - clients/gui/packages/client/src/wake.ts
  - clients/gui/apps/desktop/src/views/Session.tsx
  - clients/tui/lib/troupe/client/not_woken.ex
  - clients/tui/lib/troupe/remote/capability.ex
gist: "A pod that cannot activate a session answers with a class (restore_refused, decrypt_failed, object_missing, workspace_unwritable, other) and a sentence; the plane keeps it on the row as activation_error, says it on the session's page and the TUI's status line, and tries again after a wait that doubles from 15 s to at most ten minutes; restore_refused and decrypt_failed park the session read-only after three tries; session.retry is the person's Try again"
---

A session whose restore failed on its pod was put back to pending and tried on every scaler
pass, about every sixteen seconds, for ever. Its page waited for a place that never came, and
only the log said why.

- **The pod says what failed.** The activation refusal carries `class` and `message`. The
  class is one of `restore_refused`, `decrypt_failed`, `object_missing`,
  `workspace_unwritable` and `other`; the log line keeps it.
- **The plane keeps it on the row.** `activation_error` holds `class`, `message`,
  `attempts`, `last_at` and `next_at`. The session stays pending. The first wait is one
  scaler pass; each failure doubles it, up to ten minutes. The scaler skips a session
  before its `next_at`. A wake that succeeds clears the field. No audit event is written.
- **A cause that cannot change parks.** `restore_refused` and `decrypt_failed` park the
  session read-only after three tries, in the words unrestorable parking uses (661). The
  other classes back off for ever, since a missing object may be a store that is down.
- **Try again is the person's.** `session.retry` clears `next_at`, starts the wait over and
  wakes at once. A parked session is refused. The desktop's session page and the TUI's
  status line say "Could not wake: …. Tried N times, next in …", with Try again or `/retry`.
- `session.read` answers and `admin.sessions.list` carry the field.

This narrows 1081: a wake waiting for its next try is not waiting for a place, and says so.

Not chosen: giving up after N tries for every class, a longer fixed interval, or telling only
the log. Undoing it brings back a page that never loads and a log that fills.
