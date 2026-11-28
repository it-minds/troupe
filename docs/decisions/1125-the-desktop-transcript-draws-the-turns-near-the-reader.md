---
number: 1125
title: "The desktop's transcript draws only the turns within a screen of what is on it and keeps the room of the rest, the reader's place held as they change; the newest turn, what is under way and what is queued are the part that says what arrives"
date: 2026-11-28
status: accepted
issue: 1192
paths:
  - clients/gui/apps/desktop/src/window.ts
  - clients/gui/apps/desktop/src/anchor.ts
  - clients/gui/apps/desktop/src/views/Session.tsx
  - clients/gui/apps/desktop/src/styles.css
symbols:
  - useTurnWindow
  - holdPlace
gist: "a window over the turns: before layout the last 30, then the turns within a screen above and below the view plus 5 either side; undrawn turns are two blocks of their measured (or averaged) height; holdPlace on every change; new content draws the tail and scrolls there; aria-live only on the newest turn, what runs and the queue"
---

Issue #1192. Narrows Decision 1095, which left windowing out. A session that never
compacted, or one paged all the way back, drew every turn at once: about 21,000 elements
and a render of 1.2 to 1.5 s for 10,000 events.

**What is drawn.** Each turn is a `.turn-group` with no box of its own, so the column lays
out as before. Until anything is laid out the last 30 turns are drawn; then, on every
scroll, resize and change of the turns, those within one screen above and one below what
is on screen, and five more either side. The turns not drawn keep their room as one block
above and one below, each turn at the height it measured when last drawn or the average
of the first drawn, so the scrollbar is the whole session's and a drag lands among the
turns it points at.

**The reader's place.** Whenever the drawn turns change, what was first on screen stays
where it was (`holdPlace`, which looks into a turn's children), so a wrong guess of a
height moves nothing on screen. Earlier still pages 500 events above and keeps the place;
the page is drawn as the reader scrolls up to it. What the session adds still scrolls to
the foot: where the reader had scrolled away, the newest turns are drawn first.

**What is said.** `aria-live` is on a box holding the newest turn, what is under way and
what is queued, no longer on the whole stream, so turns drawn by scrolling are not read
out. A turn that stops being the newest is drawn again in the list, and what was opened
by hand inside it (a reasoning block, a whole result) shuts, as for any turn scrolled far.

Not chosen: `content-visibility: auto` alone (still 21,000 elements and a 1.0 s render
measured, since it saves layout and paint, not React's work); a fixed turn count with no
blocks (the scrollbar would lie); a library (the column's turns vary in height, and its
anchor is ours).

What is lost: the browser's find-in-page sees only the drawn turns. The console's shorter
list is drawn whole. If undone, a long session draws every turn it holds in one render.
