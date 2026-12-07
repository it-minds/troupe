---
number: 1180
title: The plane says where the documentation is, clients ask the plane they are signed in to, and the docs are not pinned to the plane's version
date: 2026-12-05
status: accepted
paths:
  - apps/troupe_plane/lib/troupe/plane/web/index.ex
  - apps/troupe_plane/lib/troupe/plane/web/router.ex
  - config/runtime.exs
  - charts/troupe/values.yaml
  - clients/gui/apps/desktop/src/views/Onboarding/Finish.tsx
  - clients/gui/apps/desktop/src/views/docs.ts
symbols:
  - docsOf
gist: "TROUPE_DOCS_URL / plane.docsUrl (default the public site's /docs/, empty = no door) is published as plane.docs in /.well-known/troupe; the plane links its version's release notes at <docs>/releases/<version>/ (1182 moves them and the sign-in steps onto / and makes /docs a redirect); the doors row's Documentation goes to it; the desktop first-run finish reads plane.docs, falling back to the public site (the launcher's tile of 0.58.0 is gone: the front screen is for doing); docs are not pinned per version before 1.0"
---

Everything written about Troupe is now one site: a homepage at the site's root and the
documentation under `/docs/`. The plane's own `/docs` page used to tell the product's
story in five pictures and a glossary, a second copy of what the documentation says, and
three clients carried the site's address as a literal. This settles where the address
comes from and what the plane's page is for.

- **The plane owns the answer.** `TROUPE_DOCS_URL`, Helm `plane.docsUrl`, defaults to the
  public documentation, `https://it-minds.github.io/troupe/docs/`, and is read in
  `config/runtime.exs` as `TROUPE_APP_URL` is. An empty value means this plane has no
  documentation door: `/` shows none and `/docs` is the sign-in steps alone. An
  organisation that runs its own plane points it at a mirror or an internal copy and needs
  no client release.
- **It is published, additively.** `/.well-known/troupe` gains `plane.docs`, an absolute
  address or null, beside `plane.app`, `plane.console` and `plane.downloads`. Protocol 1
  stays additive-only: a plane from before it omits the field, and no client requires it.
- **Clients ask the plane they are signed in to.** The desktop app's first-run finish reads
  `plane.docs` from the discovery document the sign-in already holds and falls back to the
  public site with no plane, an older plane, or one that does not answer. That fallback is
  the laptop-only case, which is most first runs. The launcher carried a fourth tile to the
  documentation for one release and lost it: its tiles are the things there are to do, and
  the plane's front page and the first run are where the documentation is offered. The VS Code
  extension has no sign-in of its own; its two links name the public site's new paths.
- **The plane's `/docs` keeps what only the plane knows** (replaced by 1182: these now sit
  on `/` and `/docs` redirects to the documentation). The sign-in steps, written
  against this plane's own URL, with the app link where one is mounted; one link to the
  documentation; and the running version with a link to that version's release notes. The
  story, the figures, the promises and the glossary are gone: they are the documentation's.
  On `/`, the door that was "What Troupe is" is now "Documentation" and goes to the
  documentation URL; the plane's own page stays reachable as "Sign in from a terminal".
- **The documentation is not pinned to the plane's version.** The site is built once from
  `main` and is unversioned; pinning needs a built copy per release, with its redirects and
  the decisions exclusion, for a beta that ships several releases a week. What is per
  version already is linked: the release notes, at `<docs>/releases/<version>/`, which the
  site builds for every `docs/releases/<version>.md`. A plane running an older tag can
  therefore read documentation a little ahead of it, and its notes say what it has.
  Revisit at 1.0, when more than one version is supported at once.
