---
number: 1235
title: "A console page that reads one thing is layered: a first view of answers, a tab per kind of fact, a fold for what is seldom asked, a sheet for one object, and a tag on every value saying where it came from"
date: 2026-12-12
status: accepted
issue: 1568
paths:
  - clients/gui/apps/console/src/views/layered.tsx
  - clients/gui/apps/console/src/views/Profiles.tsx
  - clients/gui/apps/console/src/views/MemberView.tsx
  - clients/gui/apps/console/src/views/ProfileAgents.tsx
  - clients/gui/apps/console/src/views/access.tsx
  - clients/gui/apps/console/src/views/Bundles.tsx
gist: "First view = state, answers, exceptions, counts (tiles + chain); tabs keep configured/derived/live/effective apart; fold = defaults/absent/history; sheet = one object; tooltip = ids; nothing twice; every value tagged set here / toolkit vN / default / live"
---

# A console page that reads one thing is layered

A profile's page had grown to one flat scroll: twenty sections, twelve tables, four
kinds of information (what was configured, what the plane derived, what is live, what is
in effect) side by side, and a fact repeated wherever a section could use it. A reader
looking for one answer read all of it.

## Decision

- **The first view answers.** A page that reads one thing (a profile, a toolkit, a
  session) opens with its state, the answers to a reader's first questions as tiles, its
  exceptions as problems above them, each with the tab that holds the fix, and its counts
  in a chain strip of the things it runs on, each a link. It fits one screen for the
  largest thing the fake plane holds, and holds no table.
- **A tab holds one kind of fact.** What was set, what the plane derived, what is live and
  what a session is given each have a tab; a reader who wants one kind does not read the
  others. A tab is in the address (`#/profiles/dev/access`), so a reload, a bookmark and
  the back button keep it; the first tab is the address without one.
- **A fold holds what is seldom asked for.** A default, an absence, a history, the raw ids
  and hashes, a table that repeats the spec in another answer's words: behind one click,
  the summary saying what is inside and how much, so it is skipped without a loss. A
  sheet holds one object's text (an agent's prompt) beside the page; a tooltip a
  definition or a raw id; a modal only a destructive step.
- **Nothing is shown twice on one page**, and nothing a flat page said goes: it moves into
  a tab, a fold or a tooltip, reachable in one click from the first view.
- **Every value says where it came from.** A tag after each value, the legend once at the
  top: `set here` (on the thing itself, or the profile it extends, named), `toolkit vN`
  (the version the page was read against), `default` (nothing set it), `live` (the
  cluster's or the session's state as it stands). The tag's kind is its colour and its
  title; the word is the plane's source where the plane gives one (`admin.session.access`),
  the page's where it reads the spec itself.
- **The pieces are shared.** `layered.tsx` holds the tiles, the tabs, the fold, the sheet,
  the problems and the legend; `access.tsx` the chain strip and the tag. A page hands them
  what it read; none reads the plane. The profile page is the first; the toolkit page and
  the session sheet follow it.

## Consequences

- The profile page's old sections are its tabs: Overview, Access, Agents and skills,
  Runtime, Usage, History. `profile.get` is read once for the page and its tables are
  drawn on the tab of their kind; `admin.profile.agents` only on its tab; the history from
  `admin.bundles`, `admin.audit` on the profile and the teams' grants.
- A test of a page asserts a fact on the tab that holds it, and opens the fold it is in;
  the suite's `opens(summary)` does both.
