---
number: 1158
title: A session's tool and skill counts are a fact the harness folds into its checkpoint, every client counting on from there the same way, and the desktop backstage shows them in a Tools pane
date: 2026-12-03
status: accepted
issue: 1380
supersedes: [1094, 1095, 1129]
paths:
  - apps/troupe_core/lib/troupe/session/checkpoint.ex
  - apps/troupe_core/lib/troupe/skills.ex
  - apps/troupe_core/lib/troupe/tool.ex
  - apps/troupe_core/lib/troupe/agent/background.ex
  - clients/gui/packages/client/src/toolCounts.ts
  - clients/gui/packages/client/src/opening.ts
  - clients/gui/apps/desktop/src/views/Tools.tsx
  - clients/gui/apps/desktop/src/views/Session.tsx
symbols:
  - Troupe.Session.Checkpoint.fold/2
  - Troupe.Tool.Result.closed/4
  - countCall
  - Tools
gist: "checkpoint shape session/2: facts tools {name: {calls, failed}} + skills {name: n}, every agent's, one per tool_call_completed; closed (cancel/restart) = call, not failed; skill = completed.skill; client countCall on top; backstage Tools tab"
---

Issue #1380. Narrows Decision 1094 (the checkpoint's shape), 1095 (which shapes a client
reads) and 1129 (the backstage's panes).

- **Where the numbers come from.** `Troupe.Session.Checkpoint` folds `tools` (by the name
  the call gave, built-in, `mcp.<server>.<tool>`, a client's own: `calls`, `failed`) and
  `skills` (by skill: reads) from every agent's `tool_call_completed`. A call counts once,
  when it ends, so one a restart runs again counts once. Failed is `ok` false or
  `timed_out`; a call the harness ended itself carries `closed` (the reason, as `agent_done`
  says one) and is a call and no failure. A `skill` call that read one names it as `skill`
  on its `tool_call_completed`; a name it could not read counts under the tool alone.
- **The shape.** `session/2`. An absent count cannot be told from none, so the harness does
  not read `session/1`: a server never answers one as the checkpoint to start from, and a
  session's first wake after the upgrade folds its log from seq 1. The desktop app reads
  both; from a `session/1` (an older server) it counts from `through` on and says so.
- **Clients.** `@troupe/client`'s `countCall` folds each `tool_call_completed` after the
  checkpoint onto its facts, held to the same cases and the recorded logs as the harness.
- **Where.** A *Tools* tab beside Tasks and Files, not the session card: the card's rows
  are one-line facts, and a session's tools are a list of up to forty rows, most calls
  first, an MCP server's under its name, a failure count only where one failed, the skills
  read under their own heading, and a line saying the counts are the whole session's.

Not chosen: a client counting what its own view saw (wrong for one that attached late or
from a checkpoint, and two clients disagree); a harness method a client polls at attach
and at each `turn_ended` (a second answer beside the checkpoint, stale between polls); a
table on the plane (a pod's log is the session's record, and a local session has none);
reading `closed` calls as failures (a cancel would mark every tool it stopped).

If undone: a view says only the calls it saw, and a late view says too few.
