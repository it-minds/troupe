---
number: 1182
title: The plane's front page welcomes a person to their plane in the homepage's design, with its doors, its own sign-in steps and the homepage's drawing, all four themes from the homepage's generated file, and its fonts served by the plane
date: 2026-12-05
status: accepted
supersedes: [716, 803]
paths:
  - apps/troupe_plane/lib/troupe/plane/web/index.ex
  - apps/troupe_plane/lib/troupe/plane/web/page.ex
  - apps/troupe_plane/lib/troupe/plane/web/router.ex
  - apps/troupe_plane/lib/troupe/plane/web/diagrams.ex
  - apps/troupe_plane/lib/troupe/plane/web/csp.ex
  - apps/troupe_plane/lib/troupe/plane/web/endpoint.ex
  - apps/troupe_plane/priv/static/theme.js
  - clients/gui/scripts/tokens.ts
gist: "/ is a welcome (name, URL, beta and version with its release notes, a welcome line), the doors (app, documentation, console or /admin), the sign-in steps written against this plane and the homepage's plane-and-pods drawing with the relay exception; no protocol cards or endpoint table; /docs is no page but a redirect to the documentation (to /#sign-in where there is none); / and /admin wear the homepage's look, Afterglow by default with its radio switcher; pnpm tokens writes themes.css into priv/static too (mix troupe.theme and Signal's theme.css retired); fonts self-hosted, Google out of the CSP"
---

A plane's `/` was built for somebody wiring up a client, and repeated what the
documentation owns. Its reader knows what Troupe is: their organisation installed it.

- **A welcome and doors, nothing explained again.** The plane's name, its URL, a beta tag
  with the version and its release notes, "Welcome to the troupe, where your actors perform
  at your whim.", then the doors drawn as the homepage draws its own: the app, the
  documentation, the console or `/admin`, each only where it is configured; the app is
  the primary door, else the documentation, else none. A line for developers links the
  protocol and `/.well-known/troupe`.
- **What only this plane knows is on the page, behind no other address.** The three
  sign-in steps, written against this plane's URL, with the terminal client's link
  (`TROUPE_CLI_URL`), sit on `/` under `#sign-in`, which the bar's Sign in names. `/docs`
  stops being a page: it redirects to the documentation, or to `/#sign-in` on a plane
  with none. This replaces 1180's bullet that kept a `/docs` page; the rest of 1180
  stands. Step three shows `troupe --remote` and `troupe run "..." --profile NAME`, the
  client's own command lines, not the old `troupe --remote run`.
- **Gone:** "Build against it" (the device grant,
  `/auth/exchange`, `/rpc`, the MCP bridge) and the endpoint table, all of which
  `admin/roles-and-permissions.md`, `admin/integrations.md` and `PROTOCOL.md` hold. The
  page's `troupe mcp --plane`, `--plane`, `--agent NAME` and `troupe --remote sessions`
  are not in the terminal client's command lines, and went with it.
- **One drawing of where the work runs.** The homepage's "The plane and the pods", copied
  into `Diagrams` because the plane's image has no `homepage/`; a test compares the two.
  Its note keeps the relay exception word for word, and the caption above it says the
  same of "this host".
- **The homepage's look on every plane page.** `/` and `/admin` without a console
  share one shell: Afterglow by default, the four-theme, dark and light board of radio
  inputs that needs no script and moves nothing, and the mask lit in cream. Signal and
  716's "front page stays in Signal" go: the rule that kept Afterglow off this page (its
  pink is its links) is met by `--home-link`, and none of these pages names the reserved
  colour at all. `theme.js` only remembers the choice between pages.
- **One generator per output.** `pnpm tokens` writes `homepage/themes.css` and the same
  bytes to `apps/troupe_plane/priv/static/themes.css`, and `tokens:check` holds both.
  Extending `mix troupe.theme` instead would have meant a second implementation of the
  `:has()` blocks in Elixir; it and Signal's `theme.css` are retired, and CI's check of
  them with them.
- **No other host.** The fonts are the homepage's woff2 files and licences in
  `priv/static/fonts/`, checked byte for byte against the homepage's and the docs'.
  `style-src` and `font-src` drop Google's hosts (803's styles bullet); `'unsafe-inline'`
  stays, for the pages' `<style>` and the error page's attribute.
