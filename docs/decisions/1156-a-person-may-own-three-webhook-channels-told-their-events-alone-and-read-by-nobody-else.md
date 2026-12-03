---
number: 1156
title: A person may own up to three webhook channels, told their own events alone and read by nobody else; their browsers for Web Push are named and removed on the notifications page
date: 2026-12-03
status: accepted
issue: 1347
paths:
  - apps/troupe_plane/lib/troupe/plane/notifications/own.ex
  - apps/troupe_plane/lib/troupe/plane/notifications/instances.ex
  - apps/troupe_plane/lib/troupe/plane/notifications/deliveries.ex
  - apps/troupe_plane/lib/troupe/plane/notifications.ex
  - apps/troupe_plane/lib/troupe/plane/push.ex
  - clients/gui/apps/desktop/src/views/Notifications.tsx
  - clients/tui/lib/troupe/ui/tui/notifications_page.ex
gist: "me.notifications.channel.put|delete|test: a person's own webhook instance, user_id on the row, name <label>.<8 hex>, at most three, key shown once, opt-in, told the owner's events only, absent from every admin listing; me.push lists devices by name and push-service host; the TUI shows the matrix read-only"
---

Narrows 1155 (an administrator's instance) to a person's own, and extends 1145's matrix.

- **One of their own is an administrator's instance but for its scope.** The same row in
  `notification_channels` with `user_id` set: a URL held to `notify_url`'s rules, a preset
  or a template held to the same placeholder rule, `default_on` (off unless the person says),
  a signing key in transit minted and answered once or pasted, `gone` on 404 or 410 to every
  attempt. Kept on the plane, so it follows the person to every client.
- **Named by the person, unique by a suffix.** The person's name for it is unique among
  their own; the row's name is it, a dot and eight hex characters, which no administrator's
  name can be, so nobody learns another person's names by a refusal.
- **At most three.** The fourth is refused with the limit. A chat tool's personal webhook is
  one per tool; three covers the three presets without making the plane a relay farm.
- **Told the owner's events alone, read by nobody else.** Every listing an administrator
  reads leaves them out: the console, the export, the egress report. Its URL is the
  credential that posts there, so it is shown to its owner as its host, and to nobody else in
  any form. A person removed takes theirs with them.
- **Devices beside channels.** `me.push` lists the person's browsers by the name they gave
  and the push service's host, never the endpoint; each is renamed or removed by its id, and
  a removed one is pushed nothing more. The desktop's Notifications page holds devices,
  channels, the matrix and the deliveries per channel; Your triggers holds none of it.
- **The TUI reads the choices and changes none.** `/notifications` shows the matrix and says
  where to change it.

Not chosen: one name space shared with administrators (a person's `slack-dm` would refuse
the next person's, and a refusal would say who has what); a per-person table beside
`notification_channels` (a second delivery path for the same channel); an administrator's
count of a person's own (nothing to act on, and a list by person would say where people are
told).

Undone, a person's direct message in a chat tool needs an administrator's instance per
person, which posts where the administrator can read the URL.
