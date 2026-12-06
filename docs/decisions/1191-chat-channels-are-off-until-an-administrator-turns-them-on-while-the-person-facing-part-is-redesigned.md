---
number: 1191
title: Chat channels are off until an administrator turns them on, while the person-facing part is redesigned; the connections and the console pages stay
date: 2026-12-06
status: accepted
issue: 1455
paths:
  - apps/troupe_plane/lib/troupe/plane/settings.ex
  - apps/troupe_plane/lib/troupe/plane/notifications.ex
  - apps/troupe_plane/lib/troupe/plane/notifications/deliveries.ex
  - apps/troupe_plane/lib/troupe/plane/harness.ex
  - clients/gui/apps/console/src/views/NotificationChannels.tsx
gist: "setting chat_channels (switch, off, notifications group): off, no webhook instance is delivered to or recorded, initialize says neither notification_webhooks nor notification_own_webhooks, me.notifications has no webhooks/own_most, handle.set/test/channel.* answer method_not_found; channels, choices, handles and admin.notification.channel.* stay; the console's channel page says so; on, as before"
---

Narrows 1155 (an administrator's webhook channel) and 1156 (a person's own): both stand, but
only while the plane's setting `chat_channels` is on. It is off by default.

The shape people meet is not the one to go live with: a channel an administrator makes may be
on for everybody who has not chosen, so it posts to people who never looked, and a person sets
up webhooks of their own. The redesign (#1456) has an administrator set up the connection and
a person only opt in. Until it lands, the part is withheld rather than removed.

- **Off, nothing reaches a chat channel.** No webhook instance is among those a delivery is
  made on, so nothing is posted and nothing is recorded; the built-in `app` and `push` are as
  before.
- **Off, nothing is offered.** `initialize` says neither `notification_webhooks` nor
  `notification_own_webhooks`; `me.notifications` lists the two built-in instances alone, with
  no `webhooks` and no `own_most`; a person's chat methods (`me.notifications.handle.set`,
  `.test`, `.channel.put`, `.delete`, `.test`) answer `method_not_found`, as a plane without
  them does. The desktop app and the TUI already hide what a plane does not offer, so neither
  says anything of chat.
- **What was made stays.** The channels, their keys, the choices and handles people made, and
  `admin.notification.channel.*` are untouched; the console's channel page says at its top that
  nothing is posted until the setting is on, with a link to it, so an administrator may set a
  connection up ahead. A trigger's `notify` is not changed. Turned on, everything is as it was.

Not chosen: removing the webhook code and the console pages (the redesign reuses the
connection, the templates and the signing); a switch per channel (an administrator would have
to find and turn off each one, and a person's own would still be offered); answering a new
error token (`method_not_found` is what every client already reads as not offered).

Undone, every plane offers chat channels to every person again in the shape that is being
replaced, and a channel made on for everybody posts to people who never chose it.
