---
number: 1282
title: A skill's files that are not text are assets, base64 in the document and bytes on the pod, counted against the bundle's 4 MiB and never against the skill's 512 KiB
date: 2026-12-29
status: accepted
issue: 1484
paths:
  - apps/troupe_protocol/lib/troupe/protocol/bundle.ex
  - apps/troupe_plane/lib/troupe/plane/gitops/skill_sources.ex
  - apps/troupe_core/lib/troupe/skills.ex
symbols:
  - Troupe.Protocol.Bundle.materialize/3
gist: "skill assets {path: base64} beside files; from binaryData; 512 KiB is files only, assets count in the 4 MiB document; model told path, size and shell path, never bytes"
---

Issue #1484. Narrows Decision 1280, which refused `binaryData`. Decisions 977 and 980 hold.

**A key of its own.** A skill may carry `assets`, a map of path to base64, beside `files`. A
worker from before it ignores a skill's unknown keys and loads the version without them. The same
content in `files` would pass as text, count against the skill's limit and land on disk as base64.
A path is in one of the two and follows the same rules.

**One limit for the bundle.** The 512 KiB a skill may be is there because a model reads it, so it
stays on `files`. Assets count against the document's 4 MiB, about 3 MiB of raw bytes. Pods in use
refuse a larger document, and the plane's HTTP body limit is the same number.

**On the pod** an asset is written beside `SKILL.md`, under the read-only skills mount.

**What the model is told** is the path, the size and the path a shell command can open, since the
shell has no `skills:/`. The bytes never enter the conversation.

## Not chosen

- Any value in `files` that is not UTF-8: JSON cannot carry it.
- Assets in the object store, by hash: a version would be more than the one document its hash
  names, and a pod's fetch would need a second grant.
- A higher limit now: every pod must run a release that takes it before a bundle may use it.

## If undone

One template over the limit blocks its whole skill, and what does fit reaches the model as base64.
