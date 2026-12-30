---
number: 195
title: At the transcript's middle level a step is its head line alone, and Ctrl-T in a session's window goes round the three levels
date: 2026-12-30
status: accepted
issue: 1654
supersedes: [161]
paths:
  - clients/tui/lib/troupe/ui/tui/model.ex
  - clients/tui/lib/troupe/ui/tui/server.ex
  - clients/tui/lib/troupe/settings.ex
symbols:
  - Troupe.UI.TUI.Model.next_detail/1
gist: "detail tools = one head line per step (failed and refused keep their result); Ctrl-T cycles quiet, tools, everything for this screen; e unchanged"
---

The root log's Decision 1293 makes the middle level a list of steps, each shut. This is what the
terminal does with it.

- **A step is one line.** At `tools` a call is its head: mark, tool, target, outcome, time. A failed
  or refused call keeps its result under it, cut as before.
- **No step opens by itself.** The transcript has no cursor on an entry, and adding one would take
  the arrow keys from the scroll and the agent switch. `e` opens the turn in view with everything
  in it, and closes it again.
- **Ctrl-T goes to the next level**, for this screen, as `/detail` with a level does. A plain letter
  would work only with an empty box, and changing how much is drawn is wanted most while a reply is
  being typed. Ctrl with Alt types characters on many keyboards, so no key uses the two.
- **The reader's place is kept.** The entry at the top of the view stays there when the level
  changes, as it does for `e`; a view that follows the end goes on following it.
- **The border's hint does not name the key.** The widest tier is full. The notice of `/detail` and
  the documentation name it.

Supersedes TUI Decision 161 in part: its middle level drew each result, cut. Its frames, its strip,
`e` and what is never shut stand.
