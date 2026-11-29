---
number: 1129
title: "The desktop session head's ⋯ opens and shuts the backstage, which leads with a session card of the menu's facts and actions as fact-and-action rows, is dragged from 380px to half the stage and kept, and from 560px stands the card and the panes side by side; the phone keeps its sheet"
date: 2026-11-29
status: accepted
issue: 1286
paths:
  - clients/gui/apps/desktop/src/views/Session.tsx
  - clients/gui/apps/desktop/src/styles.css
symbols:
  - Backstage
  - BackstageGrip
  - sessionRows
  - useBackstageOpen
  - useBackstageWidth
gist: "Head's ⋯ = the backstage's toggle, no menu, open/shut kept per app; backstage = session card (line, fold + scratchpad switches, Details → fact rows with their actions, steering) over the panes; left edge dragged 380px to 50%, kept; ≥560px two decks side by side, each scrolling; phone sheet unchanged"
---

Issue #1286. Narrows Decision 986, where the backstage was one item under ⋯ among a dozen,
and Decision 1064, where the fold was the menu's first item; the fold's meaning (quiet and
everything, `/detail`'s own per-session choice) stands. Chosen from four throwaway builds
tried against the fake plane: an actions bar, one scroll, a rail and stage, and this.

- **The button.** The head's ⋯ opens and shuts the backstage (`aria-pressed`,
  `aria-controls`); there is no popup. Beside the conversation it stays as the person last
  left it, in every session (`troupe.backstage.open`); on a phone it starts shut.
- **The session card,** on top: "This session", the cost, one line of what the head's tags
  do not say (whose it is, your part, kept at the top, archived, sensitive), the switches
  *Every turn's working open* and *Scratchpad*, and *Details and N actions* (a reader:
  *Details*), which opens it in place into rows: Name · Rename; Owner; You; Opens · Give it
  to … / Only me again; Lasts · the two other lifespans; In the list · Keep at the top / Let
  go; Sensitive · Make it sensitive, and once it is, since when and by what with no action;
  Archived · Archive / Unarchive; Agent · About the agent; Cost so far; Started;
  Configuration with Update; Invited; Session; steering at its foot. Each action says what
  it does under its word, as the menu's items did. The facts at the backstage's foot are
  gone: they are the card. The panes, the company, this computer's controls and the
  repositories follow as before. The palette keeps every command.
- **The width.** A separator on its left edge: dragged, arrow keys 40px, a double click
  back to 380px; held between 380px and half of `.stagearea`, kept in
  `troupe.backstage.width`. On a phone there is no edge and no stored width (Decision 987).
- **Two decks.** Drawn 560px wide or more, the card and the panes stand side by side,
  each scrolling on its own, and the card stays open. 560 is where a card column of 240px
  and a pane of 300px both fit; half of a 1024 window is under it, so a small laptop keeps
  one deck at its stop.

Not chosen: an actions bar over the tabs (facts far from the actions that change them, four
lines at 1024); one scroll of everything (every pane mounted and fetched at once, the tasks
a scroll away); a rail of panes (the pane 250px wide at 1024); the card sticky in one
scroll (a long pane carries it away). Undone, the backstage is a second press under a menu
again, the menu's facts and the backstage's facts are two lists, and a table in a pane
wraps at 380px with no way to see more of it.
