---
number: 1195
title: The desktop backstage's Files pane says each entry's size in units and when it last changed, lists what the session published from artifact.list narrowed to the session, and opens a file to read in a read-only dialog on the stage, the editor a press from its head
date: 2026-12-06
status: accepted
issue: 1471
paths:
  - clients/gui/apps/desktop/src/views/Files.tsx
  - clients/gui/apps/desktop/src/views/FileViewer.tsx
  - apps/troupe_gateway/lib/troupe/gateway/dispatch.ex
  - apps/troupe_gateway/lib/troupe/gateway/artifacts.ex
  - apps/troupe_plane/lib/troupe/plane/artifacts.ex
  - apps/troupe_plane/lib/troupe/plane/harness.ex
gist: "fs.list entries carry modified (ISO 8601 UTC from File.stat, null where the mount cannot say; absent from an older server = no time); the list shows bytes() (KiB) and When; artifact.list takes session_id (origin.session_id, beside any filter, visibility unchanged, invalid_params unless shaped as a session id; the daemon forwards it); Published section above the list from it, at mount and on tool_call_completed with artifact, absent when none or nothing lists; a file click opens FileViewer: Dialog on the stage, head path/size/time/Edit/Close, .md via Markdown full, a chat grammar via Numbered, csv/tsv and other text as written, NUL or U+FFFD or not a file = not a text file, past 1 MiB the first 1 MiB; Edit opens the editor beside the list"
---

The backstage's Files pane (Decision 1129) gave raw bytes and no time, listed nothing a
session published, and read a file in its 380px slot. Narrows 1163, where choosing a file
opened it in the code editor; the editor itself, its bridge and its saves are unchanged.

- **`fs.list`** carries `modified` on every entry: when it last changed, ISO 8601 in UTC as
  the file system has it, `null` where the mount cannot say. A client that finds no
  `modified`, from an older server, shows no time and no error.
- **The list.** Directories first, then files, each by name, as before. A file's size in the
  units the apps say a size in (`bytes`: binary, `40 KiB`), and the entry's time as the app
  says one (`When`: how long ago, the date past thirty days). The note beside it says a file
  opens to read here, read-only, and that Edit at its head opens the editor where there is
  one; it no longer names how the server is reached.
- **Published.** `artifact.list` takes `session_id`: the artifacts whose `origin.session_id`
  is that session, beside any other narrowing, who may see each unchanged; an id not shaped
  as a session's is `invalid_params`. The daemon passes it on. Above the list, each artifact
  the session published: its title, opening it as the gallery opens one, its version and
  when. Asked at mount and again when a `tool_call_completed` with `artifact` arrives. None,
  or nothing to ask (Local only, signed in to no plane), and the section is not there.
- **The viewer.** A file chosen in the list opens in a dialog that takes the stage (the rail
  left in sight, a margin all round; a phone's whole screen), labelled with the file's name:
  its head the path, the size, the time, Edit where the editor's address resolves, and
  Close; Escape closes it and the focus goes back to the row. The body: `.md` and `.markdown`
  rendered as the chat renders a reply; a file whose extension names one of the chat's code
  grammars (the lowlight set in `grammars.ts`) as numbered, highlighted source, the chat's
  file-read look; `.csv`, `.tsv` and any other text as written, in monospace; content with
  a NUL or U+FFFD, or an entry that is not a file, says it is not a text file and its size.
  Past 1 MiB, the first 1 MiB and a line saying so. Nothing in it edits or saves.
- **The editor** stays beside the list for the people and builds that have it; choosing a
  file was its only way in, so Edit (*Open in the editor* for a follower) in the viewer's
  head is that way now.

Not chosen: folding the publishes out of the log (a client opening from a checkpoint misses
the earlier ones); CodeMirror read-only in the dialog (an iframe for a reading, and no
rendered Markdown); a table for a CSV; images (`fs.read` is text; a later decision); a
second size formatter in KB.

Undone, the list says bytes with no time, a session's published artifacts are found only
by scrolling the chat, and a file is read through a 380px slot.
