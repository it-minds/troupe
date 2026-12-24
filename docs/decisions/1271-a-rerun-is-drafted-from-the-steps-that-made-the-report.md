---
number: 1271
title: A rerun is drafted from the steps that led to the publish, its terms allow the programs those steps ran, and the yes may start one run to check it
date: 2026-12-24
status: accepted
issue: 1623
supersedes: [1111]
paths:
  - apps/troupe_core/lib/troupe/session/proposals/trigger_rule.ex
  - apps/troupe_plane/lib/troupe/plane/proposals.ex
  - apps/troupe_plane/lib/troupe/plane/triggers/template.ex
  - clients/gui/packages/client/src/proposals.ts
  - clients/tui/lib/troupe/client/proposal.ex
gist: Draft = publishing turn back to its reads, then files and commands in order; allow = each program, max 20 steps and 16 rules; card says them; run_now on the yes
---

Issue #1623. Supersedes in part 1111: its draft named what the session read first, and its
terms allowed only the tools read from.

**The steps** are those of the turn that published, and of earlier turns back to the nearest
that read live data: from the first read on, the reads, the files written and the commands
that succeeded, in order. A command that only looked is left out. At most 8 reads and 20
steps, those nearest the publish kept, and the card counts what was left out.

**The terms** allow `publish_artifact`, each tool read from, each file written by its path, and
the first word of every command in a line, since a line runs unasked only when all of it may.
A program allowed is allowed whole: `node` runs any script. The card lists the programs and
says so before the yes.

**A line no rule covers** (a substitution, a here-document) is marked in the prompt. The run may
save it under `rerun/` and run the file.

**The profile still decides.** What it asks before or denies stops the card where a recorded
command matches it. A narrower rule no command matches does not, and holds in the run.

**The check.** `run_now` on the yes starts one ordinary run by the owner's hand. The trigger
stays on if that run cannot start. The card's line reads the run's record.

## Not chosen

- A model writing the prompt: a priced call at each publishing turn, and a draft nobody can
  trace to what was done.
- Allowing the exact commands: a date in an argument changes every week.
- `approvals: auto`: a run would approve what nobody was shown.
- Running once unasked: a run spends the owner's money.

## If undone

A long session's rerun reads its oldest pages and is refused at its own build. Its owner learns
that a week later.
