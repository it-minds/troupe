---
number: 1281
title: A plane setting names one channel composed under every profile's own, by the rules a child's is composed over its parent's
date: 2026-12-29
status: accepted
issue: 1484
supersedes: [910]
paths:
  - apps/troupe_plane/lib/troupe/plane/bundles/effective.ex
  - apps/troupe_plane/lib/troupe/plane/fleet/extends.ex
  - apps/troupe_plane/lib/troupe/plane/gitops/profiles.ex
  - apps/troupe_plane/lib/troupe/plane/settings.ex
  - apps/troupe_plane/lib/troupe/plane/bundles.ex
  - apps/troupe_plane/lib/troupe/plane/sessions.ex
  - apps/troupe_core/lib/troupe/skills.ex
symbols:
  - Troupe.Plane.Bundles.Effective.layers/2
  - Troupe.Plane.Bundles.Effective.channel_in_effect/2
gist: "organisation_channel: first layer of every profile, override as 910; every profile on profile:<name>; composed version numbered above its layers'; setting read past the cache; given_by on its skills"
---

Issue #1484. Supersedes one part of Decision 910: a chain on one channel has that channel's bundle
as it is only where no organisation channel is set, or it is that channel. The rest of 910 holds.

**One more layer, first.** The organisation's channel comes before the chain's, and an entry is
added or replaced by 910's rules, for every kind. Its `about` is left out, since that sentence is
one profile's. The profile keeps the channel it names in its spec; its row follows
`profile:<name>`, and one function, `channel_in_effect/2`, says which, for the admin's writes and
for the repository's pass alike.

**It moves with a publish.** A publish to the channel, or a change of the setting, composes every
profile again and publishes where the hash differs. The setting is read from the database each
time: a replica's five second cache would publish the old composition over the new one.

**Numbers go up.** A composed version is numbered above every channel it is made from. Clients and
the raise compare numbers, and a session on v12 of a channel must see v13 on the profile's own.

**A skill says where it came from.** Only the plane knows the layers, and a pod has one document,
so the plane writes `given_by: organisation` on each skill of that layer. `context.get` answers it.

## Not chosen

- A base profile every profile extends: extending also takes its model, egress and budget.
- A second document for the pod to load: two hashes to pin, raise and compare.
- A list of organisation channels: an order to explain, for what one channel does.
- A chart value: the setting is saved with a check that something is published there.
- A flag in the session's row in place of the numbering: clients in use would not read it.

## If undone

A house skill is pasted into every channel. Without the shared function the pass and the admin
move a profile between two channels every fifteen seconds. Without the numbering an owner is never
offered the first composed version.
