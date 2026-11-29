---
number: 1127
title: "A session parked for its agent comes back when its owner or an administrator moves it to an agent its profile offers now: dormant again, owed a raise to the version that offers it, one audit row per session; an administrator moves a profile's sessions across a rename at once, and a bundle's preview counts the sessions it would strand"
date: 2026-11-28
status: accepted
issue: 1267
paths:
  - apps/troupe_plane/lib/troupe/plane/sessions/agent_move.ex
  - apps/troupe_plane/lib/troupe/plane/harness.ex
  - apps/troupe_plane/lib/troupe/plane/admin.ex
  - apps/troupe_plane/lib/troupe/plane/sessions.ex
  - apps/troupe_worker/lib/troupe/worker/session/manager.ex
  - clients/gui/packages/client/src/agentMove.ts
  - clients/gui/apps/desktop/src/views/Parked.tsx
  - clients/gui/apps/console/src/views/Sessions.tsx
gist: "session.agent.set (owner) / admin.sessions.agent.set: parked agent_not_here → dormant as an agent offered now, raise owed to current; admin.sessions.agent.move per profile from→to (running left, counted); audit session.agent.set from/to/via; list agent + failed_reason + agent filter; preview/publish stranded"
---

Issue #1267. Extends Decision 979, which parks a session whose pod will not run it as its
agent and refuses every open after that before any pod is asked. That stays: nothing wakes a
parked session as the agent that is gone. What 979 left out is the way back.

**A move.** `session.agent.set {session_id, agent}`, the owner or a holder of the owner role
as a raise (Decision 1092), and `admin.sessions.agent.set` for an administrator who sees the
session. Only a session parked for its agent (`read_only`, `failed_reason: agent_not_here`);
`conflict` otherwise. The agent must be one the profile offers now under the session's team's
grant, `profiles.list`'s `agents`; otherwise `invalid_params` naming the agents there are. The
row is `dormant` again, its `failed_reason` gone, and the next open wakes it as the new agent.

**The version that offers it.** "Now" is the channel's current version, so a session pinned to
another is owed a raise to it (`bundle_raise_to`, by the mover), as an owner's raise owes one.
The pin moves when a pod starts it there.

**A rename.** `admin.sessions.agent.move {profile, from, to}` moves every session on the
profile recorded as `from` that the administrator sees: asleep or waiting, its row is renamed;
parked for its agent, it is moved as above; running, it is left and counted (`running`), since
its tree runs as it was started; one its team's grant does not let run `to` is named in
`refused`. `to` must be offered by the profile, its rule applied.

**Audit.** One `session.agent.set` row per moved session: who, `from`, `to`, `via` (`owner`,
`admin`, `bulk`) and `raised_to`. On a gitops plane both admin methods are allowed: they write a
session, not a resource a repository holds.

**Seeing it.** `admin.sessions.list` rows carry `agent` and `failed_reason` and take an `agent`
filter; `admin.bundle.preview` and `admin.bundle.publish` answer `stranded`, how many sessions
on the channel's profiles, erased ones aside, run as an agent the document does not offer
there. An open of a parked session is `forbidden` with `failed_reason`, `agent` and `agents`.

**The pod's report.** A woken tree whose log's last switch names an agent it no longer has runs
as the one the plane sent; the pod reports no switch then, which would put the gone agent back.

## Not chosen

- Keeping the pin: the version it names may not offer the agent, or be retired.
- Moving running sessions in bulk: their tree keeps the old agent until it sleeps.
- Any teammate moving it: it changes the session for everybody, as a raise does.

## If undone

A rename strands every session on the profile again, with the database as the only way back.
