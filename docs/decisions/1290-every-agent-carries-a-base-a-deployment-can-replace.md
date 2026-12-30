---
number: 1290
title: "Every agent carries Troupe's base instruction, a deployment replaces it whole with instructions.base, and the task list is offered from the first call"
date: 2026-12-30
status: accepted
issue: 1655
supersedes: [793, 867, 956]
paths:
  - apps/troupe_core/priv/instructions/base.md
  - apps/troupe_core/lib/troupe/instructions/harness.ex
  - apps/troupe_core/lib/troupe/agent/server.ex
  - apps/troupe_core/lib/troupe/tools.ex
  - apps/troupe_core/lib/troupe/config/schema.ex
  - apps/troupe_protocol/lib/troupe/protocol/bundle.ex
  - apps/troupe_plane/lib/troupe/plane/bundles/effective.ex
  - apps/troupe_plane/lib/troupe/plane/harness.ex
symbols:
  - Troupe.Instructions.Harness.base/2
gist: "Base goes to every agent, subagents too; instructions.base replaces it, empty is none, absent is shipped; bundle over config; todo_write from call 1"
---

Issue #1655. People write their own agents, and those never heard how Troupe hands out work.

**Every agent has it.** The harness layer of 956 holds a base: where a file goes, then how work
is done. A subagent has it too, without the lines on what is open in the session. 956 left
subagents out so that a child would not ask where its work goes; the base now says it does not.
The layer stays where 956 and 863 put it, so the system prompt is the same all session.

**The agent's own words decide.** They come before the base in the prompt, so position does not
settle it. A fixed line in front of any base says so, a deployment's included.

**A deployment replaces it.** `instructions.base` set is the whole text, empty is none, absent is
Troupe's. The organisation's memory is where a deployment adds. The session's bundle wins over
the config: on a pod it is the deployment's word, and a laptop's session has none. In a chain of
bundles the organisation's is kept unless a nearer one says `override: true`, as for a skill.
Signed-in laptops get the organisation's as a default, below the person's own file.

**The task list from the first call.** This ends 793's gate, and 867's word that the gate stays
for models that do not bind their thinking. The base tells an agent to start a list with its
first call, and a tool it lacks for ten calls makes that false. The cost is known: a model that
writes a list whenever it may spends calls on one for a small task, four in 793's example. The
tools no longer change in a long turn, so the cache holds across the tenth call.

## Not chosen

- Adding to the shipped text: a deployment could not take a sentence of it back.
- The memory as the carrier: it moves during a session and is off for a machine with no plane.
- A setting on the plane: a second place to publish what a bundle already carries.
- The base inside each shipped agent: a person's own agent would still lack it.

## If undone

A custom agent does large work alone and in one line. Without the fixed line an agent told not to
delegate has two instructions that disagree. Without `base` in the log nobody can tell which text
a turn ran under.
