---
number: 1194
title: "The desktop backstage's session card is five groups of facts, the fold and the scratchpad are the head's own switches with the fold kept per session, the card's cost says unpriced, and a Shared with tab lists everyone who may open the session"
date: 2026-12-06
status: accepted
issue: 1470
paths:
  - clients/gui/apps/desktop/src/views/Session.tsx
  - clients/gui/apps/desktop/src/views/SharedWith.tsx
  - clients/gui/apps/desktop/src/views/Invites.tsx
  - clients/gui/apps/desktop/src/frames.ts
  - clients/gui/packages/client/src/transcript.ts
  - clients/gui/packages/client/src/fleet.ts
symbols:
  - Backstage
  - sessionRows
  - useDetail
  - SharedWith
  - useInvites
gist: "Card = 5 groups: Identity (Name, Owner, You if not owner, Created, Last active), Runs on (Agent, Profile, Model, Configuration), Access and lifetime (Opens + N invited, Lasts + its line, In the list, Archived), Cannot be undone (Sensitive, Erase, asked by name), For support (id); no line, no Cost row, no Invited, no switches; header cost 'unpriced' / '+ N unpriced'; fold ≡ and scratchpad ▤ beside ⋯, fold kept per session (troupe.detail.<id>); tabs Tasks · Files · Tools · Instructions · (Memory) · Configuration · Shared with"
---

Narrows 1129 (the card's line, switches and rows), 1064 (the fold's place, and its choice
held in memory) and 1158 (the pane list).

- **The card** opens into five groups, each under a small heading, each fact with its actions
  under it as 1129 has them. *Identity*: Name · Rename; Owner; You, only for somebody who does
  not own it; Created, from the row's `created_at`, else the transcript's start; Last active.
  *Runs on*: Agent · About the agent; Profile (a pod session's, with What this profile can
  reach; "this computer" for one here); Model (`models.default` as `config.get` for the
  session says it, left out where it says none); Configuration, the bundle version with a
  line saying it is the profile's bundle of agents, skills and tool settings, and Update.
  *Access and lifetime*: Opens, one line with "· N invited", no action; Lasts, with the
  lifespan's own sentence; In the list; Archived. *Cannot be undone*: Sensitive; Erase, the
  owner's, asked in a dialog that names the session and wants its name typed. *For support*:
  the session's id, steering under it. Gone: the line under the title, Cost so far, Invited,
  the owner's You and both switches.
- **The header's cost** says "unpriced" where the gateway priced none of the calls (the
  root turns' `unpriced`, folded as the cost is) and the money and "+ N unpriced" where it
  priced some. A zero read as free was the bug.
- **The head** holds the reader's two switches beside the ⋯: the fold (`≡`, `/detail`'s
  choice, as 1064 says) and the scratchpad (`▤`, while it has a document). Both are how this
  person reads the session, not facts about it, and anybody who opens it may use them; the
  scratchpad is display only (Decision 870), so it is a reader's control. The fold's choice
  is kept per session in this browser (`troupe.detail.<id>`) and forgotten when the session
  is erased; the default stays `transcript.detail`.
- **The tabs**: Tasks (the running order and the subagents), Files (the workspace, what it
  published and the viewer), Tools (the counts, rules and MCP servers), Instructions (every
  layer), Memory on this computer, Configuration (what is in force on its pod, read-only, for
  support: the tab once called Settings), Shared with. Shared with is one table, *Who · Can ·
  Through*: the owner; the team where it opens for one (Only me again for the owner, Give it
  to the team on one theirs alone); each invited person with who invited them and when,
  Change and Remove for the owner; under it, what follow, steer and own let a person do.
  There is no row for administrators: the plane gives them no session they were not
  invited to. The head's Invite still adds somebody and no longer lists anyone.

Not chosen: "Worker image" for Configuration (the version is the bundle's, not the pod
image's); a Shared with section on the card (the table does not fit 380px beside the
facts); the invitees listed in the head's popover (two lists that drift). Undone, the card
says things twice, Started reads the last wake, a zero cost hides unpriced calls, the fold
resets on every restart, and nobody can see who may open a session in one place.
