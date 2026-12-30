---
number: 1293
title: The transcript's middle level lists a turn's steps, each shut to its head, and the desktop app's head button and a turn's strip go round the three levels
date: 2026-12-30
status: accepted
issue: 1654
supersedes: [877]
paths:
  - clients/gui/apps/desktop/src/frames.ts
  - clients/gui/apps/desktop/src/views/Frames.tsx
  - clients/gui/apps/desktop/src/views/Session.tsx
  - apps/troupe_core/lib/troupe/config/schema.ex
  - apps/troupe_core/lib/troupe/commands.ex
symbols:
  - nextDetail
  - useDetail
  - ToolFrame
gist: "transcript.detail tools = every step one shut line (failed, refused open); head button and strip cycle quiet, tools, everything"
---

The three levels were all shut, tool results open, and everything open, and the button in the
session's head went between the first and the last. A reader who wanted to see what an agent did,
step by step, got every result with it.

- **`tools` lists the steps.** Each is the head it had: the mark, the tool, its target, the
  outcome, the time. A click opens one.
- **It replaces the old middle level.** A fourth level was considered. What the old one drew is a
  click away for one step and one level away for all of them, and three levels are what one button
  can go round without a menu.
- **The word stays `tools`.** It is in people's configuration files and in `/detail`, and it still
  names what the level shows.
- **The button and the strip go to the next level.** The button for the session, the strip for its
  own turn. A level chosen for the session puts every turn on it, so what the button says is true
  of the whole transcript.
- **What went wrong or waits stays open.** A failed or refused step, an approval, a question and
  what follows a budget stop are open at every level: a list of shut lines would hide the one line
  the reader came for.
- **A tool's view stands outside its step**, since it is what the call was made to show.

Supersedes Decision 877 in part: a strip that opened a turn to everything, and a switch with two
states. Its frames, the per-session choice and the configured default stand, as does Decision 986's
layout and Decision 1021's fold of a session's own notes.
