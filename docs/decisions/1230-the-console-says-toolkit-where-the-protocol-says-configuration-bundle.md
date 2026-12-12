---
number: 1230
title: The console says toolkit where the protocol says configuration bundle, and nothing but the console's words changes
date: 2026-12-12
status: accepted
issue: 1565
paths:
  - clients/gui/apps/console/src/nav.ts
  - clients/gui/apps/console/src/views/*.tsx
  - docs/admin/console.md
symbols:
  - TOOLKIT_ABOUT
gist: "Console copy says Toolkits / toolkit / toolkit channel, one definition (TOOLKIT_ABOUT) on the menu entry and the page; ids, routes, admin.bundle.*, ConfigBundle, chart, audit actions, docs' API names and the desktop keep bundle"
---

Issue #1565. The console called the versioned content a profile's pods load a
"configuration bundle": the menu entry, the page titles, the profile page's sections and
its tables. The word says how the thing is stored, not what it holds, and administrators
mixed it up with the profile, the pod and the host.

**The console's word is toolkit.** Everywhere the console shows the thing to a person it
says "toolkit": the menu says **Toolkits**, the page is Toolkits with a channel's page under
it, the profile page says "toolkit channel" and "the toolkit its pods load", a pod's column
is Toolkit, and a version is "v3". One sentence defines it, `TOOLKIT_ABOUT` in `nav.ts`,
shown as the menu entry's tooltip and as the page's first line: "A toolkit: the agents,
skills and MCP servers a profile's pods load, published on a channel as versions."

**The boundary is the console's own words.** The area's id (`bundles`) and its route
(`#/bundles/<channel>/<version>`), the protocol methods (`admin.bundle.*`,
`session.bundle.raise`), the `ConfigBundle` resource, the chart's values, the plane's audit
actions (`bundle.publish`, `bundle.retire`, and the preview's `bundle/<channel>` title that
names them), the docs' API reference and the desktop app keep "bundle". A sentence the plane
writes and the console shows verbatim (Decision 993) keeps the plane's word until the plane
changes it; the client library's shared words (Decision 1040) are the desktop app's too and
stay. `docs/admin/console.md` says the two names are one thing.

Not chosen: renaming the protocol, the resource or the audit's actions with the word, which
would change every adopter's manifests and audit queries for a word on a screen; a
console-side rewrite of the plane's sentences, which Decision 993 forbids; keeping
"bundle" in the console beside "toolkit", which is the confusion the issue names.

Undone, the console would say two words for one thing, or the protocol would carry a
screen's word.
