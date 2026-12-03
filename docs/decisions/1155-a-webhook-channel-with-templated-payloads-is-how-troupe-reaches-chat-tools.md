---
number: 1155
title: A webhook channel with templated payloads is how Troupe reaches chat tools; the plane holds no chat credential beyond the URL and the signing key, and the presets are data in the release
date: 2026-12-03
status: accepted
issue: 1346
paths:
  - apps/troupe_plane/lib/troupe/plane/notifications/webhook.ex
  - apps/troupe_plane/lib/troupe/plane/notifications/template.ex
  - apps/troupe_plane/lib/troupe/plane/notifications/instances.ex
  - apps/troupe_plane/lib/troupe/plane/notifications/deliveries.ex
  - apps/troupe_plane/lib/troupe/plane/notifications.ex
  - apps/troupe_plane/lib/troupe/plane/admin/notification_channels.ex
  - apps/troupe_plane/lib/troupe/plane/gitops/notification_channels.ex
  - apps/troupe_protocol/lib/troupe/kms/policy.ex
gist: "an administrator's webhook instance {name, url, preset|template, team|organisation, default_on} posts each chosen event, Standard Webhooks-signed under a transit key; presets troupe/slack/teams/rocketchat are JSON in priv; opt-in per person, {{handle}} per instance; 404/410 on every attempt marks it gone; no per-tool client"
---

Extends 1149, whose channel behaviour this is the first outside channel on.

- **One channel, many tools.** A webhook instance is a row: a name unique on the plane, a
  URL, a preset or a template of its own, the organisation's or one team's, and whether a
  person who chose nothing is told on it (off by default: a chat channel is read by others).
  Teams, Slack and Rocket.Chat differ by URL and preset; a relay takes the plain `troupe`
  form. Made in the console or with `admin.notification.channel.*`; on a gitops plane a
  `NotificationChannel` resource holds it, never its URL or key.
- **Templates are data.** A JSON object whose placeholders, the lifecycle fields of 1140 and
  nothing else, stand only inside strings and are filled JSON-escaped; checked at save with
  the line that broke the rule. `title` and `summary` are the plane's own line per event and
  reason. The presets are JSON files in the plane's `priv/`, each naming the vendor format
  and the date it follows; a test holds each to that shape.
- **The plane holds no chat credential beyond the URL and the signing key.** The URL is held
  to `notify_url`'s rules and listed by its host alone. Every post is signed with Standard
  Webhooks headers under a per-instance HMAC key in OpenBao transit, `troupe-channel-<id>`,
  minted and shown once or pasted. The grant: `troupe-plane-trigger-signatures` is widened
  to `troupe-channel-*` rather than a second grant, the same capability on keys of the same
  kind; an operator rewrites that one policy.
- **Routing and handles.** A team's instance is told its sessions' and runs' events, the
  organisation's everybody's, for the people who chose it (a row in 1145's matrix). A person
  enters their `{{handle}}` per instance; the plane maps no accounts.
- **Delivery** is 1149's: ten seconds, three attempts for a 5xx or no answer, a 429's
  `Retry-After` waited, 404 or 410 on every attempt ends `gone` and marks the instance gone
  until a new URL, anything else `undelivered` at once.

Not chosen: a client per chat tool (Slack's API, Microsoft Graph), a bot token, or a mapping
of people to chat accounts. Each is code and a credential per vendor, a scope to review at
each, and a second identity store beside the identity provider's; a webhook URL and a
template reach all three with none of that. A person's own instance is #1347.

Undone, a chat tool needs a relay of somebody's own, or code for that tool in the plane.
