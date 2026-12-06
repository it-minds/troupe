---
number: 1192
title: A computer's notifications start off, and nothing asks the browser or the system for permission until a person turns them on
date: 2026-12-06
status: accepted
issue: 1454
paths:
  - apps/troupe_core/lib/troupe/config/schema.ex
  - clients/gui/packages/client/src/notifications.ts
  - clients/gui/apps/desktop/src/notify.ts
  - clients/gui/apps/desktop/src/views/Notifications.tsx
gist: "ui.notifications unset is off (schema default false, NOTIFICATIONS_DEFAULT in @troupe/client); prepare reads the permission and asks nothing; choosing On, or an event on, asks while it is unanswered; notify.asked is gone; a kept true stays on; the line under the switch says each state"
---

Adds the default to 761, which made `ui.notifications` a key both clients share through the
daemon and never said what it is before a person chooses.

- **Unset is off.** The daemon's key table says `false`, and the desktop app's fallback is
  the one constant in `@troupe/client` that the fake daemon serves too. Two places, because
  the daemon's table is Elixir and the app reads a value before any daemon has answered; a
  test in each holds it. A file or a window that already holds `true` stays on.
- **Nothing asks by itself.** The app reads what the browser or the system says and stops.
  Choosing **On** asks while the question is unanswered, and so does turning an event on
  under the switch, as before. The old one-time ask on the first click or key press, and
  `notify.asked` with it, is gone.
- **The page says where it stands** under the switch: nothing while off or allowed; not yet
  allowed, with how to be asked again (Off then On) or the browser's settings; refused, with
  where to change it; and a browser that cannot.

Not chosen: keeping it on and asking at start (a prompt out of nowhere, which a browser may
not show outside a gesture, left the switch saying On with nothing shown and no way to be
asked but Off then On); asking on the first visit to the page (still a prompt the person did
not ask for).

Undone, a fresh install says On before anything was allowed, and the only way to the prompt
is to turn it off and on again.
