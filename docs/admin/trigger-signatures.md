# A trigger fired by a sender's signature

A trigger's own URL, `POST /trigger/<id>`, is fired with `Authorization: Bearer <key>`
([bundles-and-triggers.md](bundles-and-triggers.md#2-triggers)). An issue tracker or a chat
signs its deliveries with an HMAC in a header of its own and lets nobody set that header, so
a webhook trigger may also carry a `signature: {scheme, header, secret}`: a delivery is
taken when the bearer or the signature passes, with no relay in between. A wrong signature,
a stale or missing one, a wrong key and an unknown id all get the same `401`.

| `scheme` | The sender signs | Senders |
| --- | --- | --- |
| `hmac_sha256_hex` | the body's HMAC-SHA256 as hex, with or without `sha256=`, in the `header` you name | Linear (`Linear-Signature`), GitHub-style senders |
| `standard_webhooks` | `webhook-signature: v1,<base64>` over `<webhook-id>.<webhook-timestamp>.<body>`, several allowed; the secret is `whsec_` and base64 | Svix, GitLab 19.1+ |
| `slack_v0` | `X-Slack-Signature: v0=<hex>` over `v0:<X-Slack-Request-Timestamp>:<body>` | Slack's Events API |

The two with a timestamp refuse one more than five minutes from the plane's clock. Under
`standard_webhooks` the signed `webhook-id` names the run when no `Idempotency-Key` is sent,
so a sender's retry is the run it already made. Under `slack_v0` the signed
`url_verification` Slack sends when its Request URL is set is answered `200` with its
`challenge`, and makes no run.

## Setting one

`admin.trigger.put` takes `signature` beside the other fields of a webhook trigger that
names no repository; any other trigger is refused one. Leave `secret` out and the plane
mints one (64 hex digits, or `whsec_` and base64), answered once as `signature.secret`
beside the URL, as a key is. Paste it where the sender issues its own: Linear shows it on
the webhook, and Slack's signing secret is on the app's Basic Information page (`slack_v0`
needs it pasted). `signature: null` stops a trigger checking one. A source that stops being
a plain webhook drops it, as it drops the key.

`admin.trigger.key.rotate` with `which: signature` sets a new secret, the scheme and header
kept where `signature` leaves them out; the old secret is refused the moment it returns. It
works in `gitops` mode too, which is how a trigger a repository holds gets a signature
([triggers-from-a-repository.md](triggers-from-a-repository.md)): the secret is never in a
resource, and the export notes that a trigger has one.

In the console the webhook form's **Sender's signature** offers the three schemes, the
header for `hmac_sha256_hex` and a field to paste the secret; a minted one is shown once
with a button that copies it. A trigger's page says the scheme and the header beside its
URL.

## Where the secret is

In OpenBao's transit engine, as `troupe-trigger-<id>`: an HMAC key imported once, created
without `exportable`, which the plane asks for the HMAC of each delivery and compares with
the signature itself. The row keeps the scheme, the header and the key's version; listings
carry `has_signature` and `signature: {scheme, header, rotated_at, rotated_by}`, the audit
the scheme, the header and whether the plane minted it, and none of them the secret.
Deleting the trigger deletes the key.

The plane's role needs the grant `troupe-plane-trigger-signatures`
([openbao.md](openbao.md#troupe-plane-trigger-signatures)), required once a trigger has a
signature. Where OpenBao does not take the secret, the trigger is saved and the answer's
`signature_refused` says why; where it does not answer a check, the delivery is the same
`401` and the plane's log says so.
