---
number: 1283
title: A rerun with no head starts from the newest files of the session it was turned on in, and the first run that publishes gives it a head
date: 2026-12-29
status: accepted
issue: 1634
supersedes: []
paths:
  - apps/troupe_plane/lib/troupe/plane/triggers/chain.ex
  - apps/troupe_plane/lib/troupe/plane/triggers/own.ex
  - apps/troupe_plane/lib/troupe/plane/triggers.ex
gist: No head = start from the yes's session (newest archive), empty only where it is erased or holds none; a publishing run sets the head
---

Issue #1634. Narrows 1270, under which a rerun turned on before there were heads started
empty on every run, and no run of it could give it one.

**The start.** A rerun with no head starts from the newest workspace archive of the session
its yes was said in, which the plane reads from the object store. It starts empty where that
session is erased or stored no files: it never had a chain, so losing it fails no run. A
listing that fails fails the run, which a retry runs again.

**The head.** A run of it that publishes gives it one when it sleeps, and from then on it is
a rerun like any other. Until then the sweep leaves that session alone as it does a head, and
the lists say the same session the next run will start from.

**A version or a sentence.** A rerun's run that ends well and published nothing is `done`
with `ended without publishing a version` on its record.

## Not chosen

- Only saying that it starts with no files, and leaving its owner to turn it on again.
- A column for a session's newest archive: the listing answers it, and only until the head.

## If undone

An old rerun keeps no history however many versions it publishes, and nothing says why.
