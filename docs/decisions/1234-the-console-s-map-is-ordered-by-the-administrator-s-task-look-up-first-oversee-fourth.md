---
number: 1234
title: "The console's map is ordered by the administrator's task, Look up, Set up, Run, Oversee, Govern, with Check access, the Overview and a search above the groups; Oversee is the fourth group, not the first, and the rest of Decision 1049 stands"
date: 2026-12-12
status: accepted
issue: 1570
supersedes: [1049]
paths:
  - clients/gui/apps/console/src/nav.ts
  - clients/gui/apps/console/src/views/Shell.tsx
  - clients/gui/apps/console/src/views/Overview.tsx
  - apps/troupe_plane/lib/troupe/plane/admin/console.ex
gist: "Groups by task: Look up (Sessions, Teams, Identity), Set up, Run, Oversee, Govern; Check access + Overview + search above; one-line about per entry; fits 900px; Oversee's position is all of 1049 this changes"
---

# The console's map is ordered by the administrator's task

The map had five groups by what the plane is made of (what it holds, what is happening,
what the product is, what it runs on, who may do what), Oversee first because the
maintainer wanted the whole view in front (Decision 1049). An administrator does not come
to the console for the plane's anatomy; they come with a task, and the most common one is
a question from a person: what happened to my session, who is on this team, who is this.

## Decision

- **Five groups, by task, in this order.** *Look up* (Sessions, Teams, Identity): what
  support reaches for first, so it is first. *Set up* (Profiles, Toolkits, Integrations,
  Triggers): what a session is given. *Run* (Pods, Provisioners and hosts, Budgets,
  Connections): what carries the sessions. *Oversee* (Artifacts, Memory, Runs and review,
  Feedback): what the plane holds and what it did. *Govern* (Sign-in, Policy and settings,
  Client versions, Organisation, News, Audit): who may do what.
- **Above the groups**: *Check access*, the one question asked across the whole map, drawn
  as a button; *Overview*, where the console opens; and a search that narrows the map to
  the entries whose name or sentence has the words typed. It searches the map, not the
  plane: a session or a person is found on its own page.
- **Every entry carries one sentence** saying what it holds (`about`), its tooltip in the
  rail and the text the search reads. The whole map fits a 900-pixel-high window for a
  platform admin without the rail scrolling.
- **A group's name is in no address.** `#/<area>` is unchanged, so moving an area between
  groups moves no link, bookmark or server sentence; a sentence that names a place names
  it `Group → Area` in the new groups' words (Decision 993).
- **Of Decision 1049, only Oversee's position changes.** A platform admin still reads every
  memory document and every artifact's page, each read a row in the audit; Mine is still a
  filter beside everybody's; a member is still shown Artifacts, Memory, Sessions and Client
  versions. Oversee is the fourth group because looking something up, setting it up and
  running it are what an administrator does daily, and oversight is what they do over it.

Not chosen: a People page or merged pages (another issue); a search over the plane's
lists, which would be a new method for a question each list already answers.

Undone, the groups go back to the plane's anatomy and the first question an administrator
brings is answered from the fourth group down.
