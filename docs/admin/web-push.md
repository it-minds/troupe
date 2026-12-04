# Web Push

A person who installed the app's browser build, on a phone or a computer, can be told with
the app closed what the plane tells their open app: that a run of a trigger that names them
ended, and that a session of theirs on the platform waits for them, ended a turn or stopped a
loop ([notifications.md](../user/notifications.md)). It is carried by the push service the
person's browser uses, and is **off** until an administrator turns it on, because those
services are outside the deployment.

## What it sends, and to whom

- **A trigger's run ending**, to each person in the run's `notify` list where the trigger has
  `notify_on_end` (`trigger.run_ended`, [bundles-and-triggers.md](bundles-and-triggers.md));
  and **a pod session's `waiting`, `turn_ended` or `loop_stopped`**, to the session's owner.
  Never to a service principal. A person who turned an event off for the channel `push`
  (`me.notifications.set`) is left out of it.
- **Lifecycle, never content**: for a run, the run, trigger and team, the session to open,
  `done` or `failed`, the reasons the worker gave (cut at 500 bytes) and the draft pull
  request's link; for a session, the plane's fixed payload (event, session, team, state, the
  harness's reason, a link, the time). Nothing a session said. The message is encrypted for
  the browser (RFC 8291), so the push service carries bytes it cannot read; it still learns
  that this plane sent that browser something, when, and how large.
- **Signed by the plane** (RFC 8292) with a P-256 key in OpenBao transit,
  `troupe-plane-web-push` (`:web_push_key` in the plane's `:transit` configuration names
  another). Made on first use and never exportable; the plane asks transit to sign. It is not
  rotated: every browser subscribed with its public half, and a new key would cut all of them
  off until each subscribed again.
- **Kept for a day** by the push service for a browser that is offline (`TTL: 86400`).

Each notification is recorded before it is sent (`notification_deliveries`, one row per
person and channel) and sent in a task of its own: a push service that is slow, down or
refusing changes nothing about the run or the session. Told where one of the person's
browsers took it. One that answers 404 or 410 has forgotten the browser, and the plane forgets
it too; where every one did, the delivery ends `gone`. A 429, a 5xx or no answer is tried
again, three attempts in all, ten and then thirty seconds apart, and then ends `undelivered`;
any other refusal ends it at once, logged as `troupe plane: the push service at <host>
answered <status>`, and the subscription is kept. A person sees their own on
**Notifications**; an administrator sees nothing of anybody's.

## Turning it on

1. **Let the plane reach the push services.** Each browser names its own: Chrome and Edge on
   Android and desktop use `fcm.googleapis.com`, Firefox `updates.push.services.mozilla.com`,
   Safari `*.push.apple.com`, and Edge on Windows may use `*.notify.windows.com`. A push is
   held to everything a trigger's `notify_url` is
   ([egress-allowlist.md](../egress-allowlist.md)): on the egress allowlist
   (`policy.allowedEgress`) where the plane has a policy, never loopback, link-local or a
   metadata address, checked again at send and sent to the address that check passed, with
   no redirect followed. Allow only the services your people's browsers use; a browser whose
   service is not allowed subscribes, and is sent nothing, which the plane logs.
2. **Grant the key.** The plane's role needs `troupe-plane-web-push`
   ([openbao.md](openbao.md#troupe-plane-web-push)): make and read the key, sign with it. The
   Overview asks for it once push is on.
3. **Serve the app over HTTPS.** A browser registers a service worker and subscribes only on a
   secure origin. The GUI image serves the worker (`sw.js`) and the manifest
   (`manifest.webmanifest`) beside the bundle, uncached, so a new release's worker is taken.
4. **Switch it on**: the console's *Policy and settings*, *What people are told away from
   the app*, **Tell people's browsers through Web Push**; or `admin.setting.put` with
   `web_push` `true`. Off again, nothing is sent; subscriptions are kept and used again when
   it is on.

## What people do

On **Notifications** in the app's browser build, under *With the app closed*, **Tell this
browser** asks the browser's permission and subscribes it; **Only while it is open**
unsubscribes. The choice is shown only where the plane has push on and the browser can take
it. Below it, in the desktop app too, the person's browsers are listed by the name they give
each and the push service's host, never the endpoint; **Remove** forgets one, and nothing more
is pushed to it. A browser is one subscription: a second person subscribing in it takes it
over. A person keeps at most ten browsers; the oldest goes past that. Their subscriptions are
removed with them.

On Android, Chrome delivers to a tab as well as to the installed app. On iPhone and iPad,
Safari delivers only to the app added to the home screen (iOS 16.4 and later), as a person is
told in [setting up a phone](../user/setup.md#on-your-phone).

## Where it lives

- `push_subscriptions`: one row per browser, its endpoint and its two public keys, the
  person's `user_id`; no secret of the plane's.
- `notification_deliveries`: one row per notification, person and channel (`app` or `push`),
  with its attempts, its last error and how it ended; the person's own to read
  (`me.notifications.deliveries`), and removed with them.
- `me.push`, `me.push.subscribe` and `me.push.unsubscribe` ([PROTOCOL.md](../../PROTOCOL.md)).
- `Troupe.Plane.Push` (the `push` channel), `Notifications.Deliveries` (recording and
  retries), `Push.Message` (encryption), `Push.Key` (the transit key).
