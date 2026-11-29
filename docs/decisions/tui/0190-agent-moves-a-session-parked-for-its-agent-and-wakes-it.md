---
number: 190
title: "/agent moves a plane session parked for agent_not_here to an agent its profile offers and wakes it as that agent; alone it lists them; HQ's row and the agents screen say its agent is gone"
date: 2026-11-29
status: accepted
issue: 1296
paths:
  - clients/tui/lib/troupe/client/parked.ex
  - clients/tui/lib/troupe/client/remote.ex
  - clients/tui/lib/troupe/remote/worker.ex
  - clients/tui/lib/troupe/ui/tui/server.ex
  - clients/tui/lib/troupe/ui/hq.ex
  - clients/tui/lib/troupe/ui/tui/agents.ex
  - clients/tui/lib/troupe/ui/tui/agent_chooser.ex
gist: "/agent [name], plane only: alone = 'its agent X is no longer offered; move it to: a, b' (profiles.list for the team); NAME = session.agent.set then session.open activate, 'moved to NAME; waking'; plane words for invalid_params; owner-only forbidden; HQ [parked: its agent is gone]; agents screen title"
---

Root Decision 1127 lets a session parked read-only because its profile stopped offering its
agent be moved to one the profile offers, by its owner. The desktop app has a button for
each agent; the terminal had nothing, and an open of the session only showed the refusal.

- **`/agent [name]`**, for a session on the plane. The terminal knows the session is parked
  from the plane's row (`session.get`: `read_only` with `failed_reason: agent_not_here`),
  not from a refusal it provokes. Alone it says "its agent X is no longer offered; move it
  to: a, b", the agents `profiles.list` gives the session's team for its profile. With a
  name it calls `session.agent.set`, then wakes the session as that agent (`session.open`
  with `activate`, which the worker's read-only state would otherwise refuse unasked) and
  says "moved to NAME; waking", or that it waits for a place.
- **The plane's words stand.** A name the profile does not offer is `invalid_params` with
  the plane's sentence naming the agents there are; anyone but the owner is told that only
  the owner moves it; a session not parked so says there is nothing to move. A move that
  went through but whose wake was refused says both.
- **HQ's row** for such a session says "[parked: its agent is gone]" before its title, as
  the desktop's list does; **the agents screen** says its agent is gone in the title of the
  list, since the agent is no longer one of its rows.
- **Where it lives.** `/agent` is a terminal command (availability `tui`, needing a plane),
  not a desktop one, which moves a session with buttons.

## Not chosen

- Teaching `Tab`'s agent switch to move a parked session: the switch changes the agent of a
  session that runs; a parked one has no turn to switch from.
- Provoking the wake's refusal to learn the offered agents: a wake of a session that is not
  parked would wake it.
- A local session: its agents are files on this computer and the daemon never parks one.

## If undone

An owner who opens a parked session in the terminal reads that it is read-only and has to go
to the desktop app or the console to move it.
