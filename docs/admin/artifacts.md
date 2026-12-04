# Views: a session's pages that call its tools

A view is a page an MCP server makes for one of its tools' results (MCP Apps, specification
2026-01-26), or an agent's artifact that asks for the same bridge with an `mcp-app.json`. People
see it in the console and the app in a browser, and its tool calls run in its session only
after the person says yes to each one
([Decision 1161](../decisions/1161-mcp-apps-is-the-one-contract-for-custom-ui-in-a-session-and-a-view-calls-a-tool-only-after-the-person-approves-that-call.md)).
What people see is in [artifacts](../user/artifacts.md#a-page-that-works-with-the-session).

## What it needs

The artifacts host, as for artifacts (`plane.artifactsHost`,
[installing.md](installing.md)), and artifacts switched on: a view is served from the same
host under the same policy, and where artifacts are off or there is no host, a call's view is
not kept and the call says so. Nothing else is configured. A view is a session's, kept in the
plane's database (`session_views`, one migration) and deleted with its session; it is never in
the gallery, nor counted against a team's storage.

Only a session on a pod keeps views. A session on a person's computer shows the tool's text.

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
keyed address, `/a/<id>/v<n>/~<key>/`
([Decision 1165](../decisions/1165-an-artifact-page-s-files-are-read-under-a-key-in-its-version-s-address-and-a-file-no-viewer-is-named-for-is-refused-with-a-sentence.md)).
The key is signed by the plane for that person, that artifact and that version; it opens that
version's files to them for an hour from the page's load and nothing else, it is never
renewed, and each request checks again that they are active and may see the artifact. A
page's stylesheets, scripts and images are then loaded by relative paths under the key, so
they need no cookie: browsers that keep the host's cookie from a sandboxed page's own
requests (Firefox, Safari, Brave, and Chromium with third-party cookies blocked) load them.

A file requested with neither a cookie nor a key is answered `401` with a sentence, not sent
to sign in. A key past its hour is refused the same way for a file, and a page opened again
under it is sent round for a fresh one. Nothing is configured.

## The code editor

The same host serves the code editor the app frames over a session's files, at `/editor/`
([Decision 1163](../decisions/1163-a-session-s-files-are-edited-in-a-code-editor-the-artifacts-host-serves-reading-and-saving-only-through-the-client-with-the-hash-checked-write.md)):
three static files that come with the plane's release, under the host's policy unchanged. It
holds nothing of anybody's and reaches nothing: the app hands it a file and saves what it is
given, with `fs.read` and `fs.upload` as the person, so the address is not signed and it is
served whether artifacts are on or not. Nothing is configured. With no artifacts host, the
app in a browser shows a session's files as text, read-only; the desktop window carries its
own copy and needs none. What people see is in
[sessions](../user/sessions.md#editing-a-file-in-the-app).
