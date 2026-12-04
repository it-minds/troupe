---
number: 1165
title: An artifact page's files are read under a key in its version's address, and a file no viewer is named for is refused with a sentence
date: 2026-12-04
status: accepted
issue: 1411
paths:
  - apps/troupe_plane/lib/troupe/plane/web/artifacts.ex
  - apps/troupe_plane/lib/troupe/plane/artifacts.ex
symbols:
  - Troupe.Plane.Web.Artifacts
  - Troupe.Plane.Artifacts.files_key/3
  - Troupe.Plane.Artifacts.files_viewer/3
gist: "A page opened at /a/<id>/[v<n>/] with the host cookie is 303'd to /a/<id>/v<n>/~<key>/ (key signed for {subject, artifact, version}, 1 h from the load, never slid, rechecked per request); its relative files need no cookie; a file with no cookie and no key, or an expired key on a file, is 401 text/plain; narrows 1054 for files only"
---

Issue #1411. A sandboxed page has an opaque origin, so its own stylesheet and script are
requested as from another site. Firefox's state partitioning, Safari, Brave and Chromium with
third-party cookies blocked send no `SameSite=None` cookie with them, so the host's cookie
named nobody and each file got the sign-in redirect, with no body and no type, which
`nosniff` reports as a MIME mismatch. A page with any script could not render there.

**A keyed address.** A page opened at its plain address (`/a/<id>/`, `/a/<id>/v<n>/`, or a
file whose request says it is a navigation) with the cookie naming the viewer is answered
`303` to `/a/<id>/v<n>/~<key>/[<path>]`. The key is signed with the plane's secret under a
salt of its own for `{viewer, artifact, version}`; "current" is pinned to its number then. A
relative reference inherits the path, so the page's files carry the key and no cookie is read.
The key opens that version's files to that viewer and nothing else, for an hour from the
page's load, and is never renewed; whether the viewer is active and may see the artifact is
read at every request, as for the cookie. Forged, or for another artifact or version: 404.

**A file no viewer is named for is refused, never redirected.** No cookie and no key, or a
key past its hour, on a file is `401` `text/plain` with a sentence, so the browser's error
names the cause. A page (the entry, or a navigation) still goes to sign in, and one reopened
under an old key goes round its plain address for a fresh one. A file asked for with the
cookie at a plain address is served as before, for pages opened before there were keys.

**Narrows 1054 for the files only.** The entry's door (cookie, `/enter`, `/s/<token>`, the
console's sign-in) and the cookie's slide are unchanged. 1082's refusal of a capability is
about answering a `null` origin readably; this host still answers none.

**Not chosen.** `allow-same-origin`: the page would get this host's origin, cookie and every
other artifact its viewer may read (948). Inlining: `script-src 'self'` refuses inline
script. A cookie per file: the cookie is what is withheld. A longer-lived or sliding key: a
copied address would open the files for longer than a sign-in does. A key in a query string:
relative references drop it.

**What breaks if it is undone.** Multi-file pages render without their stylesheet and script
in any browser that withholds the cookie, and the browser reports a type error, not the cause.
