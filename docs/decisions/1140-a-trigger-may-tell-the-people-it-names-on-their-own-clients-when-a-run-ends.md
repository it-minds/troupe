---
number: 1140
title: A trigger may tell the people it names on their own clients when a run ends, over their watch, off unless asked
date: 2026-11-30
status: accepted
issue: 1312
paths:
  - apps/troupe_plane/lib/troupe/plane/triggers.ex
  - apps/troupe_plane/lib/troupe/plane/triggers/notify.ex
  - apps/troupe_plane/lib/troupe/plane/triggers/own.ex
  - apps/troupe_plane/lib/troupe/plane/remote/watch.ex
  - clients/gui/packages/client/src/remote.ts
  - clients/gui/apps/desktop/src/notify.ts
gist: notify_on_end (default false, read from the trigger now) sends trigger.run_ended to the run revision's notify people on their watch; never principals, never content
---

- **A flag beside `notify`, not a new list.** `notify_on_end` (boolean, `false` where
  absent) says the people in `notify` are told when a run ends. They are the ones each run
  lets in as collaborators, so the notification always leads to a session they may open.
  A second list of whom to tell could name somebody who cannot open the run.
- **Off unless asked.** A trigger from before it told nobody, and a nightly run that
  announces itself every morning is noise to anyone who did not ask for it. An own
  trigger's form leaves it unticked.
- **Read from the trigger now, told to the run's revision's people.** Whether to tell is
  where somebody wants to be told today, as `notify_url` is, so it stays off the revision
  and its hash. Whom to tell is the run's frozen `notify`, less removed owners, since that
  is who was let in to that session.
- **Over the person's watch (`/v1/relay/watch`), as `trigger.run_ended`.** The socket the
  desktop app already holds, the shape `artifacts.changed` set: told once, as it happens,
  lifecycle only (run, session, team, trigger, state, reasons, the pull request's link),
  never what the session said. A principal has no watch and is told nothing. A person
  with no client open is not queued anything: the run is in their list and the review
  queue.
- **Not chosen: e-mail or chat.** The plane sends no mail and holds no chat credentials;
  `notify_url` already reaches somebody else's system.
- **The desktop app shows it** through the notification path a session's news takes,
  titled with the trigger, once per run and ending, leading to the session; not while that
  session is on screen and the window in front, where its own events speak.
- **A client sends `notify_on_end` on a new own trigger only when ticked**, so a plane from
  before it still takes the rest of the put.

Undone, a person who asked to hear of a run hears nothing unless they happen to have its
session open, which is what #1312 reported.
