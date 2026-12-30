# Release notes

One file per release, `<version>.md`, written in the release's pull request. The file is
the release page's text on GitHub, and the desktop app and the console carry every one
built in: after an update they say **What's new** once and open the notes, and the version
at the launcher's foot and at the foot of the console's map opens them again.

| Release | Day | |
|---|---|---|
| [0.67.0-beta](0.67.0-beta.md) | 30 December 2026 | Effort per session, questions in one ask, and a base every agent carries |
| [0.66.0-beta](0.66.0-beta.md) | 30 December 2026 | Bundles come from the repository with no script, and old reruns find files |
| [0.65.0-beta](0.65.0-beta.md) | 24 December 2026 | A rerun starts on the files its last version left, and keeps its history |
| [0.64.0-beta](0.64.0-beta.md) | 24 December 2026 | A run takes token limits and stops at its budget; invited areas close to others |
| [0.63.3-beta](0.63.3-beta.md) | 17 December 2026 | Tools and skills scrolls again, and postgrex closes an advisory |
| [0.63.2-beta](0.63.2-beta.md) | 14 December 2026 | Any file can be handed to a session, from the chat or on the start screen |
| [0.63.1-beta](0.63.1-beta.md) | 13 December 2026 | A pod that missed a publish catches up, and a private session keeps its word |
| [0.63.0-beta](0.63.0-beta.md) | 12 December 2026 | Sessions first: what each can reach and why, in a console laid out by task |
| [0.62.0-beta](0.62.0-beta.md) | 10 December 2026 | Field bugs closed, trigger runs are temporary, and people send feedback |
| [0.61.0-beta](0.61.0-beta.md) | 8 December 2026 | A raise moves the session, a trigger runs now, and unpriced calls get priced |
| [0.60.1-beta](0.60.1-beta.md) | 7 December 2026 | The critical and high code-scanning findings on the clients are closed |
| [0.60.0-beta](0.60.0-beta.md) | 7 December 2026 | Artifact pages share state, the chart sets up OpenBao, and a stuck wake says so |
| [0.59.0-beta](0.59.0-beta.md) | 6 December 2026 | The backstage restructured with a file viewer, and notifications start off |
| [0.58.0-beta](0.58.0-beta.md) | 5 December 2026 | The plane can ask a model of its own, and one site for everything written |
| [0.57.0-beta](0.57.0-beta.md) | 4 December 2026 | Troupe in your pocket |
| [0.56.0-beta](0.56.0-beta.md) | 4 December 2026 | Shared files you can trust |
| [0.55.1-beta](0.55.1-beta.md) | 3 December 2026 | A system's MCP call names the person behind the turn |
| [0.55.0-beta](0.55.0-beta.md) | 3 December 2026 | Chat tools reached through one webhook channel, and a webhook of your own |
| [0.54.0-beta](0.54.0-beta.md) | 3 December 2026 | Your platform tells you itself, a rerun on request, and web apps as artifacts |
| [0.53.0-beta](0.53.0-beta.md) | 3 December 2026 | News from your organisation, and what is new in each release |
| [0.52.0-beta](0.52.0-beta.md) | 29 November 2026 | The backstage, triggers of your own, signed webhooks |

Releases before 0.52.0 have their notes on their
[release pages](https://github.com/it-minds/troupe/releases) only.

## The format

```markdown
---
version: 0.53.0-beta
date: 2026-12-03
title: A few words naming the release
---

One optional paragraph saying what the release is about.

## New

- **A headline that says what is now true.** What it means for the reader, in a sentence
  or two. (#1234)

## Before you upgrade

- **One migration, `news`.** Additive; `helm rollback` leaves it unused.
```

- **The head** has `version` (the file's name without `.md`), `date` (the day of the
  release) and `title` (at most 80 characters), and nothing else.
- **Every entry stands under one of six headings**, which is its tag. They come in this
  order, and a release leaves out the ones it has nothing under:

  | Heading | What belongs under it |
  |---|---|
  | `## New` | Something you could not do before. |
  | `## Improved` | Something that was there and is better, with nothing to learn again. |
  | `## Changed` | Something that works differently now, or is gone. |
  | `## Fixed` | Something that was wrong and is right. |
  | `## Security` | Something that closes a way to do harm. |
  | `## Before you upgrade` | What an administrator does or knows before upgrading a plane: migrations, CRDs, grants, the order of clients and plane. |

- **An entry** is one `- ` item: a headline in bold that says what is now true, then what
  it means for the reader. A line that continues it is indented two spaces. The issues or
  pull requests it comes from go last, in brackets: `(#1234)` or `(#1234, #1240)`.
  Inline Markdown only: bold, emphasis, code and links.
- **What nobody using or running Troupe can see is not an entry**: tests, CI, refactors.
  It stays in the pull requests.

## Writing a release's notes

1. In the release's pull request, write `docs/releases/<version>.md` for the version
   `VERSION` now names, from the chunk's pull requests.
2. In `clients/gui`, run `pnpm release-notes`, which reads every file here and writes
   `packages/client/src/releaseNotes.data.ts`, and commit both.
3. Add the release to the table above.

Nothing is set on the release page by hand: the run that publishes the release marks it
Latest.

`pnpm release-notes:check` is what CI runs, and the client's own suite runs it too: it
fails, naming the file and the line, on a file that does not parse, an entry under no tag,
a generated file that is not what the notes say, and a `VERSION` that has no notes.
The release workflow puts the file, without its head, at the top of the release page.
