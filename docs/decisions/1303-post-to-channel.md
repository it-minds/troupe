---
number: 1303
title: An agent may post a session's words to a channel an administrator marked as accepting content, once per call, and never from a sensitive session unless that channel is marked for it too
date: 2027-01-02
status: accepted
issue: 1682
paths:
  - apps/troupe_plane/lib/troupe/plane/notifications/*.ex
  - apps/troupe_plane/lib/troupe/plane/admin/notification_channels.ex
  - apps/troupe_plane/lib/troupe/plane/gitops/notification_channels.ex
  - apps/troupe_core/lib/troupe/channels.ex
  - apps/troupe_core/lib/troupe/tools/post_to_channel.ex
  - apps/troupe_worker/lib/troupe/worker/channels.ex
  - apps/troupe_gateway/lib/troupe/gateway/channels.ex
  - charts/troupe/crds/notificationchannel.yaml
gist: "post_to_channel {channel, text, title?}: accepts_content marks a channel, accepts_sensitive a second mark; one attempt, 20 a day a session; audit has bytes, no text"
---

# An agent may post a session's words to a channel an administrator marked

A chat channel could hear that a run ended and never what it found. 1149 and 1155 let a
channel carry lifecycle only, since everybody in the chat reads it.

## Decision

- **The administrator marks the channel.** `accepts_content` on an organisation's or a
  team's channel lets agents post text there. A person's own webhook is never marked. The
  address and key stay on the plane; the agent names the channel.
- **The tool is an ordinary one.** `post_to_channel` asks first by default, and a rule may
  allow one channel by name, `post_to_channel(finance)`.
- **Sensitive sessions are refused** unless the channel has the second mark,
  `accepts_sensitive`. The plane takes the pod's word or its own row, whichever says so.
- **The text fills `{{summary}}`** of the channel's template, escaped as its preset says. Too
  long is refused, never cut.
- **Once per call.** A row is written before the post; a repeated call is answered from it
  and never sent again. 20 posts a day for a session, 100 a day for a person's laptops.
- **The audit** has the channel, the session, the bytes and the outcome, never the text.
- **`chat_channels` off does not stop it.** The setting holds back what people choose to be
  told; this is an administrator's act on one channel.

1149 and 1155 hold for every other post: an event's payload is still lifecycle and never
content. 1191 holds for what people are told.

## Not chosen

A tool that takes a URL: the agent would pick who reads it. Content on every channel: a
channel made for notices would start to carry sessions' words. Retries: a chat tool may not
drop a repeated id, and a message twice is worse than a failure the agent can report.

## What breaks if undone

A run's summary reaches a chat only through an MCP server that holds its own credential,
where neither the sensitive mark nor the audit applies.
