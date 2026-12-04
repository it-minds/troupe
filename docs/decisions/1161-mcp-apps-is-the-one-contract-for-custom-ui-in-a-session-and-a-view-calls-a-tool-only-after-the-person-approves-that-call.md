---
number: 1161
title: MCP Apps is the one contract for custom UI in a session, a server's views and an agent's artifacts alike, served by the artifacts host under its own sandbox, and a view calls a tool only after the person approves that call
date: 2026-12-04
status: accepted
issue: 1350
paths:
  - apps/troupe_plane/lib/troupe/plane/views.ex
  - apps/troupe_plane/lib/troupe/plane/web/artifacts/csp.ex
  - apps/troupe_plane/lib/troupe/plane/web/artifacts.ex
  - apps/troupe_core/lib/troupe/views.ex
  - apps/troupe_core/lib/troupe/agent/server.ex
  - clients/gui/packages/client/src/views.ts
  - clients/gui/apps/console/src/views/ViewFrame.tsx
  - clients/gui/apps/desktop/src/views/ViewFrame.tsx
gist: "MCP Apps 2026-01-26: a tool's _meta.ui.resourceUri page is read on the pod, kept as a session_views row (cascades with the session, never listed as an artifact), served at <artifacts host>/ui/<signed {subject, view}, 2 h>/ with today's CSP plus its connectDomains in connect-src, inline scripts taken out into its own files; an artifact with mcp-app.json {bridge, server} is a view too; clients frame it with no allow-same-origin, answer ui/initialize (theme, locale, inline) and relay tools/call as view.call only after a per-call yes, never remembered; view_tool_called is logged, never read by the model"
---

Servers and agents both want to draw a page a person works in. One contract serves both:
MCP Apps, specification 2026-01-26, so a server written for any MCP Apps host works here and an
agent's page speaks the same messages.

- **A view is the session's.** A tool whose `tools/list` entry names a `ui://` page has it read
  on the pod (`resources/read`) after a call that succeeded, and kept by the plane as a
  `session_views` row that goes when its session goes. It is not an artifact: no gallery, no
  versions, no link of its own beyond the console's `#/views/<id>`. An agent's artifact with
  an `mcp-app.json` manifest (`{"bridge": "mcp-apps", "server": "<one of the session's servers>"}`)
  is kept as a view of the same session as well.
- **The host's rules are unchanged** (extends 948, 1048 and 954, supersedes none). A view is
  served from the artifacts host at an address signed for one person and view, good for two
  hours and checked against the session at each request, under the same policy: sandboxed
  with no `allow-same-origin`, `script-src 'self'`. The specification's sandbox proxy needs
  `allow-same-origin`; this host serves the page itself instead, and takes inline scripts out
  into the view's own files. A view's `connectDomains` are added to `connect-src` and nothing
  else is widened; a declaration that is a scheme, `*`, a path or `http:` off this machine is
  refused. A view with no declaration gets today's policy exactly.
- **A call is the person's, every time.** The console and the web build answer
  `ui/initialize` with the theme, locale and `inline`, hand over the call's input and text once
  the view says it is ready, and keep a size it asks for within the stage. Its `tools/call` is
  put to the person naming the tool, its server and the arguments; only a yes sends `view.call`,
  which runs through the session's gate as the person (a deny rule still refuses it). There is
  no "always allow". The call is logged as `view_tool_called` and never enters the model's
  history.
- The terminal shows the call's text and the view's link; the desktop window, whose policy
  frames nothing from another origin, opens the link in the browser.

Not chosen: a registry of handlers per tool or server; declarative UI contributions; views from
servers outside the session's own; a vendored MCP Apps SDK (the bridge is a few messages over
`postMessage`, written here).

Undone, a server's page has no place to run, an agent's page cannot reach a tool, or a page's
call runs without the person seeing it, which turns any view into a way to act as them.
