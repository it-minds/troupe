# Platform news

A platform admin tells everybody in the organisation something, in the client they have
open: planned maintenance, a new profile, a change of rules. A message shows from a time
you set until it is retired, and each person puts it away for themselves
([Decision 1148](../decisions/1148-platform-news-is-a-message-with-a-window-for-everybody-dismissed-per-person-on-the-plane.md)).
What a person sees is in [the user's page](../user/news.md).

## Writing a message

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

## The list, changing and retiring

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

## What to know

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
  A client from before this release shows none, and this release's clients ask a plane
  from before it for none.
- **Upgrading.** One additive migration, `20261202011148_news`: the tables `news` and
  `news_dismissals`. A rollback leaves them unused.
