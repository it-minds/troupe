---
number: 1170
title: The browser build installs as an app that starts offline from a worker registered at the first load, offers its own install, and counts the sessions waiting on its icon
date: 2026-12-04
status: accepted
issue: 1420
paths:
  - clients/gui/apps/desktop/public/sw.js
  - clients/gui/apps/desktop/src/push.ts
  - clients/gui/apps/desktop/src/badge.ts
  - clients/gui/apps/desktop/src/install.ts
  - clients/gui/apps/desktop/src/views/Install.tsx
  - clients/gui/apps/desktop/src/theme.ts
  - clients/gui/apps/desktop/src/views/SignIn.tsx
  - clients/gui/apps/desktop/vite.config.ts
gist: sw.js registered on every secure load of the browser build (not only at push on); shell cache troupe-shell-<release> (page, manifest, icons) for top-level navigations network-first, older releases' dropped on activate, nothing else cached; offline start says "Troupe needs your platform" with Try again; install card on Notifications (prompt, iOS steps, installed); app badge = sessions waiting, worker's = waiting notifications while no window is open; theme-color = bg.panel; none in the shell
---

- **The worker is there from the first load**, in a browser over a secure origin, at the app's
  base, whether push is on or not. Narrows 1143, which registered it only when a person turned
  push on: push itself is unchanged, a person still turns it on, and the worker being there
  sends nothing.
- **An app shell, and only that.** On install the page, the manifest and the icons go into
  `troupe-shell-<release>`, the release written into the worker at build time, so a new
  release is a new worker and its activation drops every other `troupe-shell-*` cache. A
  top-level navigation asks the network first and takes the cached page only when the network
  does not answer; frames, hashed assets and every call pass untouched. Started that way and
  signed out, the page says "Troupe needs your platform, and this device is offline." with Try
  again, not the sentence for a plane that is down or a mistyped address.
- **The install card** on Notifications, above With the app closed, titled by the device: an
  Install Troupe button where the browser offered (`beforeinstallprompt`, heard from the
  start), Safari's two steps on iOS, "Installed on this device." in the installed app, and no
  card anywhere else.
- **The icon's badge is the count of sessions waiting for the person**, the rail's number, set
  by the open app and cleared at none and at sign-out; the worker sets it from its waiting
  notifications, one per session, as a waiting push is shown and only while no window is open.
- **`theme-color` follows the theme**: the app's top surface, `bg.panel`, as the document has
  it, at the start and on every change; the manifest's colour is the first paint's.
- A waiting push opens `#/session/<id>`, the session's one address, where its open asks are
  held in view. None of this is in the desktop shell.

Not chosen: caching hashed assets in the worker (the server holds them for a year and a second
copy only goes stale); an offline page of its own (two pages to keep saying one thing); a
`#/session/<id>/ask` address (the session already shows its ask); a badge from the worker
while the app is open (its list knows of asks answered elsewhere).

Undone, an installed app with push off shows the browser's offline error and offers no install
where the browser wants a worker first; or a release's worker keeps serving the last release's
page; or the icon says nothing of what waits.
