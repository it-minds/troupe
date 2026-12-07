# Views: a session's pages that call its tools

A view is a page an MCP server makes for one of its tools' results (MCP Apps, specification
2026-01-26), or an agent's artifact that asks for the same bridge with an `mcp-app.json`. People
see it in the console and the app in a browser, and its tool calls run in its session only
after the person says yes to each one.
What people see is in [artifacts](../user/artifact-pages.md#a-page-that-works-with-the-session).

## What it needs

The artifacts host, as for artifacts (`plane.artifactsHost`,
[installing.md](installing.md)), and artifacts switched on: a view is served from the same
host under the same policy, and where artifacts are off or there is no host, a call's view is
not kept and the call says so. Nothing else is configured. A view is a session's, kept in the
plane's database (`session_views`, one migration) and deleted with its session; it is never in
the gallery, nor counted against a team's storage.

Only a session on a pod keeps views. A session on a person's computer shows the tool's text.
Troupe ships a skill, `mcp-apps-view`, that tells an agent how a view is declared, what it is
sent and what it may reach; every agent is offered it where `publish_artifact` is, and a
skill of that name in a bundle replaces it.

## What a view may reach

The artifacts host's policy is unchanged for a view: sandboxed with no origin of its own (no
`allow-same-origin`), scripts only from its own files (a view's inline scripts are taken out
into files of its own when it is kept), images, styles and fonts its own or `data:`, framed
only by the plane's own pages. One thing is added, and only when the server declares it: the
origins in the view's `connectDomains` go into `connect-src`, so its script may `fetch` those
sites and no others.

A declaration is refused, and the view not kept, when it is a scheme alone, `*`, an address
with a path, a quote or a space, or `http:` to anything but this machine; `*.example.com`
covers that site's subdomains, as the specification allows. A view that declares nothing gets
exactly the policy every artifact gets. When it is kept, the plane reads the view's files for
what the policy would block, as for a published page, leaving out the connections it declared.

The page is served at an address signed for one person and one view, good for two hours;
each request checks again that the person may still see the session. Expired, the client asks
the plane for a new one when the page is opened again.

## A view's tool calls

A view may only call its own server's tools: the client sends `view.call` with the view's
server, and the session's root runs it as it runs an agent's call of that tool, as the person
who approved it, under the session's rules. A `deny` rule refuses it, and a tool the profile
does not give the session is refused as there is no such tool. Each call needs the person's
yes in the client, naming the tool and its arguments; nothing makes that answer stand for the
next call. A person who only follows the session cannot approve one.

Each call is written to the session's log as `view_tool_called` (the view, the server, the
tool, whether it succeeded, and who approved it), shown in the transcript and never sent to
the model.

## Turning it off

Switching artifacts off on the plane (`artifacts_enabled`) stops views being kept and opened.
To keep artifacts and not a particular server's view, leave the server out of the profile, or
deny its tools: a view without its tools draws, and every call it asks for is refused.

## An artifact's own addresses

A person opening an artifact signs in to the artifacts host through the plane, and the host's
cookie names them from then on. Their browser opens the artifact's plain address
(`/a/<id>/`, or `/a/<id>/v<n>/` for a version), and the host sends it on to the version's
keyed address, `/a/<id>/v<n>/~<key>/`.
The key is signed by the plane for that person, that artifact and that version; it opens that
version's files to them for an hour from the page's load and nothing else, it is never
renewed, and each request checks again that they are active and may see the artifact. A
page's stylesheets, scripts and images are then loaded by relative paths under the key, so
they need no cookie: browsers that keep the host's cookie from a sandboxed page's own
requests (Firefox, Safari, Brave, and Chromium with third-party cookies blocked) load them.

A file requested with neither a cookie nor a key is answered `401` with a sentence, not sent
to sign in. A key past its hour is refused the same way for a file, and a page opened again
under it is sent round for a fresh one. Nothing is configured.

## An artifact's shared state

Each artifact keeps at most one state document its page saves: JSON of at most 256 KiB, in
the plane's database (`artifact_states`, one migration), deleted with the artifact by
retention or by hand, and kept across its versions. Anyone who may read the artifact reads and
saves it, as the person, over the version they read (`artifact.state.get`,
`artifact.state.put`); a stale save is refused `conflict` with `version_mismatch` and the
current row. Each save is audited as `artifact.state.put` with its size and new version, never
its contents.

A framed page reaches it through the client's bridge. A page opened as a link reaches the host
itself: `GET` and `PUT /_state` on the artifacts host, under the same key as the page's own
address (`a`, `v` and `k`, the hour-long key above) or a view's two-hour address (`ui`),
checked as the page's are. That one path is the only thing added to every page's
`connect-src`; it answers with `Access-Control-Allow-Origin: *` and no credentials, since the
key in the request is what admits it, and no file is read that way. The host also serves
`/_bridge.js`, the script a page loads to use either, and the `blocked` scan lets that one
path through. A pod's session finds the state of each of its artifacts at
`.troupe/artifacts/<id>/state.json` in its workspace at each wake (at most 2 MiB in all), and
its agents have an `artifact_state` tool. Nothing is configured; with artifacts switched off,
nothing is saved.

## The code editor

The same host serves the code editor the app frames over a session's files, at `/editor/`:
three static files that come with the plane's release, under the host's policy unchanged. It
holds nothing of anybody's and reaches nothing: the app hands it a file and saves what it is
given, with `fs.read` and `fs.upload` as the person, so the address is not signed and it is
served whether artifacts are on or not. Nothing is configured. With no artifacts host, the
app in a browser shows a session's files as text, read-only; the desktop window carries its
own copy and needs none. What people see is in
[sessions](../user/sessions.md#editing-a-file-in-the-app).
