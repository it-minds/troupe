---
number: 1164
title: The plane keeps a record of how each profile's pods were used, a row a minute for a set number of days, with the scaler's decisions and people's waits in it, and draws it on the profile's page
date: 2026-12-04
status: accepted
issue: 1343
paths:
  - apps/troupe_plane/lib/troupe/plane/fleet/history.ex
  - apps/troupe_plane/lib/troupe/plane/fleet/history/sweep.ex
  - apps/troupe_plane/lib/troupe/plane/fleet/scaler.ex
  - apps/troupe_plane/lib/troupe/plane/harness.ex
  - apps/troupe_plane/lib/troupe/plane/settings.ex
  - apps/troupe_worker/lib/troupe/worker/cgroup.ex
  - apps/troupe_worker/lib/troupe/worker/plane/link.ex
  - clients/gui/apps/console/src/views/FleetUse.tsx
gist: "fleet_minutes (profile, minute) and fleet_pod_minutes (profile, minute, pod), written by the scaler's 15 s tick (most seen in the minute) and by increments for starts, waits, refusals and scales; worker heartbeat adds memory_bytes and cpu_millicores from cgroup v2, none where absent; kept fleet_history_days (30, 1..366), hourly sweep; admin.fleet.history {profile, from, to} for a platform admin or a granted team admin; profile page 'How it was used'; no person, session or team in a row; Prometheus later"
---

The plane knew at every moment how a profile's pods were used and kept none of it, so a
ceiling, a size class or a node pool was set from what was running when somebody looked.

- **A row a profile a minute** (`fleet_minutes`): pods heartbeating, the pods the scaler
  asked for, the places on pods taking sessions, sessions active, pending and with a turn
  running (thinking or acting: both figures, since a session is `active` mostly waiting for
  a person), the ceiling, sessions per pod and warm pods. Each is the most the scaler's
  tick saw in the minute, four looks; a sample never lowers what the minute holds.
- **What happened is counted into its minute**, as an increment by whichever replica saw
  it, in the same row's columns rather than a table of its own: scale-ups and scale-downs
  (with the row's figures beside them, what they were made from), sessions placed at once
  and the time from create or wake until the pod had them, sessions that waited for a place
  and how long, sessions refused at the ceiling. Recording never fails a create or a tick.
- **A row a pod a minute** (`fleet_pod_minutes`): its sessions, turns, disk, and the memory
  and CPU its heartbeat now carries, read by the worker from its container's cgroup v2
  `memory.current` and `cpu.stat` (`usage_usec`, a rate between heartbeats). A machine
  without them sends nothing, never a guess.
- **No person, session or team** in either: a profile's name, a pod's name, numbers.
- **Kept `fleet_history_days`**, a platform setting, 30 by default, 1 to 366, never off: a
  record kept for ever is one nobody chose the size of. An hourly singleton deletes past it.
- **Read** with `admin.fleet.history {profile, from, to}`, steps of at most 1,440 points,
  a summary of the period and memory and CPU by sessions on a pod: any profile for a
  platform admin, the granted ones for a team admin, `not_found` otherwise. The console
  draws it on the profile's page under *How it was used*, the last day, week or 30 days.

Not chosen: a Prometheus endpoint first (an installation with no Prometheus would still
have nothing; it is a later slice reading the same figures); per-session memory and CPU
(a session is a process tree in a shared pod, and per pod is what requests are set from);
keeping heartbeats raw (720 a pod an hour, answering nothing a minute's most does not).

Undone, a profile is sized from the present moment again: nobody sees a ceiling people hit
or a warm pod that removed no wait, and the console's section has nothing to read.
