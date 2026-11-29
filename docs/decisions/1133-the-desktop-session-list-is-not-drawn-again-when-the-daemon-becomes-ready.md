---
number: 1133
title: "The desktop's session list is not drawn again, and says nothing, when this computer's daemon links or its socket opens again after the list was entered: its rows are the fleet's, read live"
date: 2026-11-29
status: accepted
issue: 1294
paths:
  - clients/gui/apps/desktop/src/App.tsx
symbols:
  - DaemonReady
gist: "Daemon ready after the session list opened: no remount and no banner on the list (its rows are App's fleet, read live); every other screen keeps 985"
---

Issue #1294. Narrows Decision 985 (and the part of Decision 963 it kept) on the session
list alone, as Decision 975 did for the new-session screen.

Straight after sign-in the list is entered before the daemon is linked, and 985 drew it
again by itself once the link landed, or showed the banner with Refresh where something
was typed on it. The list asks the daemon nothing at its start: its rows are the fleet's,
which `App.tsx` holds above every screen and which follows the daemon by its own poll and
socket. 963 already said so of the list ("a snapshot every screen reads live"). So the
remount asked nothing again and only lost what the person was doing on the list: a row's
⋯ opened in the moment before the link closed under them, and an item pressed in it
reached nothing. A Refresh offered over a typed search changed nothing either.

- **The list: nothing.** When the daemon links or its socket opens again while the list
  is on show, the list is not remounted and no banner is drawn, draft or not. An open ⋯,
  a typed search, the filters and the archived view stay as they were.
- **Every other screen: as 985 has it.** A screen that asks the daemon at its start is
  drawn again by itself with nothing typed, and shows the banner with a draft or on a
  session. The new-session screen, Memory and Artifacts keep their exemptions.
- **Not chosen.** Keeping the remount and having the tests wait it out: a person can open
  a row's ⋯ in that moment too, and the remount buys the list nothing. Counting an open
  menu as a draft, so the banner showed instead: a Refresh on the list would change
  nothing, which is the banner 963 refused to say.

**What breaks if undone.** The list is remounted once per launch shortly after sign-in,
and anything a person or a test does on it in that moment is lost; the desktop's
row-menu tests then drop their click about one run in ten.
