---
number: 1240
title: "A pod that enrols or heartbeats with a bundle hash that is not its channel's current one is sent config.updated for the current version by its own connection, once a minute while it stays behind, and a session pinned to a version newer than the pod's current makes that version current as it is fetched"
date: 2026-12-13
status: accepted
issue: 1544
paths:
  - apps/troupe_plane/lib/troupe/plane/control/connection.ex
  - apps/troupe_plane/lib/troupe/plane/bundles.ex
  - apps/troupe_worker/lib/troupe/worker/bundles.ex
symbols:
  - Troupe.Plane.Bundles.owed/2
  - Troupe.Plane.Bundles.announcement/1
  - Troupe.Worker.Bundles.ensure/2
gist: "Plane compares the hash a pod reports (enrol, heartbeat) with its channel's current and pushes config.updated when behind, once a minute per version; the pod makes a newer pinned version current on ensure"
---

Issue #1544. A pod's MCP servers and tool lists are pod-wide and move only on `config.updated`,
which a publish broadcast to the pods connected at that moment. A pod scaled down for the
publish restarted on the `current` its volume's `index.json` named, fetched the newer version
for each session pinned to it, and went on offering the old servers: two sessions on one
profile and version had different tools, and a withdrawn tool stayed offered on the stale pod.
The plane's own docs said a pod that missed the push "catches up at its next heartbeat"; nothing did it.

**The plane tells a pod behind.** The hash a pod claims at enrolment and in every heartbeat
(`workers.bundle_hash`) is compared with its channel's current version (`Bundles.owed/2`). Where
it differs, nil included, the pod's connection writes `config.updated` for the current version,
the same params a publish broadcasts (`Bundles.announcement/1`). A pod on a version the channel
retired is behind too: nothing new starts on what it serves, and a retire pushes nothing of its
own. One place decides, the plane, which alone knows the current version; one message, which
every worker already applies; no new method and no schema change.

**Once a minute per version.** A pod told is left a minute to fetch, verify, materialise and
discover before its heartbeat, still reporting the old hash, has it told again
(`:retell_bundle_ms`). A pod that cannot fetch or refuses the document says so in its own log,
and a heartbeat every five seconds would have it say so every five seconds.

**A newer pin makes itself current.** Between enrolment and the announcement's effect, or on
a plane from before this, a session pinned to a version of the pod's channel newer than the
pod's current can land. `Troupe.Worker.Bundles.ensure/2`, having fetched and verified it, makes
it current and hands its servers to the registry, as an announcement would. The session is
not refused until the pod has caught up: the document it needs is the one just verified, and a
refusal would send the plane looking for another pod for a wait the pod can end itself. An
older pin is not made current: a session kept on an older version is what versions exist for.

**Not chosen.** The pod asking for the channel's newest version as its link comes up: a new
request, and a second place deciding which version a pod runs. A bundle hash in the enrol
answer: the heartbeat case would still need the push, and the pod would have two ways to learn
one thing. The plane repeating the broadcast on a timer: every pod would hear it, current or not.

**If undone.** A pod that misses a publish serves the old servers until the next one, and a
tool the organisation withdrew stays offered there; the adoption view calls the pod stale
and nothing follows from it.
