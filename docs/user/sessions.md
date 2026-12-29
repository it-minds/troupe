# Sessions

A session is one agent working in one directory, with a durable log: `active`, `dormant`
(stopped, log kept, woken when used), `read_only`, or `erased`. In the TUI `/new` starts
another beside it (`--private`, `--remote PROFILE`, `--only-me`, or `--branch` for a fork that goes on
from this one's conversation) and `/back` returns; `troupe resume latest` opens the newest
in the directory, and `troupe resume ID --headless "message"` runs one more turn on it and
exits ([command reference](cli-reference.md)). A session you erase reads
`erasure_pending` until the plane has destroyed its key. Erased on your machine, it is
erased at the plane too and goes from your machine once the key is gone; erased elsewhere,
the copy on your machine goes the next time your client signs your daemon in. Erasing one
on your machine needs that sign-in: without it the daemon erases nothing and says which
plane it is sealed at. In the desktop app the owner erases a session with **Erase this
session** in its backstage's card, under *Cannot be undone*, once they have typed its name.

A session on your machine whose agent cannot read something in its log does not wake: the
message you send is refused with what the agent raised. You can wake it anyway, with `w` in
the TUI, the composer's **Wake it anyway** in the desktop app, or `troupe resume ID
--repair`: each event the agent cannot read is skipped, the log keeps it and says so, and
the transcript shows "An event from … could not be read and was skipped" where it was.

Inviting somebody into a session, archiving, renaming and keeping one at the top, its task
list, and links into the desktop app are on [sharing a session by name](sessions-shared.md).

## Starting a session

Starting a session begins with the message (*New session*, `/new`). One sentence under
it says how it runs, "Runs on the platform with dev as build · everyone on core can open
it", each word a picker; the profile is the last used with room, else the first with room,
and a line says which. `@dev`, `#plan`, `/local` in the message set those and are removed
before the agent reads it; a full profile says *Queue it* and starts when a place frees,
saying *The pod is starting the session* once it has one and opening once that pod has it. If
two of your teams may use the profile you pick the team once (its budget pays); it is kept.
On the platform, *Only me, until I invite people* (`/new --only-me`, `troupe run
--only-me`) starts it as yours alone on the team's profile, marked *only you*, until you
[invite people](sessions-shared.md#starting-it-as-only-you). What a profile gives the session is on [profiles](profiles.md), and the terminal's screen
for it on [a new session](terminal-screen.md#a-new-session).

A session is started by a person, or by something on their behalf: a [trigger](reruns.md)
on the platform, another agent, or a [schedule on this computer](daemon.md#schedules-on-this-computer).
A row a schedule started says *on a schedule: NAME* in the terminal's list and *On a
schedule: NAME* in the desktop app's.

## How long a session lasts

A session is **Normal** unless you say otherwise: it sleeps when nothing runs, wakes when
you use it, and stays until you erase it. Two other lifespans are chosen in the same
sentence as you start it, or later in the desktop app's backstage, the pane the session
head's ⋯ opens (`/lifespan` in the terminal):

- **Throwaway**, for a short question: erased a day after it goes quiet, which is
  24 hours after it last worked by default (your administrator sets 1 to 168). Its row says
  when, *throwaway · goes in 18 h*. It is not erased while it is awake, while it waits on
  an approval or a question, while it is kept at the top, or before somebody has reviewed
  a trigger's run. Erasing takes the whole session: its log, its workspace, its key and its
  invitations; what it cost and the audit stay. It may publish an artifact, which outlives
  it, and remember things in your own memory, but it proposes nothing for a team's or the
  organisation's memory. The head offers **Erase now**, and **Keep it**, which makes it
  normal. `/new --throwaway` and `troupe run --throwaway` start one.
- **Persistent**, for a report you build over days: kept until you erase it, and never
  cleared away by anything else. It still sleeps, and costs nothing asleep. `/new
  --persistent` starts one.

Only a session's owner changes its lifespan. A fork is normal unless you ask otherwise,
whatever the session it came from. A session on your computer that is throwaway is erased
by the daemon in the same way, after the same window (`throwaway_erase_after_hours` in its
[configuration](configuration.md)); a private one is erased by the plane, which
holds its key.

## A sensitive session

A team session can become **sensitive** by what it read: your administrator's profile names
the tools whose data must not leave a session (a patients' records server, a folder of
personnel files), and the first call to one marks the session before it runs. From then on
the tools the profile refuses in a sensitive session (publishing an artifact, fetching a
page, pushing, proposing for the team's memory, whatever it lists) are refused when the
agent calls them, with a line in the transcript saying since when and by what the session is
sensitive; the agent is told so, and says what it could not do. Nothing clears the mark, not
you and not an administrator: the session is sensitive until it is erased. Giving it to your
team, inviting somebody or sharing what it published may be refused, or wait for a team
administrator's yes, as the profile says; the people who read it now go on reading it
([sensitive sessions](../admin/sensitive-sessions.md)).

A sensitive session is marked **sensitive** wherever its other marks are: in the session
list beside how long it lasts, as a tag in its head with since when and by what (*Sensitive
since 10:14: mcp.ehr.lookup read from it*), in a line under the head, in the console's lists
and in the terminal's status line. A call its profile refused is drawn as **refused**, not
failed, with the harness's sentence saying why.

You may mark one of your own sessions on the platform sensitive yourself, before it reads
anything or after: **Make it sensitive** in the session's backstage or on the console's *Your
sessions*, the *Sensitive* switch as you start it, `/sensitive` in the terminal (it asks
first; `/sensitive y` marks it), `/new --sensitive` or `troupe run --profile NAME
--sensitive`. Each asks once more, since it is one-way.

Where the profile asks a team administrator before a sensitive session is shared wider,
giving it to the team or inviting somebody answers that it is **waiting on a team
administrator**: nothing changed yet, and it applies as you asked the moment one of your
team's administrators allows it on the team's *Waiting shares* in the console. They may also
refuse it. A link cannot wait, so none is made; invite the person by name instead.

### On your own computer

A session on this computer becomes sensitive the same way, by a call its rules name, and
stays so. The rules come from two files: what your organisation sets under `enforced:` in
its managed file, which you cannot change, and a `sensitive:` block in your own
`config.yaml`, which may add to them and never take from them:

```yaml
sensitive:
  marked_by: ["read_file(~/hr/**)"]   # added to the organisation's
  deny: ["mcp(chat.*)"]               # added to the organisation's
  sharing: deny                       # tighter than the organisation's word; looser is ignored
```

A project's `.troupe/config.yaml` sets none of it. *This computer* in the desktop app, and
`/settings` in the terminal, list the rules in effect with where each came from, and
`troupe config --explain sensitive` says the same. A sensitive session here is refused what
`deny` names when its agent calls it, and the daemon refuses on its own side as well:

- publishing an artifact from it, where `deny` names `publish_artifact`, whether its agent or
  your *Publish…* asks;
- proposing anything for a team's or the organisation's memory, whatever `deny` says;
- offering it for steering from another device, or inviting somebody into a private one,
  where `sharing` is `ask` or `deny`. On this computer `ask` refuses too: no team
  administrator answers a request from a person's own machine;
- a call the daemon makes to one of your servers for it, which marks it where `marked_by`
  names the call and is refused where `deny` does.

You may mark one by hand, one-way: **Make it sensitive** in its backstage, or `/sensitive` in the
terminal.

## Raising a session to the current configuration

A session on the platform runs on the bundle version its profile's channel had when it
started, and keeps it when your administrators publish a newer one: its agents, skills and
servers do not change under it. The session panel says which (*Configuration v12 · v14 is
current*), and `/bundle` in the terminal. Its owner moves it to the current version with
*Update* (`/bundle update`): the conversation, the goal, the task list and the files stay,
and the agent is told once that its configuration moved. While the agent works the update
waits and happens when it is done; a sleeping session takes it when it next wakes. It is
refused, saying why, when the new version no longer has the agent the session runs as.
There is no going back to an older version; an administrator republishes the old content
instead, and you update to that.

## A session whose agent is gone

When a profile stops offering the agent a session on the platform ran as, the session is
parked: you can read everything it did, and it is read-only. The session list says *parked:
its agent is gone*. Its owner moves it to an agent the profile offers now, and it wakes as
that agent. In the terminal `/agent` alone says which agent is gone and lists the ones to
move it to, and `/agent build` moves it to `build` and wakes it; the desktop app has a
button for each agent in the composer's place. Anybody else who tries is told that only its
owner moves it.

## A session that cannot wake

When the platform cannot wake a session on its pod, say because its saved files are missing
from storage or would not unpack, the session's page says so under its head: *Could not
wake: its workspace archive is missing from storage. Tried 3 times, next in 4 min.* The
platform tries again by itself, waiting twice as long after each failure, up to ten minutes
between tries. **Try again** tries now and starts the wait over; in the terminal the status
line says the same and `/retry` tries now.

A cause that trying cannot change, files that would not unpack or would not decrypt, parks
the session after three tries: it is read-only, its history stays readable, and the page
says what failed. Nothing wakes it again; an administrator sees why in
`admin.sessions.list`.

## Private session

A session on your machine sealed under your own key, listed by the
plane and opened from another device: `troupe --private`, or *Keep it private* in the
desktop app, which uses your account on this computer once you sign in. Your client hands the daemon its
sign-in to the plane, again as it renews it and after the daemon restarts, and the daemon
keeps it in memory only; one started while it had none is sealed once it has. Signing out
(`troupe logout`, or *Sign out* in the desktop app) takes it back, and nothing is sealed
until you sign in again, when each private session carries on where it stopped. One with
nothing running goes dormant on its own a while after you stop looking at it, even while
it waits on your answer, so it does not keep the daemon up; answering later wakes it, and
the turn carries on.

A private session another of your devices sealed last is listed as on that device, and
you claim it to go on with it here (`c` in the terminal's picker, *Claim* in the desktop
app). Where that device sealed events this computer's copy never had, the claim is refused
rather than make two histories of one session; you may then have the plane's copy restored
over this one (`c` again, *Restore and claim*): this computer's copy is kept aside under
the session's own folder, `diverged/`, and goes only when the session is erased.

If your sign-in's subject changes (your organisation switched the claim it knows you by), your
private sessions on a computer are yours again once it is linked to your account anew:
`/unlink yes` in the terminal, or *Stop using my account here* and then *Use my account*.

## Local only

**Local only** is a promise the daemon keeps, not only the client: the desktop app's
**Use this computer only**, or `local_only: true` in your own config for `troupe`
([settings](configuration-settings.md)), tells the daemon when the client connects. For the
sessions that client runs the daemon then calls no plane: `remember` to your own memory is
refused and offers the repository's, a session is not offered for steering, and it reads
the memory this machine already holds, as its first `instructions_loaded` says. A private
session such a client gives work stops sealing to the plane from that turn and is listed
*not syncing*, under Local only; it is sealed again, what happened meanwhile included, once
a client not in Local only gives it work. While every
client attached is in Local only, the daemon's own checks with the plane wait too.

## Steering from another device

A session on your machine you offer to the plane you are
signed in to, so you can follow and steer it from the desktop app or the console on
another device (the console's *Mine*, which anybody the plane knows signs in to, not only
its administrators): `/steer on` in the terminal, or *Steer from elsewhere* in the session's
head in the desktop app. Name the people who may steer it too (`/steer on
bea@example.com`), or only follow it (`cy@example.com:observe`). Your machine keeps one
connection to the plane while it is offered and nothing listens on it; your rules and
approvals hold for every prompt, and an approval answered from elsewhere is for that one
call. Elsewhere it is listed as *Remote*, with *Offline since …* while your machine is
away, as soon as it is offered, withdrawn or goes away, since the plane tells the desktop
app and the console rather than being asked again; the desktop app names who is steering
your session as they arrive and leave; in the terminal, HQ (`/remote`) lists the sessions offered to you beside the plane's,
as `laptop` rows, and opens one to steer it. Who joins and leaves is said in the session's
window, and the status line names who is there. At your first offer the daemon signs in
for itself and keeps that sign-in in your computer's credential store, so the offer stays
online after you close the terminal or the app, and the daemon does not stop while
something is offered. After a restart the offer comes back where the daemon starts when
you log in (`troupe daemon login on`); otherwise it is shown as offered *until this
machine restarts*, and comes back only once something starts the daemon again. `/steer
off`, or *Withdraw*, ends every remote view at once; with
the last one withdrawn, signing out or `troupe logout`, the daemon lets its sign-in go.
Your team's administrators may turn offering off for the team.

A private session is offered only after you say yes to what that means
([a private session](sessions-shared.md#a-private-session)).

## Goal and loop

`/goal <text>` in the TUI sets what the session works towards; the
agent sees it on every later turn until `/goal clear`, and it survives a restart. `/loop
[n]` lets the session work towards it on its own for up to `n` turns (10 unless you say,
`loop_max_iterations`). Each turn ends with the agent saying whether the goal is met, and
the loop stops when it is, at the limit, after three failed turns in a row, when the
budget asks you, or on `/loop stop`. The status line shows how far it has got, and you can
keep typing while it runs.

## Approvals

A call that asks ([which ones](configuration/permissions.md)) stops the session at that
one call, which waits for allow, deny or allow-for-this-session; in the terminal the keys
are on [its screen](terminal-screen.md#keys). Anyone attached
with control rights can answer; the first answer wins and everyone is told who gave it.
Publishing an [artifact](artifacts.md) asks too, and the approval is where you say whom it
is for: the agent proposes an audience only when you named one, and otherwise you choose
it there, whatever your permission rules or `--auto-approve` say.

## Budget

Limits on turns, tokens and working time, plus your team's money budget on the plane.
When one is reached the agent says which and asks, or stops where the session's terms set a turn, token or time limit, as a trigger's may; it never silently continues. A money budget in the terms stops the run when it is spent.
The question says what the session has used and spent, and you answer with how much more
and for how long: pick a size for this run, this session or this workspace (which writes
it to the repository's `.troupe/config.yaml`, so the next session there starts with it),
or type an amount (`+25`, `+50k tokens`, `+15 min`, with `session` or `workspace` after
it). "No limit this session" lifts the limit it asked about for the rest of the session,
and the others still ask. Apart from the budget, a tool that fails ten times in a row
stops the turn and asks whether to go on, even with every limit lifted.

## What a session used

The desktop app's backstage has a **Tools** pane: what the session's agent may do and what
it did, in one table. Each tool the session's agents called (the built-ins, a client's own,
and each MCP server's under the server's name) with how many times and, where any did, how
many failed, and beside it the per-tool rules that name it: a team session's profile's, as
the plane gives them, or for a session on this computer your configuration's. A tool a rule
names that nobody called is listed at no calls, so a refused tool shows beside the ones
used. Under the table, each skill read through the `skill` tool with how many times, and the
MCP servers the session has: its profile's, with whose credential each is called, or your
own on this computer, as the session's head lists them. The counts are the whole session's, its subagents' calls too, kept by
the harness, so a session opened from its summary or joined late says what one followed
from the start says, and they rise as calls end. A call the harness ended itself, by a
cancel or a restart, is a call and not a failure. A session on a server from before the
counts says it counts from its last summary on. The terminal does not show them.

## Repositories

On a profile that allows GitHub, a new session on the platform offers your team's
repositories after the profile ("… with dev [on no repository] as build"); pick one or
several, with a branch where it is not the default (`owner/name@branch`), up to as many as
the profile allows. In the terminal it is `/new --repo owner/name[@branch]`, once for each,
and `troupe run --repo`. A profile that does not allow GitHub offers none, and one your team
does not list is refused, saying why. The first is cloned at the top of the session's
workspace, each other one in its own folder, `owner/name`, and the agent is told where
each is from its first turn.

While it runs, its owner attaches another (*Attach a repository* in the session's
Backstage, `/repo add owner/name[@branch]`), cloned without a restart, and takes one off
(*Take off*, `/repo remove owner/name`), which deletes its folder; the agent is told either
way. `/repo` lists them. Nobody else may, and a repository being pushed to is taken off
once the push is done. The list of sessions shows the first and how many more.

The agent pushes its work on each to a branch of its own, opens a draft pull request,
reads CI on it and pushes fixes, as your organisation's GitHub App and never as you,
naming the repository where there are several, and leaves the draft for a person; where it
may push and when it stops are [the fix loop's rules](../admin/github-runs.md#the-fix-loop).
Each push and pull request link is in the transcript, and Backstage shows each
repository's branch, last commit and pull request.

## A file you hand a session

`/upload <path>` in the terminal, or a file dropped on the desktop app's window or picked
with the message box's **+**, puts the file into the session's workspace at
`session:/<name>` before your message goes, and the message says where it landed. Any
file goes: a text file as its text, anything else, a zip or a picture, as its bytes, and
the line then says its size ("uploaded export.zip (3.2 MiB) to session:/export.zip"). A
file that is not text is bounded by three quarters of what the session's server takes in
one message, 12 MiB on the platform; the refusal says the limit. The agent's `read_file`
names such a file with its size rather than reading it as lines; its shell unpacks or
inspects it.

## A file you and the agent both change

A file you put into a session, with `/upload` in the terminal or by adding it to a message
in the desktop app, is not written over a change made since you last read or sent it. If
the agent, or somebody else on the session, changed that file in the meantime, nothing is
written and you are told so: in the terminal `/save <path>` reads what it holds now, in the
desktop app the file's place under *Files*. Read it, then send yours again. A file you have
not read or sent before is written as it always was.

The agent is held to the same rule. Its `write_file` and `edit_file` refuse a file that
changed since it last read it, and show it what the file holds now, so it writes from your
change rather than over it. On your own computer `refuse_stale_writes: false` in your
`config.yaml` turns that off; on the platform a worker profile's `refuseStaleWrites: false`
does ([profile options](../admin/profile-options.md)).

### Editing a file in the app

In the desktop app, and in the app in a browser, a file chosen under *Files* opens in a code
editor beside the list: its language highlighted, each file in a tab of its own, a dot on a
tab with changes not yet saved. **Ctrl+S** (**Cmd+S** on a Mac) saves, **Ctrl+F** finds,
**Ctrl+G** goes to a line, and **Ctrl+K** still opens the command palette while the editor
has the keys.

A save goes only over the file you opened. If the agent, or somebody else on the session,
changed it since, nothing is saved: the file as it is now is shown under the editor, yours
stays in the editor, and you choose. **Keep mine** saves yours over that change; **Take the
file's** puts the file as it is now in the editor and drops yours; **Copy mine** puts yours
on the clipboard first. Nothing is merged for you. When the agent changes a file you have
open without changes of yours, the editor shows the new text at once; when you have
changes, the tab is marked and offers to reload it.

A file opens read-only, and the editor says why, when you follow the session rather than
steer it, when it is past 1 MiB, when it is not text, and for the scratchpad's documents.
The editor is a page of its own: in a browser it comes from the platform's artifacts host,
like a published page, and reads and saves only through the app, never holding your
sign-in. A platform with no artifacts host shows files as text, read-only. The terminal
client is unchanged: `/upload` and `/save` as above.
