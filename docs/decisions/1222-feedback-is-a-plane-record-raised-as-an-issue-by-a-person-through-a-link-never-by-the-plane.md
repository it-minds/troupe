---
number: 1222
title: Feedback is a plane record a person sends from the app; an administrator raises it as an issue through a prefilled link they open themselves, never the plane
date: 2026-12-10
status: accepted
issue: 1542
paths:
  - apps/troupe_plane/lib/troupe/plane/feedback.ex
  - apps/troupe_plane/lib/troupe/plane/feedback/*.ex
  - apps/troupe_plane/priv/repo/migrations/20261210001542_feedback.exs
  - clients/gui/packages/client/src/feedback.ts
  - clients/gui/apps/console/src/views/Feedback.tsx
  - clients/gui/apps/desktop/src/views/SendFeedback.tsx
symbols:
  - ISSUE_REPOSITORY
  - ISSUE_LINK_LIMIT
gist: "me.feedback.send writes a feedback row (general or a session's; a sensitive one keeps id + words); the console lists it to team and platform admins; Raise opens a prefilled github.com/it-minds/troupe/issues/new link the admin opens, pastes the address back; plane holds no GitHub credential; person told on raised/closed as a sixth notification event"
---

Issue #1542. People had no way to tell their administrators that something went wrong
other than outside Troupe, and nothing carried the facts a fix needs.

- **A plane record.** `me.feedback.send` writes a row in `feedback`: the person's words, the
  facts their client fills in (client, versions, and for a report the turn, profile and
  model), the team, and a state (`new`, `read`, `raised`, `closed`). A sensitive session's
  report keeps its id and the words alone. Erasing the session leaves the row, the session
  shown as erased. Rows are kept for `feedback_keep_days`, off by default.
- **Read by the team's administrators and the platform's,** in the console's Feedback page
  (`admin.feedback.list`, `.get`, `.mark`, `.raised`); each change is audited without the words.
- **Raised by a person, never the plane.** The console builds a new-issue link on the
  repository it was built with, title, body and labels encoded, and the administrator opens
  it in their own browser as themselves, after seeing and editing the whole text. Past
  `ISSUE_LINK_LIMIT` the body is copied instead. The issue's address pasted back marks it
  raised. The plane sends nothing to GitHub and holds no credential for it.
- **The person is told** when it is raised (with the link) and when it is closed, as a sixth
  notification event, `feedback`, about no session; 1149's delivery carries it unchanged.

Not chosen: the plane opening the issue through an adopter's GitHub App or a stored token;
e-mail ingestion; the plane assistant drafting the text (its model would read the session).
Drafting by a session of the administrator's own, with a built-in skill, is left for a slice.

Undone, every plane would hold a credential that writes to this repository, and a reported
session's words could reach a model the session's owner never chose.
