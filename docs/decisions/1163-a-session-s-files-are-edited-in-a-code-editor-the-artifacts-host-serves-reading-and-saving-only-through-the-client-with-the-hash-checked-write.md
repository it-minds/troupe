---
number: 1163
title: A session's files are edited in a code editor the artifacts host serves under its own policy, which reads and saves only through the client over the bridge with the hash-checked write, and a refused save is shown beside the editor for the person to settle
date: 2026-12-04
status: accepted
issue: 1351
paths:
  - clients/gui/apps/editor/src/editor.ts
  - clients/gui/packages/client/src/views.ts
  - clients/gui/apps/desktop/src/views/Files.tsx
  - clients/gui/apps/desktop/vite.config.ts
  - clients/gui/scripts/editor-plane.ts
  - apps/troupe_plane/lib/troupe/plane/web/artifacts.ex
  - apps/troupe_plane/lib/troupe/plane/views.ex
gist: "Files pane frames apps/editor (CodeMirror 6, one classic script, sandbox allow-scripts only) from <artifacts host>/editor/ (editor.open, observe, unsigned static page, committed build in priv/static/editor held by pnpm editor:check) in a browser and from the app's own editor/ in the Tauri window; MCP Apps plus troupe/fs.read, troupe/fs.upload, troupe/fs.open, troupe/fs.changed, troupe/fs.settled, troupe/key, offered only to the frame the client opened as the editor; saves go through SessionView.fsUpload with expected_hash, no per-call approval; conflict shown in the host with Keep mine (fsUpload over the seen hash), Take the file's (fs.read again), Copy mine; read-only for observe, past 1 MiB, not text, scratch:/, a server without fs_upload_expected_hash; Mod-k handed back"
---

A session's files are edited in the app, in a code editor that is a page of its own, and
every read and save goes through the client that framed it. Extends 1160 and 1161.

- **The page.** `clients/gui/apps/editor`, CodeMirror 6, built to `index.html`, one classic
  script and one stylesheet (fonts inlined): its frame has no `allow-same-origin`, so a module
  script or a font fetched in CORS mode could not be read. In a browser it is served by the
  artifacts host at `/editor/` under that host's policy unchanged; `editor.open` (observe)
  names the address. The page holds nothing of anybody's, so the address is not signed and
  artifacts being off does not remove it. The plane's image has no Node, so the build is
  committed under `priv/static/editor` and `pnpm editor:check` (CI) holds it to the source.
  The desktop window frames nothing from another origin (1161), so its build carries the same
  page under `editor/` and frames it from its own origin. Frame sandbox: `allow-scripts` only.
- **The bridge.** MCP Apps as 1161 has it, plus the host's own methods under `troupe/`:
  `troupe/fs.read` and `troupe/fs.upload` from the page, `troupe/fs.open`, `troupe/fs.changed`
  and `troupe/fs.settled` to it, and `troupe/key` from it. The client offers them only to the
  frame it opened as the editor; a server's view or an agent's artifact gets -32601 for each.
  A save is `SessionView.fsUpload`, so the hash of 1160 is kept in one place, and it is not
  put to the person as a view's tool call is: pressing Save is the person's act, on their own
  session's file, through a write their role already allows.
- **A refused save** (`conflict`) is settled in the app, beside the frame: the file as it is
  now, and Keep mine (an upload over the hash the person saw, so a later change is refused
  again), Take the file's (read again, put in the editor) or Copy mine. An `fs_changed` reloads
  an open file with no unsaved changes and marks one with them.
- **Read-only** for a person who follows the session, a file past 1 MiB (a refusal carries
  no more of it to show), one that is not text, the scratchpad, and a server that does not
  name `fs_upload_expected_hash`. Where no editor can be framed, the file is shown as text.
- The editor keeps save, find and go to line; the app's own keys (Ctrl+K) are handed back.

Not chosen: the editor inside the app's own bundle (its weight on every start, and the
app's origin holds the daemon's token, 803); a merge view or three-way merge; co-editing and
cursors; a token or a socket in the frame; a Node stage in the plane's image.

Undone, a save could land over the agent's change unseen, a page the client did not open
could read and write the session's files through the bridge, or the editor would run where
the app's token is.
