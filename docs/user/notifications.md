# Notifications

Troupe tells you when something needs you or has finished while you are not looking: a
notification that says what happened and opens its session when you press it. It never
carries what the session said.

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

## Who sends them

- **Your platform sends its own.** A session on the platform tells its owner that it waits
  for them, ended a turn or stopped a loop, and a trigger's run tells the people it names
  that it ended. The platform says so itself, whether or not an app of yours has that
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

## What became of each one

Your platform records every notification it sends you: what it was, where it went (**in the
app**, **in your browser** or in a chat channel, by its name) and how it ended. **Notifications** lists your last ones under
*What your platform sent you*:

- **Told**: an app or a browser of yours took it.
- **Not told**: it was tried three times, the second about ten seconds after the first and
  the third about thirty seconds after that, and nothing took it. The reason is beside it,
  most often that no app of yours was open then. The session's list still says what happened.
- **Gone**: the browser it was for no longer takes Web Push, and the platform has forgotten
  that browser; or the chat channel answered that it no longer exists.
- **Being tried**: it is between two attempts.

Nobody else reads this list, an administrator included. A notification is told once on each
channel however often the session says the same thing, so a question asked again when a
session wakes is not news a second time.

## Where to read more

- [Reruns on a schedule](reruns.md#told-when-a-run-ends): being told when a run of your own
  trigger ends.
- [PROTOCOL.md](../../PROTOCOL.md): `me.notifications`, `me.notifications.set`,
  `me.notifications.deliveries`, `me.notifications.handle.set`, `me.notifications.test` and
  the watch's `notifications.event`.
- [Notification channels](../admin/notifications.md), for an administrator: making a chat
  channel, and the signature a relay checks.
