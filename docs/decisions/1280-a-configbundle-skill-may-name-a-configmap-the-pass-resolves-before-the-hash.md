---
number: 1280
title: A ConfigBundle's skill may name a ConfigMap in place of its files, which the plane's pass reads on every pass and resolves before the hash is taken
date: 2026-12-29
status: accepted
issue: 1481
supersedes: [1101]
paths:
  - apps/troupe_plane/lib/troupe/plane/gitops/skill_sources.ex
  - apps/troupe_plane/lib/troupe/plane/gitops/bundles.ex
  - apps/troupe_plane/lib/troupe/plane/fleet/bundle_hold.ex
  - apps/troupe_protocol/lib/troupe/protocol/bundle.ex
  - charts/troupe/crds/configbundle.yaml
  - charts/troupe/templates/plane-rbac.yaml
symbols:
  - Troupe.Plane.Gitops.SkillSources.resolve/2
gist: "from {configMap, items} resolved each pass before check and hash; version stays inline; hold keeps names + resourceVersions; get only on configmaps; never in admin.bundle.publish"
---

Issue #1481. Supersedes one part of Decision 1101, "spec the bundle document verbatim" and its
"Not chosen: files by reference". The rest of 1101 holds, and so does Decision 125: a version is
one inline document that never changes.

**The reference is the resource's.** A skill entry may say `from: {configMap: <name>}` in place of
`files`. The pass reads the ConfigMap in the plane's namespace, puts its `data` in as the files,
takes `description` and `agents` from `SKILL.md`'s frontmatter where the entry lacks them, and
hands the resolved document to the checks and to `Bundles.follow/3`. A pod never sees a reference.
`items` gives a key a path, since a ConfigMap's key cannot hold a slash.

**Read on every pass.** The resource's generation does not move when a ConfigMap does. The hold
keeps each ConfigMap's name and `resourceVersion` beside the generation, and the check is skipped
only where all of them are what they were. The hash alone decides a publish.

**What 1101 objected to.** The hash now follows a second object, so the file in the repository no
longer has the version's hash: `admin.bundle.channels` and the console name the ConfigMaps
instead. The Role gains `get` on ConfigMaps in the plane's namespace, in gitops mode only.

**Half an applied commit.** kustomize's hash suffix makes a changed skill a new ConfigMap that the
resource names in the same commit, so a half applied one resolves to the version before or is
refused. The docs' example is built that way.

## Not chosen

- A watch on the ConfigMaps: a second mechanism to save part of a fifteen second tick, and it
  needs `list` and `watch` on every ConfigMap in the namespace.
- The names on the resource's status: the plane writes nothing on a `ConfigBundle`.
- References in `admin.bundle.publish`: a person's publish would depend on what the cluster holds.
- `from` on an agent's definition: a definition is one text and fits inline.

## If undone

A repository that keeps skills as directories needs a script to paste them into the resource.
Compared by generation alone, an edited ConfigMap is never published.
