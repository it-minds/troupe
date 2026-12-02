---
number: 1145
title: A person chooses what they are told of, event by kind of channel; the plane keeps the choice for its events, each computer for its daemon's, and a choice only takes away
date: 2026-12-02
status: accepted
issue: 1329
paths:
  - apps/troupe_plane/lib/troupe/plane/notifications.ex
  - apps/troupe_plane/lib/troupe/plane/notifications/preference.ex
  - apps/troupe_plane/lib/troupe/plane/triggers/notify.ex
  - apps/troupe_plane/lib/troupe/plane/remote/watch.ex
  - clients/gui/packages/client/src/notifications.ts
  - clients/gui/apps/desktop/src/notify.ts
  - clients/gui/apps/desktop/src/views/Notifications.tsx
gist: me.notifications is five events by app/push, on by default; Notify.tell drops who turned a run off, never adds; daemon events stay per computer; no e-mail or chat kind
---

- **The trigger's author offers, the person decides.** `notify_on_end` stays the author's
  statement that the people in `notify` may be told (Decision 1140). A person's own choice
  says whether they are, for themselves alone: `Notify.tell/3` leaves out who turned the
  event off and tells the others as before. A choice never adds anybody, so no trigger
  tells a person it does not name. Not chosen: the choice replacing the flag, which would
  let a person subscribe to runs whose sessions they may not open.
- **The plane's events go by the plane's choices, this computer's daemon's by this
  computer's**, in the same shape and under the same event names. The plane keeps a
  person's in `notification_preferences` (`me.notifications`, `me.notifications.set`,
  `initialize` says `notifications`) and tells their open clients of a change
  (`notifications.changed`), so the choice is the same in every client they sign in to. A
  session on a person's own computer needs no sign-in to be heard, so its choices stay in
  that install. Not chosen: an install registering itself as a device on the plane.
- **The first events are the five a client already told of, each on until turned off**:
  `waiting`, `turn_ended`, `loop_stopped`, `run_ended` and `run_failed`, a failed run a row
  of its own. A pair with no row is on, so a person who chose nothing, and everybody on a
  plane rolled back to before the table, is told as before.
- **The kinds are a closed list of the channels there are**: `app`, a client open on the
  person's watch, and `push`, a browser told with the app closed (Decision 1143). The plane
  honours both for a run's ending. The other three events the plane does not send: a
  client says them of the sessions it reads, by the same answer.
- **This computer's own switch stays** (`ui.notifications`): whether it shows notifications
  at all, above both sets of rows, since the OS or the browser has a say there and a
  machine switched off before stays silent. A plane from before the methods keeps no
  choices, and its news goes by this computer's rows.
- **What a notification carries is unchanged**: lifecycle only, never what a session said.

Left open, for #1329's later slices: the Web Push switch and a person's devices under the
same choices (the page offers no `push` column yet; Your triggers keeps its switch); the
console's page and a test send; the shape of a channel a plugin could provide, with #654;
e-mail and chat; quiet hours; organisation defaults; the terminal client.

Undone, a person named by a trigger hears of every run or of none, in each install
separately, or a choice made to hear less becomes a way to be told of runs one was not
let in to.
