---
number: 1162
title: A session's lifecycle event is told to everyone who may read the session, each under their own choices
date: 2026-12-04
status: accepted
issue: 1366
paths:
  - apps/troupe_plane/lib/troupe/plane/notifications/events.ex
  - apps/troupe_plane/lib/troupe/plane/sessions.ex
gist: waiting, turn_ended and loop_stopped go to Sessions.readers (owner, ACL, team members where the session is given to the team), one delivery per person and instance, never a principal
---

A pod's `session.lifecycle` report was told to the session's owner alone (1149), and the
apps stopped deriving that news for themselves, so the other person in a session two people
share heard nothing of a question waiting for them.

- **Who is told**: everyone `Sessions.readers/1` names: the owner, every subject on the
  session's ACL (collaborators, viewers, those who joined), and, where the session is given
  to its team, the team's members through its links, once each. It is the set the session
  listing shows the session to. A service principal is never told. Narrows 1149's "the
  plane tells the session's owner".
- **How**: the payload is the same for each person; each is told on the instances they
  chose, one recorded delivery per person and instance, under their own preferences and the
  same occurrence `id`, so a pod reporting twice still tells nobody twice.
- **Not chosen**: telling only people who have the session open (the plane cannot tell
  that of a person on another computer), and a separate per-session subscription (a second
  list of who cares, kept beside who may read).
- **If undone**: a session two people share is again silent for all but its owner, and the
  clients, which no longer derive the news, say nothing.
