# Notifications: channels, and news

Beside the app and the browser ([web-push.md](web-push.md)), the plane can tell people of
their sessions and runs in a chat channel, or post to any system that takes JSON: a
**webhook channel**. An administrator makes one with a URL the chat tool gives and a preset
that says the shape it takes; each person chooses, on their own **Notifications** page,
whether they are told on it and of what ([notifications.md](../user/notifications.md)).
Swapping Teams for Slack is a new URL and another preset. Troupe has no code for any chat
tool, holds no bot token and maps no accounts.

## Off until you turn them on

The setting `chat_channels` (**Chat channels**, under *What people are told away from the
app* on **Policy and settings**) is off by default, because the part people choose from is
being redesigned (an administrator sets the connection up, a person only opts in). While it
is off:

- nothing is posted to any webhook channel, the organisation's, a team's or a person's own,
  and no delivery to one is recorded;
- `initialize` says neither `notification_webhooks` nor `notification_own_webhooks`, so the
  apps show no chat section; `me.notifications` lists no `webhooks` and no `own_most`; and
  `me.notifications.handle.set`, `me.notifications.test` and
  `me.notifications.channel.put`, `.delete` and `.test` answer `method_not_found`, as a
  plane without them does;
- the channels themselves stay: the console's *Notification channels* lists, makes, tests
  and removes them, with a note at the top that nothing is posted until the setting is on,
  so a connection can be set up ahead of time; `admin.notification.channel.*` works as
  before.

Turned on, everything is as described below, with the choices and handles people made
before kept. A plane that posted to chat channels before this setting existed must turn it
on after upgrading, or its channels go quiet.

## What is sent

The same events the app is told of, for the people who chose the channel: a session waiting
for the people who may read it, a turn that ended, a loop that stopped, a trigger's run that ended or failed.
**Lifecycle, never content**: what happened, in a line the plane writes, the session's team,
id and title, a link that opens it, the person's name and their handle on the channel, and
when. Never anything a session said. The one exception is a channel you mark as
[accepting content](#channels-that-accept-content), which agents may also post to.

- **A team's channel** is told the events of that team's sessions and runs; **the
  organisation's**, everybody's. A team admin makes their teams' channels, a platform admin
  any.
- **Off by default.** A person who chose nothing is not told on a channel unless you made it
  **On for everybody who has not chosen** (`default_on`): a chat channel is read by others.

## Making one

On the console, **Integrations**, *Notification channels*: a name, the URL, the team (or the
organisation), the preset, and whether it is on by default. Or `admin.notification.channel.put`;
`admin.notification.channels.list` lists them, and `admin.notification.channel.delete` removes
one with everybody's choices for it and its key.
A new channel is made with its **signing key**, shown once: keep it where the relay that
checks it can read it, or ignore it for a chat tool, which does not check. A relay that
issues its own key can be given it instead (`secret`, `whsec_` and base64).

### Microsoft Teams (Workflows)

1. In the Teams channel, **...** > **Workflows**, and the template *Post to a channel when a
   webhook request is received*. Name it, pick the team and channel, and copy the URL it
   ends with.
2. Make the channel with that URL and the preset **teams**: a message whose one attachment is
   an Adaptive Card 1.4, with the title, the summary, who it is for, the team, the session's
   title and state, and *Open the session*.

### Slack

1. In a Slack app of your workspace, **Incoming Webhooks**, *Add New Webhook to Workspace*,
   pick the channel, copy the URL.
2. Make the channel with that URL and the preset **slack**: `text` for the notification line,
   and `blocks`, a section and a context.

### Rocket.Chat

1. **Administration** > **Integrations** > **New** > **Incoming**: enabled, the channel to post
   in, the user to post as, no script. Save and copy the webhook URL.
2. Make the channel with that URL and the preset **rocketchat**: `text` and `attachments`.

### A relay, or anything else

The preset **troupe** posts every placeholder under its own name, a flat JSON object, for a
relay or any system that reads JSON. A relay checks the signature (below) before it trusts
what it was sent.

## A template of its own

`admin.notification.channel.presets` lists each preset's template with the vendor format it
follows and the date that format was taken from; the console's **Copy into a template** puts
one in the form to edit. A template is a JSON object in which a placeholder stands only
inside a string, and is filled JSON-escaped, so no value can end its string or add a field:

`{{event}}`, `{{title}}`, `{{summary}}`, `{{link}}`, `{{team}}`, `{{session}}` (its id),
`{{session_title}}` (empty where the session has none), `{{trigger}}`, `{{state}}`,
`{{person}}` (the display name), `{{handle}}` (what the person entered for this channel,
empty where nothing), `{{at}}`.

Beyond JSON, a preset escapes what its chat tool reads as markup, in every value but
`{{handle}}` (how a person asks to be mentioned) and `{{link}}`. **slack** turns `&`, `<` and
`>` into `&amp;`, `&lt;` and `&gt;`, so a session title like `<fix> & <test>` shows as written
and never becomes a link or a mention. **rocketchat** puts a backslash before `\`, `*`, `_`,
`~`, `` ` ``, `[`, `]` and `>`, which its Markdown reads as emphasis, code, a link or a quote.
**troupe** and **teams** escape nothing more: their texts are not markup. A template of your
own is filled JSON-escaped alone; where it is a copy of the Slack or Rocket.Chat preset,
a title with markup in it shows as that chat tool reads it.

A template is refused when it is saved, with the line that says which placeholder broke the
rule or where: one outside a string (`"n": {{event}}`), one that is not on the list, one in
a key, a document that is not JSON. **Preview** shows it filled with a sample event; **Send
a test** posts that sample to the URL once, signed (`admin.notification.channel.test`).

A mention: Slack notifies a person only for `<@U0123ABC>`, their member ID, which they enter
as their handle. The `teams` preset mentions a person who has entered a handle: the card
carries the `msteams.entities` mention with the handle as the id, so it must be the e-mail
address or UPN Teams knows them by, and names nobody in the text where none is entered. The
plane keeps no account mapping; the handle is what the person typed. A template of your own
is one template for everybody, so it mentions only if every person of the channel has entered
a handle.

## Channels that accept content

An event says a run ended, never what it found. To let an agent post that, turn **Accepts
content** on for an organisation's or a team's channel (`accepts_content` in
`admin.notification.channel.put`). A person's own webhook cannot be marked. A template of
your own needs `{{summary}}`, which is where the text goes.

An agent then posts with the tool `post_to_channel {channel, text, title?}`, on a pod and on a
computer signed in to the plane. It asks a person first; a rule may allow one channel,
`post_to_channel(finance)`, which is how an unattended run posts. The text is plain, at most
3,000 characters and never cut; in Rocket.Chat `@all` and `@here` reach nobody. A session
posts at most 20 times in 24 hours, a person's computers 100 times. A call is sent once: a
failure is told to the agent and nothing is retried.

- **Sensitive sessions are refused** unless the channel also has **Also from sensitive
  sessions** (`accepts_sensitive`), and never where the profile's `sensitive.deny` names
  `post_to_channel`.
- **Anybody in the chat reads it**, and a prompt injection could ask an agent to post. The
  approval, the rule by channel name and your mark are what hold that back; a run with an
  allow rule has the last two alone.
- **It works while chat channels are off**: that setting holds back what people choose to be
  told, and this mark is yours.
- **The audit** has `channel.post` with the channel, the session, the agent, the bytes and
  the outcome, never the text.

## The signature, for a relay

Every post carries the [Standard Webhooks](https://www.standardwebhooks.com/) headers over
the raw body:

| Header | Value |
|---|---|
| `webhook-id` | The same for one event and person across retries, different for each person |
| `webhook-timestamp` | Unix seconds when it was sent |
| `webhook-signature` | `v1,` and the base64 HMAC-SHA256 of `<webhook-id>.<webhook-timestamp>.<body>` under the channel's key |

The key is the `whsec_` value the channel was made or rotated with, base64 after the prefix.
Any Standard Webhooks library checks it; refuse one more than five minutes off your clock,
and one whose `webhook-id` you have already taken. **Rotate** on the console, or
`admin.notification.channel.key.rotate`, gives a new one, shown once, which signs from the
next post. The key is in OpenBao's transit engine as `troupe-channel-<id>`, and the plane
asks transit for each signature without ever reading it; the grant is
`troupe-plane-trigger-signatures` ([openbao.md](openbao.md)), which covers these keys too.

## Delivery

A post has ten seconds for an answer. A 2xx is told. A 5xx or no answer is tried again, three
attempts in all, ten and then thirty seconds apart; a 429 waits what its `Retry-After` asks
where that is longer. **A URL that answers 404 or 410 to every attempt is gone**: the channel
is marked *Gone* on the console and nothing more is posted to it until it is given a new URL,
which clears it. Any other answer ends the delivery `undelivered` at once, with the status.
A delivery whose plane stopped between two attempts is ended `undelivered`, with that as the
reason, once ten minutes have passed with no attempt (the scheduler's tick does it, so within
half a minute of a plane that is back); it is not tried again, because a chat tool may not
take a repeated `webhook-id` as the same message.
Each person sees their own deliveries on their **Notifications** page; an administrator sees
nobody's.

**A person's own webhooks** (up to three each, made on their **Notifications** page with
`me.notifications.channel.put`) are channels like these, scoped to that person: told their
events alone, held to the same URL rules and egress allowlist, signed the same way with a
transit key `troupe-channel-<id>` under the same grant. They are in no listing of yours, the
console, `admin.notification.channels.list`, the export or the egress report, and nothing
shows their URLs: a person's direct message is theirs. Their names are the person's name for
one, a dot and eight hex characters, which no channel of yours can be. A person who is
removed takes theirs with them; their transit keys stay in OpenBao, signing nothing.

The URL is held to what a trigger's `notify_url` is
([security.md](security.md#what-it-never-does)), checked at save and again at every post. A deployment that restricts the plane's egress must allow
the chat tool's host. The listing shows the URL's host and never the rest: at Teams, Slack
and Rocket.Chat the URL is itself the credential that posts to the channel.

## On a gitops plane

A repository holds the channels as `NotificationChannel` resources, one per channel, named as
it is ([gitops.md](gitops.md)); the console's form is then locked, and
`admin.notification.channel.put` and `admin.notification.channel.delete` are refused as
`managed_by_gitops`:

```yaml
apiVersion: troupe.dev/v1alpha1
kind: NotificationChannel
metadata:
  name: eng-teams
  namespace: troupe-system
spec:
  team: engineering
  preset: teams
  defaultOn: false
```

`spec.template` takes a template of its own instead of a preset. **The URL and the key are
never in a resource.** Set the URL with `admin.notification.channel.put` naming only `name`
and `url` (the console's form takes it too); until then the channel posts nothing and the
pass reports `no_url`. The key is minted when the pass makes the channel and shown to
nobody: rotate it to have one shown, as a relay needs. A resource that goes takes its
channel, everybody's choices for it and its key with it. `admin.profiles.export` writes a
manifest of each channel, without either.

## News

Separate from the channels above: a platform admin tells everybody in the organisation
something, in the client they have open: planned maintenance, a new profile, a change of
rules. A message shows from a time you set until it is retired, and each person puts it
away for themselves.
What a person sees is in [the user's page](../user/notifications.md#news-from-your-organisation).

### Writing a message

In the console, **Govern → News**, **Write a message**:

| Field | What it is |
|---|---|
| **Title** | One line, at most 120 characters. |
| **Message** | Markdown, at most 4000 bytes: paragraphs, lists, bold, links. The app draws it and loads nothing from it, so an image is not shown. |
| **How it is shown** | *A card* (`info`) sits at the corner of the app and may be left open while a person works. *Important* (`important`) is shown over the app, to be answered before anything else. Keep it for what nobody may miss. |
| **Show from** | When it begins to show, asked in your own time zone. Blank is now. |
| **Retire at** | When it stops showing. Blank is until you retire it. |

**Preview** says what publishing does, and **Publish** sends it
(`admin.news.put {attrs: {title, body, tone, show_from, retire_at}}`). Everybody with the
desktop app or its web build open is shown a message that shows now at once; everybody
else when they next open it. More than one is shown one at a time, the important ones
first, with a count.

### The list, changing and retiring

The page lists every message (`admin.news.list`), those showing first, then the scheduled,
then the retired:

- **scheduled**: its start has not come. Nobody is shown it.
- **showing**: between its start and its end.
- **retired**: its end has come, or you retired it.

The state is worked out from the two times each time it is asked; nothing flips it. Each
row says how many people put the message away, never who.

**Change** edits a message (`admin.news.put {id, attrs}`): only what you change is sent,
people who already put it away are not shown it again, and a retired message with a later
end, or none, shows once more to those who had not. **Retire** ends it now
(`admin.news.retire {id}`): it leaves the app of everybody who has it open, and a
scheduled one is never shown.

### What to know

- **Who.** A platform admin writes, lists and retires. A team admin does none of the
  three, because a message goes to the whole organisation; there is no way yet to aim one
  at a team.
- **Gitops.** News is not configuration. A plane whose profiles and triggers a repository
  holds writes news from its console as a direct one does.
- **The audit.** `news.put` and `news.retire`, on the message's id, with its title, tone,
  window and the size of its body, never its text.
- **A dismissal is the person's**, kept on the plane, so a message read on one machine
  stays read on the next. A person may also put a message off (**Later**), which lasts
  until their app starts again and tells the plane nothing.
- **Clients.** The desktop app and its web build show news. The terminal client does not.
  A client from before news shows none, and a client that has it asks a plane from before it
  for none.
