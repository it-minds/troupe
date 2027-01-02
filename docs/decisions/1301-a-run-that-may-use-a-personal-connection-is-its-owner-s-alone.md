---
number: 1301
title: "A run that may use a personal connection is its owner's alone, and no administrator can let anybody in"
date: 2027-01-02
status: accepted
issue: 1679
paths:
  - apps/troupe_plane/lib/troupe/plane/triggers.ex
  - apps/troupe_plane/lib/troupe/plane/triggers/own.ex
  - apps/troupe_plane/lib/troupe/plane/sessions/session.ex
  - apps/troupe_plane/lib/troupe/plane/harness.ex
  - apps/troupe_plane/lib/troupe/plane/control/connection.ex
symbols:
  - Troupe.Plane.Sessions.Session
gist: "sessions.private_to = the owner where the revision names connections; inherited by rerun, spawn, fork; grant, invite, share, visibility refused"
---

Decision 1131 gave every own trigger's runs to the team. A run that reads its person's mail
holds that mail in its transcript and its files.

- **`sessions.private_to` names the one person.** The plane sets it when a run's revision names a
  connection, whether or not the yes is in force, so that a run's readers do not depend on when
  the yes was given. No client can set it.
- **Nobody else is let in.** Grant, invitation, link and visibility are refused to everybody,
  team and platform administrators included, who could otherwise let themselves into a private
  session of their team. `private` alone did not say that.
- **What comes from it has it too.** A rerun starting on its files, a spawned session and a fork
  inherit it, because the files carry what was read.
- **A new artifact of such a run is private and its person's.** A principal owns what a run
  publishes and its person reaches it only through a team's readers, so a new one is handed to
  them to share by hand. A new version of one they already share goes to its readers.
- **Administrators keep the record:** that it ran, its state, its cost and whether it was read.

Runs from before keep their readers. A trigger without connections is as 1131 has it, and the
rest of that decision stands.

**Not chosen:** private unless the owner shares, because a link once made outlives the thought;
marking the run sensitive, which an administrator can approve sharing of.

**Undone,** a team reads whatever its members' triggers read with their own credentials.
