---
number: 1143
title: A person's browser is told a trigger's run ended through Web Push, off unless the plane turns it on, held to notify_url's egress checks, signed by a transit key
date: 2026-12-02
status: accepted
issue: 1315
paths:
  - apps/troupe_plane/lib/troupe/plane/push.ex
  - apps/troupe_plane/lib/troupe/plane/push/*.ex
  - apps/troupe_plane/lib/troupe/plane/triggers/notify.ex
  - apps/troupe_plane/lib/troupe/plane/settings.ex
  - apps/troupe_protocol/lib/troupe/kms/policy.ex
  - clients/gui/apps/desktop/public/sw.js
  - clients/gui/apps/desktop/src/push.ts
  - clients/gui/packages/client/src/push.ts
gist: web_push (default off) pushes trigger.run_ended's lifecycle only, RFC 8291-encrypted, VAPID key in transit unexportable, via Notify.request's checks, off the run's path
---

- **A plane setting, `web_push`, off by default.** Every message goes to the push service the
  browser names (Google's, Mozilla's, Apple's, Microsoft's): hosts outside the deployment that
  some deployments may not let a plane reach. Nothing is sent, and no subscription taken,
  until an administrator decides it may. Off again, subscriptions are kept, unused.
- **Trigger runs only, the watch's `trigger.run_ended` and nothing more**: to the same people
  (`notify`, `notify_on_end`, never a `svc:` principal), at the same point (`Notify.tell/3`),
  with the same lifecycle (run, trigger, team, session, state, reasons cut at 500 bytes, pull
  request link), never what the session said: the payload crosses a third party's servers,
  encrypted or not. Approvals and questions are not pushed yet.
- **Held to what a trigger's `notify_url` is** (`Notify.request/2`): on the egress allowlist,
  not loopback, link-local or metadata, checked again at send, sent to the address that check
  passed, no redirect. A subscription's endpoint is https and passes the no-DNS check when it
  is kept. Not chosen: a separate allowlist of push hosts in code, which would be a second
  policy beside the one administrators already keep.
- **The VAPID key is an `ecdsa-p256` transit key** (`troupe-plane-web-push`), made on first
  use, never exportable, signed with by transit (`jws`), as the plane's signing key is; its
  grant is optional and required once push is on. It is never rotated by the plane: every
  subscription is bound to its public half. Not chosen: a key in the database or a Secret.
- **Encryption with `:crypto` alone** (RFC 8291 `aes128gcm`, one record, a fresh key pair and
  salt per message), tested against the RFC's example; no new dependency.
- **Off the run's path**: `Push.tell/2` returns at once and a supervised task sends; a push
  service that fails changes nothing about the run. 404 or 410 removes the subscription; any
  other answer is logged and it is kept. One endpoint is one browser, so a second person
  subscribing in it takes it over; a person keeps ten.
- **The browser build installs from a manifest and shows a push from a plain `sw.js`** beside
  the bundle, registered only when the person turns push on (on Your triggers), in the open
  app's words (`runEndedWords`) and tagged with the session as the open app's notification is,
  so one replaces the other; a tap opens `#/session/<id>`. The desktop shell offers none of it.

Undone, a phone with the app closed hears nothing of a run it asked about; or a plane talks to
outside hosts nobody allowed, or carries content through them.
