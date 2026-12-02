---
number: 1144
title: A release's notes are a file, docs/releases/<version>.md, every entry under one of six tags; the clients carry them built in and say what is new once a version
date: 2026-12-02
status: accepted
paths:
  - docs/releases/*.md
  - clients/gui/packages/client/src/releaseNotes.ts
  - clients/gui/scripts/release-notes.ts
  - clients/gui/apps/desktop/src/views/ReleaseNotes.tsx
  - clients/gui/apps/console/src/views/ReleaseNotes.tsx
  - .github/workflows/release.yml
gist: Notes are docs/releases/<version>.md under New, Improved, Changed, Fixed, Security, Before you upgrade; generated into the client; VERSION needs its file; no network to read them
---

- **One file per release, in the repository**, written in the release's pull request from
  what the chunk's body said: front matter (`version`, `date`, `title`), one optional
  paragraph, then sections. It reads as it stands on GitHub and on the documentation site,
  and the release workflow puts it at the top of the release page. Not chosen: one
  `CHANGELOG.md`, which two release branches both edit and which passes the size a page
  is held to within a year; or the release page alone, which no client can read offline.
- **Six tags, a closed set, each a section's heading**: New, Improved, Changed, Fixed,
  Security, Before you upgrade. They answer what a reader asks of a release, in the order
  they ask it: what can I do now, what got better, what must I relearn, is my bug gone, was
  I exposed, what do I do before upgrading. Keep a Changelog's Added, Changed, Fixed and
  Security are four of them under plainer words; its Deprecated and Removed are folded
  into Changed, since a product people use, unlike a library, has few of either. Improved
  is apart from Changed because "better, nothing to learn" and "different, look again" are
  the two things people most want told apart. Before you upgrade is the administrator's:
  migrations, CRDs, grants, client order. Not chosen: commit types (`feat`, `fix`, `chore`),
  which say how the code changed and not what the reader got; or free tags, which no
  chip can be drawn for.
- **What nobody using or running Troupe can see is not an entry**: tests, CI, refactors.
  It stays in the pull requests.
- **An entry is a bold headline saying what is now true, then a sentence or two**, with
  its issues last, `(#1234)`. Inline Markdown only: bold, emphasis, code, links.
- **The clients carry the notes built in**, generated from the files into
  `releaseNotes.data.ts` (`pnpm release-notes`), because the image builds from
  `clients/gui` alone and "What's new" must need no network. The check
  (`pnpm release-notes:check`, and the client's own suite) fails a file that does not
  parse, an entry under no tag, a stale generated file, and a `VERSION` with no notes,
  which is what holds a release's pull request to writing them.
- **What's new is said once a version, per install**: the version whose notes an install
  last saw is kept on it, and a build with notes it has not seen says so until they are
  opened or dismissed. An install that kept nothing is told once too. A build shows its own
  release and the ones before it, never a later one.
- **A tag's chip wears a status's colours, glyph and word first**: New the outline the
  design already marks news with, Improved `private`, Changed `offline`, Fixed `allowed`,
  Security `denied`, Before you upgrade `queued`. No colour is added, and none is the
  reserved one, which means only "waiting for you".

Undone, the notes go back to a pull request's body nobody can read from the app, or a tag
appears that no client draws.
