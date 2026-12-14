---
number: 1250
title: An upload carries any file as base64 bytes in place of its text, within the socket's ceiling, and a file that is not text is said with its size
date: 2026-12-14
status: accepted
issue: 1594
paths:
  - apps/troupe_gateway/lib/troupe/gateway/dispatch.ex
  - apps/troupe_gateway/lib/troupe/gateway/connection.ex
  - apps/troupe_protocol/lib/troupe/protocol/schema.ex
  - apps/troupe_core/lib/troupe/tools/read_file.ex
  - clients/gui/packages/client/src/session.ts
  - clients/gui/apps/desktop/src/views/Session.tsx
  - clients/tui/lib/troupe/remote/worker.ex
  - clients/tui/lib/troupe/ui/tui/server.ex
gist: "fs.upload takes bytes (base64) or content, one of them, under fs_upload_bytes; decoded once, hash/expected_hash/key over the file; a file that is not text fits 3/4 of the message's room less the frame, the refusal says the file's limit; read_file names it with its size"
---

Issue #1594. A zip handed to a session was refused by both clients: `fs.upload` carried
the file as a JSON string, which has no spelling for bytes that are not UTF-8.

**The file travels as base64.** `fs.upload` takes `bytes`, the base64 of any file, in
place of `content`, its text, one of the two; both, neither or bytes that are not base64
are `invalid_params` naming `bytes`. A server that takes it says `fs_upload_bytes` at
`initialize`, a daemon and a pod alike, since both run one dispatch. The dispatch decodes
once and hands the same binary to the same write, so the `hash` answered, `expected_hash`
and an idempotency key's "same upload" are all over the file as written: the same file as
text and as base64 is one upload. A client sends `content` for a file that decodes as
UTF-8 and `bytes` for one that does not, says what it sent with the file's size
("uploaded x.zip (3.2 MiB) to session:/x.zip"), and to a server from before the capability
refuses a file that is not text as it did.

**Within the socket's ceiling.** The message is bounded as every message is, by
`limits.max_message_bytes`: 64 MiB on a daemon's socket, 16 MiB over a WebSocket and on a
pod. Base64 is a third larger than the file, so a client sends a file that is not text
only up to three quarters of the ceiling less the frame around it, and a refusal says that
limit, the file's, not the message's. The server adds no bound of its own.

**`read_file` names a file that is not text with its size** in one line ("x.zip is not
text: 3355443 bytes; use the shell to work on it") and renders nothing: its bytes drawn as
characters are nothing a model can read, and the worker image's shell has `unzip`.

Not chosen: an upload handle, as `artifact.publish` has past 2.5 MB, where the client
sends the file to a URL the server answers and the call names the handle. Nobody has hit
the ceiling with an upload, and a session has no URL to send a file to: a pod is reached
over one socket and a daemon over its socket, so a handle would need a second door on
each for a size nobody has asked for. Nor chunked uploads, which need the same bookkeeping
on both sides for the same unasked size. Nor refusing a file that is not text at
`fs.read`, which is out of scope and answers bytes as it always did.

Undone, a person unpacks an archive on their own machine and uploads its files one by one,
which is the work they handed the session.
