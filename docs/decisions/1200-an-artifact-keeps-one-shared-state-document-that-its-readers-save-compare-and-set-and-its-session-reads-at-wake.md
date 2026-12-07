---
number: 1200
title: An artifact keeps one shared state document that its readers save compare-and-set, any artifact page reaches it through the bridge or one route under its own signature, and its session reads it at wake
date: 2026-12-07
status: accepted
issue: 1489
paths:
  - apps/troupe_plane/lib/troupe/plane/artifacts/states.ex
  - apps/troupe_plane/lib/troupe/plane/web/artifacts.ex
  - apps/troupe_plane/lib/troupe/plane/web/artifacts/csp.ex
  - apps/troupe_plane/priv/static/bridge.js
  - apps/troupe_core/lib/troupe/tools/artifact_state.ex
  - apps/troupe_worker/lib/troupe/worker/session/artifact_states.ex
  - clients/gui/packages/client/src/views.ts
  - apps/troupe_core/lib/troupe/skills.ex
gist: "artifact_states row per artifact (JSON <=256 KiB, version, updated_by), cascades with the artifact, kept across versions; artifact.state.get (observe) / artifact.state.put {document, version} (control), any reader, compare-and-set, stale -> conflict reason version_mismatch + current row, audited artifact.state.put; ViewBridge answers any artifact frame: hostContext.troupe.state, troupe/state.put, troupe/state.changed to every frame of it in the client, refetch on focus, tools/call stays a view's (-32601); GET/PUT /_state on the artifacts host under the page's a/v/k key or ui address, CORS *, no credentials, the one connect-src addition; /_bridge.js get/put/onChange; pod lays .troupe/artifacts/<id>/state.json at each wake (<=2 MiB); artifact_state tool; mcp-apps-view built-in skill"
---

A list a person ticked off on an artifact's page was
gone when the page closed, and the agent never saw it.

- **One document.** Each artifact keeps at most one state document on the plane: JSON of at
  most 256 KiB with a version, who saved it and when, deleted with the artifact and kept
  across its versions. Anyone who may read the artifact reads and saves it, as themselves
  (the readers are the set 1121 says); a save is audited without its contents.
- **Compare-and-set**, in 1160's shape: a save names the version it was made over; a stale
  one is `conflict`, `version_mismatch`, with the row as it is now. Nothing is merged.
- **Any artifact page**, beyond 1161's views: the client's bridge answers `ui/initialize`
  with the state in `hostContext.troupe.state`, takes `troupe/state.put`, and sends
  `troupe/state.changed` to every frame of that artifact it holds, the saver's included.
  Nothing pushes a save to another person's open frame yet: a frame reads again when its
  window comes back into focus. `tools/call` stays a view's.
- **A bare link**, extending 0948 by one route: `GET`/`PUT /_state` on the artifacts host,
  admitted by the same key the page's own address carries (or a view's address), checked as
  that address is. It is the one path added to `connect-src`; it answers `*` without
  credentials because the key admits it, and reads no file, so 1082 stands. `/_bridge.js`,
  passed by the `blocked` scan, gives a page one way to use either.
- **The session.** A pod lays each of its artifacts' state into the workspace at every wake;
  the `artifact_state` tool reads and saves it now. Nothing reaches the model unasked.
- **The skills.** `mcp-apps-view` is shipped beside `web-app-artifact`, offered where it is,
  and both say how to keep state. The TUI gets nothing: it opens a link, and the link's
  route covers it.

Not chosen: state per person (one document everyone sees is what was asked for); a new
artifact version per save (versions are what the agent published, and a save is not that);
`localStorage` (the sandbox has no origin, so it throws, and it would be one person's);
host methods only (a bare link has no host to ask); the workspace as the source (an erased
session would take the state, and a laptop's workspace is not the plane's).

Undone, a page has nowhere to put a person's change but the chat.
