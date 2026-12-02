---
number: 1148
title: Platform news is a message with a window, written by a platform admin for everybody, put away per person on the plane, and operational rather than configuration
date: 2026-12-02
status: accepted
paths:
  - apps/troupe_plane/lib/troupe/plane/news.ex
  - apps/troupe_plane/lib/troupe/plane/news/*.ex
  - apps/troupe_plane/lib/troupe/plane/remote/watch.ex
  - clients/gui/packages/client/src/news.ts
  - clients/gui/apps/desktop/src/news.ts
  - clients/gui/apps/desktop/src/views/Notices.tsx
  - clients/gui/apps/console/src/views/News.tsx
gist: News goes to everybody, state comes from show_from/retire_at and is never stored, a dismissal is the person's on the plane, gitops does not refuse it, important never takes focus from typing
---

- **A message has a window, and its state is worked out, never stored.** `show_from` (now
  where none is given) and `retire_at` (none: until somebody retires it) make it
  `scheduled`, `showing` or `retired` at any moment. Retiring is setting `retire_at` to
  now, so it is undone by an edit. Not chosen: a stored state and a job that flips it,
  which is a second truth beside the two times.
- **It goes to everybody.** No team or person is aimed at in this slice: the table has no
  audience column, and adding one later narrows who a row shows to without changing what
  a row is. Writing, listing and retiring are a platform admin's, since a message reaches
  the whole organisation; a team admin has none of the three.
- **A dismissal is the person's, kept on the plane** (`news_dismissals`), so a message read
  on one machine stays read on the next. An administrator sees how many people put a
  message away and never who. Not chosen: keeping it in each install, where a message
  comes back on every machine.
- **Operational, not configuration.** A message is written while the plane runs, for a
  time, by a person; no repository holds it, and a plane in gitops mode writes it as a
  direct one does. It is audited as `news.put` and `news.retire` with its title, tone,
  window and its body's size, never its text.
- **A change is told on the watch, a time passing is not.** `news.changed` carries what
  shows to the person now, to every watch when a message is written, changed or retired
  and to the person's own when they dismiss one. Nothing is sent when `show_from` comes
  or `retire_at` passes: `me.news` answers `next_at`, a client asks again then, and holds
  each message to its `retire_at`. Not chosen: a timer on the plane per message per
  replica, or a client polling.
- **A client of a plane without `news` in `initialize` asks nothing.**
- **In the desktop app `info` is a card at the corner and `important` a dialog**, one at
  a time with a count. Dismiss is the plane's; Later, and Escape on the dialog, puts a
  message off until the app starts again and tells the plane nothing. A message that
  arrives while the person types does not take the focus: the design's rule that an
  arriving event never moves it holds here too. Neither wears the reserved colour, since
  nothing waits on the person.

Left open: aiming a message at a team; the terminal client, which shows no news; a
message's translations; seeing who has not read an important one.

Undone, news either becomes configuration a gitops plane refuses to take from its
console, comes back on every machine a person signs in on, or shows past its end to
whoever had the app open when the time came.
