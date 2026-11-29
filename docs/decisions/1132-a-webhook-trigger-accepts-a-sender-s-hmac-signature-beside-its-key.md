---
number: 1132
title: "A webhook trigger may check a sender's HMAC signature beside its key, by one of three schemes (hmac_sha256_hex, standard_webhooks, slack_v0), its secret minted and shown once or pasted, held as a non-exportable transit HMAC key per trigger, set with admin.trigger.put's signature or admin.trigger.key.rotate which: signature, and never in a resource; every refusal at the URL is one 401"
date: 2026-11-29
status: accepted
issue: 1283
paths:
  - apps/troupe_plane/lib/troupe/plane/triggers/signature.ex
  - apps/troupe_plane/lib/troupe/plane/transit_hmac.ex
  - apps/troupe_plane/lib/troupe/plane/triggers.ex
  - apps/troupe_plane/lib/troupe/plane/web/router.ex
  - apps/troupe_plane/lib/troupe/plane/admin.ex
  - apps/troupe_protocol/lib/troupe/kms/policy.ex
  - clients/gui/apps/console/src/views/Triggers.tsx
symbols:
  - Troupe.Plane.Triggers.Signature
  - Troupe.Plane.Triggers.rotate_signature/3
  - Troupe.Plane.Triggers.by_signature/3
gist: "POST /trigger/<id> fires on the bearer key or the sender's signature (hmac_sha256_hex / standard_webhooks / slack_v0, 5 min window, Slack challenge answered); secret in transit as troupe-trigger-<id>, minted once or pasted; which: signature rotates; listings carry scheme+header only; one 401"
---

Issue #1283. Narrows Decision 914: `POST /trigger/<id>` still opens only a webhook that
names no repository, and its credential is now the key or the sender's signature.

- **Why.** An issue tracker and a chat sign each delivery with an HMAC in a header of their
  own and set no `Authorization` header, so a trigger could be their webhook only through a
  relay that checked them and added the bearer: one more service, and where the key leaks.
- **Three schemes**, the ones those senders use: `hmac_sha256_hex` (hex HMAC of the body in a
  named header, `sha256=` optional: Linear, GitHub-style), `standard_webhooks` (`v1,<base64>`
  over `id.timestamp.body`, several allowed, `whsec_` secret: Svix, GitLab) and `slack_v0`
  (`v0:<timestamp>:<body>`, whose signed `url_verification` is answered `200` with its
  `challenge` and makes no run). The two with a timestamp refuse one five minutes off.
- **The secret** is minted (64 hex digits, or `whsec_` and base64) and answered once, or
  pasted where the sender issues one; Slack's must be pasted. It is imported into transit as
  `troupe-trigger-<id>`, an HMAC key that cannot be exported, as the App's webhook secret
  is; the row keeps the scheme, the header and the key's version. A secret under 32 bytes is
  padded with zeros, which is the same HMAC key. A delete, a source that stops being a plain
  webhook and `signature: null` destroy it. The grant is `troupe-plane-trigger-signatures`.
- **Set** by `admin.trigger.put`'s `signature: {scheme, header, secret?}`, read before
  anything is written; where transit will not take it the trigger is saved and
  `signature_refused` says why. `admin.trigger.key.rotate` with `which: signature` (default
  `key`) sets it too, also in `gitops` mode, which is how a resource's trigger gets one.
- **The door.** The bearer is tried, then the signature over the body as it arrived. No
  such trigger, a wrong key, a wrong, stale or missing signature and a transit that does not
  answer (logged) are all one `401`. Under `standard_webhooks` a signed `webhook-id` stands in
  for `Idempotency-Key`. Runs say `fired_by: trigger-signature`.
- **Seen.** Listings carry `has_signature` and `signature: {scheme, header, rotated_at,
  rotated_by}`, never the secret; the audit says the scheme, the header and whether it was
  minted; the export notes it; the console's form offers the schemes, the header and a paste.

Not chosen: a relay the plane runs (a second door with its own credential), one integration
per sender (a module for each, where three schemes cover them), the secret in a column
encrypted by a plane key (the plane would hold it; transit computes without giving it out),
and a URL-binding scheme such as Twilio's. Undone, those senders need a relay again, and a
secret kept anywhere but transit is one a backup or a log can carry.
