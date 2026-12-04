---
number: 1174
title: The desktop's connection rows open a panel of the connection's details, beside the rail, with that side's actions at its foot
date: 2026-12-04
status: accepted
issue: 1201
paths:
  - clients/gui/apps/desktop/src/views/Connection.tsx
  - clients/gui/apps/desktop/src/views/Rail.tsx
  - clients/gui/apps/desktop/src/App.tsx
  - clients/gui/apps/desktop/src/hooks.ts
  - clients/gui/apps/desktop/src/updates.ts
  - clients/gui/packages/client/src/update.ts
  - clients/gui/apps/desktop/src/styles.css
symbols:
  - LocalConnection
  - PlaneConnection
gist: "A connection row opens a panel beside the rail: the row's dot and word, then facts label then value (this computer: version, address, runs as, when this window reached it, last error in full; platform: address, version, signed in as, teams, token's end, last failed ask in full), then the side's existing actions; nothing new is fetched; narrows 1100's rows-open-a-page"
---

Issue #1201. Decision 1100 had each connection row open a page (This computer; the sign-in
while offline), and said a view of the connection itself was a later issue. Nothing showed
which daemon version answered, which plane the app was signed in to and as whom, since when,
or why a side was down in more than the row's title. This narrows 1100's "the rows open a
page"; the rest of 1100 stands.

- **A panel beside the rail.** The dialog the app already has (the one scrim, the hard
  shadow, Escape and a click outside close it, the focus back to the row), standing at the
  rail's foot beside the rows and sliding in from the rail; on a phone, where the rows are in
  the menu's sheet, it stands where any dialog does. Its head repeats the row's dot and word,
  so it reads as the row opened, with Close, which has the focus first: never an action.
- **The facts, label then value.** This computer: Version (the daemon's `initialize`),
  Reached at, Runs as (the linked account, or the login the daemon admitted), Reached (when
  this window's socket last opened, relative, the time on hover), and while it is not running
  the last error in full or, with none, why. Platform: Address, Version (the plane's
  `initialize`, which the app already sends for the version policy), Signed in as (name and
  subject), Teams, Token ends (relative, the time on hover), and the list's last failed ask in
  full while reconnecting, or why while offline. A fact the app does not hold is not drawn.
- **The actions that existed.** This computer: Disconnect, Find it and start it (where the
  shell can), Open This computer. Platform: Sign in (offline: the sign-in, which asks again),
  Sign out, Turn on Local only. One that leaves the panel's side shuts it first.

Not chosen: a page of its own (the row would leave the screen the person was on); asking
the daemon or plane anything new (the daemon does not say when it started, so the panel says
when this window reached it and calls it that). Undone, the rows go back to opening a page,
and the daemon's and plane's versions and the token's end are shown nowhere in the app.
