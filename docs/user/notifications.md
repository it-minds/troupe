# Notifications

Troupe tells you when something needs you or has finished while you are not looking: a
notification that says what happened and opens its session when you press it. It never
carries what the session said. Two other things the desktop app and its web build say over
whatever screen is up are [a message from your organisation](#news-from-your-organisation)
and [what an update brought](#whats-new).

## What you are told of

| Event | When |
|---|---|
| Waiting for you | A session asks for an approval or an answer to a question. |
| A turn finished or failed | A session finished what you asked, or stopped on a failure. |
| A loop stopped | A loop met its goal, or stopped before it. A loop's own turns are not news. |
| A trigger's run ended | A run finished, of a trigger that names you and asks for you to hear. |
| A trigger's run failed | The same, for a run that failed. |

Each is on until you turn it off on **Notifications** in the desktop app or the web app. What
you choose there for your platform is kept with your account, so it is the same in every app
you sign in to; what you choose for the sessions on this computer is kept on it. This
computer's own switch, at the top of the page, says whether it shows notifications at all.
It starts **Off**, and nothing asks for permission by itself: choosing **On** is what asks
the browser or the system, and the line under the switch says where it stands. The terminal's `/notifications` shows the same choices, read-only, and says where to change
them.

## Who sends them

- **Your platform sends its own.** A session on the platform tells everyone who may read it
  (its owner, the people it was shared with, and its team's members where it is given to the
  team) that it waits, ended a turn or stopped a loop, each by their own choices, and a
  trigger's run tells the people it names that it ended. The platform says so itself, whether or not an app of yours has that
  session open, so an app that is open anywhere hears it, and a browser of yours that takes
  Web Push hears it with the app closed, where your platform has Web Push on
  ([web-push.md](../admin/web-push.md)). An app reading the session does not say it a
  second time.
- **The sessions on this computer** are said by the app on this computer, from what the
  daemon tells it; they need no sign-in to be heard.
- A session on another of your computers, opened through your platform, is heard while an app
  here reads it.

A platform from before it sent its own sessions' news leaves them to the app that has the
session open, as before.

## With the app closed

Your browsers that take Web Push are on **Notifications**, under *With the app closed*. In the
web app, **Tell this browser** asks the browser's permission once, and from then on it is told
what you chose to hear of with Troupe closed, a phone with the app on its home screen among
them ([installing it on a phone](setup.md#on-your-phone)); **Only while it is open** stops it. Below are all your browsers your platform pushes to,
each by the name you give it (empty names it by its browser) and the push service it is told
through. **Remove** forgets one: nothing more is pushed to it until you choose **Tell this
browser** there again. On an iPhone or iPad it works only in the app added to the home screen,
not in a Safari tab. Shown where your platform has Web Push on
([web-push.md](../admin/web-push.md)).

## In a chat channel

Where an administrator made a chat channel for your team or the organisation (Teams, Slack,
Rocket.Chat, or another system), **Notifications** lists it under *In a chat channel*, each
with its events. Each is **off** until you turn an event on, unless the administrator made it
on for everybody who has not chosen; whatever you turn on is posted to that channel, which
other people read, so it says what happened and never what the session said.

- **Your handle there** is what the channel's message uses to name you: on Slack your member
  ID as `<@U0123ABC>` (the only form that notifies you), on Teams your sign-in address.
  Leave it empty and the message names you by your name alone. It is yours, per channel, and
  nobody else sets it.
- **Send me a test** posts a sample, a session waiting for an answer, to the channel now,
  with your name and handle, and says whether the channel took it.
- A channel marked **Gone** answered that it no longer exists; nothing is posted to it until
  an administrator gives it a new address.

## A webhook of your own

Under *Your own*, add up to **three** webhooks that post to you alone: in Slack, Teams or
Rocket.Chat, an incoming webhook to a direct message with yourself, which needs no account
of Troupe's in the chat tool. Give it a name (lower-case letters, digits and hyphens, such as
`slack-dm`), paste the address the chat tool gave you, and say which tool it is; another
system takes the plain event. A fourth is refused, with the limit; remove one to add another.

- It is kept with your account, so every Troupe app you sign in to uses it, and it is yours
  alone: nobody else sees it or chooses it, an administrator included. The page shows its
  address by its host only, since the address is what posts to it.
- Like a team's channel it is **off** for every event until you turn one on, and what is
  posted says what happened, never what the session said.
- Its **signing key** is shown once, when it is added. A chat tool ignores it; a relay of
  yours that checks what Troupe sends needs it. For a new key, remove it and add it again.
- **Send me a test** posts the sample to it now. A webhook marked **Gone** answered that it
  no longer exists; give it a new address on the page and it is posted to again.
- The address is held to what your platform may post to: the chat tool's host must be on its
  egress allowlist, which your administrator keeps.

## What became of each one

Your platform records every notification it sends you: what it was, where it went and how
it ended. **Notifications** lists your last ones under *What your platform sent you*, by where
each went: **In the app**, **In your browser**, and each chat channel or webhook of yours by
its name.

- **Told**: an app or a browser of yours took it.
- **Not told**: it was tried three times, the second about ten seconds after the first and
  the third about thirty seconds after that, and nothing took it. The reason is beside it,
  most often that no app of yours was open then, or that the plane was stopped before it
  was sent. The session's list still says what happened.
- **Gone**: the browser it was for no longer takes Web Push, and the platform has forgotten
  that browser; or the chat channel answered that it no longer exists.
- **Being tried**: it is between two attempts.

Nobody else reads this list, an administrator included. A notification is told once on each
channel however often the session says the same thing, so a question asked again when a
session wakes is not news a second time.

## News from your organisation

An administrator of your platform writes a message for everybody: planned maintenance, a
new profile, a change of rules. While it shows, it appears in the app as a card headed
**News**, with who wrote it and when.

- **Dismiss** puts it away. That is kept with your account, so it stays away on your
  other machines.
- **Later** puts it off until the app starts again.
- A message marked **important** is shown over the app, so you answer it before anything
  else; Escape is Later. If you were typing when it arrived, your typing goes on until you
  turn to it.
- More than one is shown one at a time, the important ones first, with a count
  ("1 of 3").

A message leaves by itself when its time is up or its author retires it. News comes from
the platform you are signed in to: an install with no platform, or one that is offline,
shows none. The terminal client shows no news.

## What's new

After the app updates it says **What's new in** the version, once per install. **Read the
notes** opens them; **Dismiss** puts the line away. The notes are also one press away at
any time: the version in the launcher's footer, and in the console the version at the foot
of the map.

The notes name the release and its day, then list what it carries under tags:

| Tag | What is under it |
|---|---|
| **New** | Something you could not do before. |
| **Improved** | Something that was there and is better. |
| **Changed** | Something that works differently now, or is gone. |
| **Fixed** | Something that was wrong and is right. |
| **Security** | Something that closes a way to do harm. |
| **Before you upgrade** | For an administrator: what to do or know before upgrading a platform. |

The chips at the top keep one tag; **All** brings the rest back. **Release** picks an
earlier release. The notes are built into the app, so they open without a network, and
the same text is in [the repository](../releases/README.md) and on each release's page.

## Where to read more

- [Reruns on a schedule](reruns.md#told-when-a-run-ends): being told when a run of your own
  trigger ends.
- [PROTOCOL.md](../../PROTOCOL.md): `me.notifications`, `me.notifications.set`,
  `me.notifications.deliveries`, `me.notifications.handle.set`, `me.notifications.test`,
  `me.notifications.channel.put`, `.delete` and `.test`, `me.push` and its `devices`, and the
  watch's `notifications.event`.
- [Notification channels](../admin/notifications.md), for an administrator: making a chat
  channel, and the signature a relay checks.
