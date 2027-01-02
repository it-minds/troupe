# Reruns on a schedule

When you publish a report built from live data in a session on the platform, Troupe may ask,
in the chat, whether to rerun it on a schedule. Say yes and the report is made again at the
times you chose, each run publishing the next version of the same
[artifact](artifacts.md), as you and on your budget. This page says when Troupe asks, what a
yes makes, and how to answer from each client; and how to put a prompt of your own on a
schedule under the same rules ([below](#a-schedule-of-your-own)). The protocol calls the
question a proposal (`proposal_made`, [PROTOCOL.md](../../PROTOCOL.md)); the screens ask it.

## When Troupe asks

At the end of a turn, never in the middle of one, when all of these hold:

- the turn published an artifact (`publish_artifact`);
- earlier in the session, a tool read live data: a page fetched (`web_fetch`), an MCP
  server's tool, or a command from the shell such as `curl`, `psql`, `sqlite3`, `gh` or
  `kubectl get`;
- the session runs on the platform and you started it: a session a trigger or another agent
  started already recurs, and a session on your computer is not offered one (a prompt on a
  schedule there is a [schedule on this computer](daemon.md#schedules-on-this-computer));
- your team lets members schedule (on unless a team admin turned it off), you said neither
  "never" for this report nor hold five such reruns in the team, and no trigger reruns this
  artifact already.

It asks once about each report while a card is open, and asks again only where your answer
left it open: after **Not now**, at the next publish of the same report; after a yes that
only gave you a file to commit, once the platform holds its triggers itself. **Never** or a
yes that turned the rerun on closes it. Where a publish could have led to the question and
did not, a line in the chat says why: you answered on a date, a trigger reruns it already,
your team does not let members schedule, or what else the platform said. Nothing waits for
your answer: the session goes on, and you may answer later or not at all. Only you, the
session's owner, answer; anybody else in the session reads that you were asked.

## Asking your agent

Ask in the session, "put this report on a schedule every Monday", and the agent raises the
same question as a card (the tool `propose_rerun`), with the same draft and the same checks,
whenever you ask, not only once. It schedules nothing itself: the card is yours to answer.
Where nothing could be turned on (your team does not let members schedule, you hold five,
the profile would stop a run, or the platform keeps its triggers in a repository), the agent
tells you why instead, and no card appears. It never offers one unasked.

An administrator reads on the console's Sessions page whether a session was asked, when, and
what was answered.

## What it proposes

- **When**: from your own words in the turn ("every Monday", "daily", "weekdays",
  "monthly"), else every Monday at 06:00 UTC. You change it before saying yes: every day,
  every weekday, every week on a day, every month, at an hour UTC, or a cron of your own.
- **What each run is asked**: what you said, then the steps that made the report, in order:
  what was read, the files written and the commands that succeeded, from the turn that
  published it back to the nearest turn that read live data. At most 8 reads and 20 steps,
  the nearest the publish kept, and the card counts what was left out. The last line
  publishes the result as the next version of the same artifact, for the same people. You
  may edit it: check it for a password or a token typed on a command line, since the plane
  keeps it and a team admin can read it.
- **Which files a run starts on**: a copy of those the last published version left, the first
  run's taken from this session as they are when you are asked
  ([Afterwards](#afterwards)).
- **What it runs as**: your own principal in the session's team, sponsored by you, so each
  run spends your budget first, as a sponsored principal's does
  ([bundles-and-triggers.md](../admin/bundles-and-triggers.md#a-persons-own-triggers)); up to
  $1.00 a run unless you change it. Each run asks you to review it, and you are told of each.
- **What each run may do unasked**: publish the next version, the reads and file writes of
  those steps, and the programs their commands ran, nothing else. A step that saved a server's
  answer to a file names the file, and the run may write that file. The card names them. A
  program allowed is allowed whole: `node` or `bash` runs any script. A command a rule
  cannot cover (a substitution, a here-document) is marked in the prompt, and the run may
  save it under `rerun/` and run the file. Where the profile asks before or denies one of
  these, Troupe says so and offers no rerun, since nobody would be there to answer; a rule
  narrower than a program, such as `shell(npm publish)`, does that only where a recorded
  command matches it, and holds in the run all the same.

## Answering

- **Desktop app and web app**: a card in the chat, its headline the question. **Turn on**
  makes it; **Not now** leaves it until the report is published again, or you ask your agent;
  **Never for this report** stops it being
  asked about that report again, in any session. Afterwards a line says what you did.
  **Run it once now**, a box that is off until you tick it, also starts one run as the card
  is turned on, to check the draft; it spends what a run spends. The line then says how that
  run went, and where it did not start the rerun is on all the same.
- **Console**: the same card in your own session: **Open here** on Your sessions, under
  Sessions › Mine.
- **Terminal**: a line with the question, then `/proposal yes`, `/proposal yes now` to run it
  once too, `/proposal later` or `/proposal never`; `/proposal` alone says what is open.

Your agent is told at its next turn that the rerun exists, so it does not offer one again.

## Afterwards

The rerun is a trigger of your team's, named after the report. A team admin sees it, changes
it or stops it on the console's Triggers page, where it is marked as yours. Where the
platform keeps its triggers in a repository, Turn on makes nothing: it gives you the
`Trigger` file to commit there, which a team admin completes with a principal
([triggers-from-a-repository.md](../admin/triggers-from-a-repository.md)). The rerun is not
on until that file is committed and applied, and the session says so. Keep the name it has:
the plane finds the files by it.

**Each run goes on from the last.** It starts on a copy of the files the last run that
published left when its session went to sleep, and on the same repositories, with a log of
its own: no conversation is carried, and your session is not changed. A run that publishes
nothing does not move where the next one starts, and its record says it ended without
publishing a version. A run is as sensitive as the session it started from. The session
whose files the next run starts from is not erased by the sweep; if somebody erases it, the
next run fails and says so, rather than starting empty. A team admin can open a run's
session, and so read the copy. A run's record names the session it started from.

**What a run did.** A run's line under **Runs** says how many calls it made to each server
and tool and how each ended, under *What it did, counted by Troupe*, apart from *What the
agent reported*. A run that finished with a failed call says *finished with problems*, and
the notice that it ended says how many failed. In the terminal, `/trigger runs NAME` lists
the newest ten with the same two. A run whose prompt was never run says so.

## Reruns turned on before runs carried files

The first time one runs, it starts on the newest files of the session it was turned on in,
with the prompt it has, and it carries on from what it publishes. Only where that session was
erased, or holds no files, does it start empty, and the lists say *starts with no files*. To
give it files then, remove it and ask for it again in a session that has them.

## A schedule of your own

Any prompt may run on a schedule as you, a nightly summary of a repository or a weekly look
at a dependency list, without a report first. It runs under the rules a rerun runs by: as
your own principal, on your budget, with nobody there to answer a question, so it does only
what you let it do unasked, and each run asks you to review it.

- **Desktop app and web app**: **New** on **Your triggers**; **Edit** on one you put.
- **Console**: **New** on Your triggers, under Your sessions on Sessions › Mine; **Edit** too.
- **Terminal**: `/trigger new` opens the fields in your editor, what each run is asked under
  the line of dashes; save and close to make it. `/trigger edit NAME` opens one you put.

You say its name, the profile it runs on and which agent (or the profile's own), when (the
same choices as a rerun: every day, every weekday, every week on a day, every month, at an
hour UTC, or a cron of your own), what each run is asked, what one run may spend, and what
it may do unasked, ticked from what the profile allows already. A tool the profile asks
before or denies cannot be ticked: the plane refuses it by name, since nobody would be there
to answer. The five you may hold in a team count these with your reruns; where your team
does not let members schedule, it is refused, and where the platform keeps its triggers in a
repository you are given the `Trigger` file to commit instead. A rerun keeps the prompt its
session drafted: switch it off or remove it, and put a new one of your own.

## Told when a run ends

Tick **Tell me when a run ends** on a trigger of your own and each run that ends is a
notification in the desktop app and the web app while one is open, which opens the run's
session. Where your platform has Web Push on, a browser of yours is told with the app closed
too, once you choose **Tell this browser** under *With the app closed* on **Notifications**
([notifications.md](notifications.md#with-the-app-closed)). The notification says which run
ended and how, never what its session said.

A trigger somebody else wrote may name you too. Whether you hear of its runs is yours to
say: **Notifications** in the desktop app and the web app has a row for a run that ended and
one for a run that failed, beside those for a session that waits for you, a turn that
finished and a loop that stopped. What you choose there for your platform is kept with your
account, so it is the same in every app you sign in to, and it changes nothing for the
others the trigger names. The rows for the sessions on this computer are kept on it.

## Running one now

A trigger of yours need not wait for its time. **Run now** on its row in **Your triggers**
(the desktop app, the web app and the console), asked once more, or `/trigger run NAME` in
the terminal, starts one run of it there and then: an ordinary run, on its budget and under
what it may do unasked, listed as its last run, asking you to review it and telling you when
it ends as a scheduled run does. Its schedule is unchanged. One that is switched off does
not run; switch it on first. One with a run still going does not start a second: it says so,
and the desktop app and the web app offer to open the run that is going.

## Stopping what you turned on

It runs as you and spends your budget, so it is yours to stop without asking anybody:

- **Desktop app and web app**: **Your triggers**, under *On the platform* in the rail, lists
  each one with whether it is on and when it runs next, how its last run went, and what a
  run may spend. **Switch off** stops it running until **Switch on**; **Remove** takes it
  away for good, asked once more, and the sessions its runs made stay. The line in the chat
  where you said yes says whether it is on, with the same buttons under it.
- **Console**: **Your triggers** under Your sessions, on Sessions › Mine, with the same
  controls.
- **Terminal**: `/triggers` lists them; `/trigger off NAME`, `/trigger on NAME` and
  `/trigger remove NAME` change one (`TEAM/NAME` where two teams have one). `/proposal`
  with nothing open says how what you turned on in that session stands.

Only a trigger your own yes made, or one you put, is yours to change; anybody else's, a team
admin's among them, is refused with whose it is. A removed one no longer counts against the
five you may hold in a team, switched off or on alike. Where the platform keeps its triggers
in a repository a switch is refused, as an administrator's is; the change is a commit there.
