---
number: 1251
title: Files attached on the start screen go into the session before its first input, held by the app while the start waits for a place
date: 2026-12-14
status: accepted
issue: 1595
paths:
  - clients/gui/apps/desktop/src/views/attach.tsx
  - clients/gui/apps/desktop/src/views/StartSession.tsx
  - clients/gui/apps/desktop/src/views/Session.tsx
  - clients/gui/apps/desktop/src/App.tsx
  - clients/tui/lib/troupe/ui/tui/new_session_page.ex
  - clients/tui/lib/troupe/ui/tui/server.ex
  - clients/tui/lib/troupe/remote/worker.ex
gist: "The start screen takes files as the chat does, through one shared piece; with files the create carries no prompt, each file is uploaded as the chat uploads, then the instruction goes as the first input with the chat's lines; a queued start holds the files in the app and says so"
---

Issue #1595. A file a person wanted the session to start on could only be handed over
once the session was open, in the chat: the start screen took words alone.

## Decision

1. The desktop start screen takes files as the chat does: dropped anywhere on the window
   or picked with `+`, listed under the box with their sizes, each removable. The reading,
   the list, the drop sheet, the upload and the message lines are one piece
   (`views/attach.tsx`) both screens use; neither copies the other.
2. With files, the create carries no `prompt`. The session's screen uploads each file as a
   picked file goes, then sends the instruction as the first input with the chat's
   `uploaded <file> to session:/<file>` lines under it. Without files the create carries
   the prompt as before, and the casting screen is unchanged to the eye.
3. The create sent before the files are there would start the first turn inside it, with
   the agent reading a workspace the files have not reached: that is why the prompt
   waits.
4. A start the plane queues (`pending`, *Queue it*) holds the files and the instruction
   in the app: the casting screen says *The files and your instruction are sent when it
   starts; keep this window open*, and *Stop waiting* says the session then starts
   without them. The other way, refusing to queue with files, was not taken: it would
   make the person wait at the form and come back to attach, which is the start screen
   failing at the one thing this adds; holding costs one sentence.
5. The terminal's new-session page reads `/upload <path>` on a line of its own in the
   box as the file to hand over: listed under the box with its size, or why it cannot be
   read, which blocks the start; taken out of the instruction. Enter does create, then
   each upload as `/upload` sends it, then the instruction as the first input with the
   same lines. A refused file does not hold the rest back: the session opens, and the
   curtain line says what did not go. A file that is not text, sent before the session's
   server has said its capabilities, waits as it is and is decided once it has: the same
   answer whether it arrived before or after the handshake (#1598).

## Consequences

- Transcripts from either client read the same whether the files came at the start or
  in the chat.
- A session started with files has no `prompt` on its row: its first turn is the input.
