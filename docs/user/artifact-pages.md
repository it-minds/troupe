# Pages that do more

An artifact's page ([artifacts](artifacts.md)) can be more than something to read: a web app
built in the session, a page that runs the session's tools with your yes, and a page that
keeps what you change on it for everyone who opens it and for the agent.

## A web app as an artifact

An interactive page with several components, a stylesheet and a font, written in React, is
built in the session's workspace and published as the files the build writes. Nothing is
built in your browser, and the page fetches no package when it opens. Troupe ships a skill
for it, `web-app-artifact`, which every agent is offered where `publish_artifact` is: a
project layout, a `package.json` pinned to `react`, `react-dom` and `esbuild` and nothing
else, and the build settings the artifacts host lets through (one classic script, relative
paths, the stylesheet as a file, fonts as `data:` addresses, no source maps). Ask for an
app, a dashboard or a small tool and the agent reads it, runs `npm install` and
`npm run build`, and publishes `dist/`; the publish names anything the host would block.

What works is what a page of its own files can do: components, state, events, charts drawn
in the page, data the build put into the script (`import rows from "./data.json"`), links
out in a new tab. The limits:

- **No server behind it.** It is static files: no API, no database, no dev server, no
  preview of a running app. It reads nothing at run time, not even its own files, and
  `localStorage` and cookies throw; what it keeps is its shared state (below).
- **No package at run time.** A script, stylesheet or font from a CDN, or an `import` from
  an address, is blocked like any other site's.
- **The fixed set.** The skill tells the agent that a package outside the three will not
  load; a skill of the same name in your bundle, or of your own, replaces Troupe's.

The build needs `node` and `npm` where the session runs, and the npm registry or a mirror:
on your machine whatever your npm is set to; on a pod, an image of the profile's own with
`node` and `npm`, and `registry.npmjs.org`, or your mirror, in the profile's egress
([profiles-and-policy.md](../admin/profiles-and-policy.md#a-worker-image-of-the-profiles-own)).
Where `node` or `npm` is missing, the skill is not offered there and the agent is told
nothing of it: install both on your machine, or ask your administrator for an image of the
profile's own as that page says, and it is offered from the next turn. An air-gapped
installation points npm at its mirror (`npm config set registry <url>`, or
`registry=` in an `.npmrc`). The three packages are MIT-licensed, as is Vite, which the
template does not use (each package's registry metadata, read on 2026-12-03). They are
dependencies of the agent's workspace, not of Troupe.

## A page that works with the session

Some MCP servers draw a page for a tool's result (MCP Apps, specification 2026-01-26): a form,
a chart, a list to pick from. Under such a call the console and the app in a browser show
**Show its view**, which frames the page under the call; the terminal shows the call's text
and a line with the view's link, and the desktop window opens the link in your browser. A
view belongs to its session: it is not in the gallery, and it goes when the session goes.

A view may ask to run one of its server's tools. Each time it asks, you see the tool, its
server and the arguments, and it runs only on **Run it**, as you and under the session's
rules; **Don't run** runs nothing and tells the page so. No answer stands for the next call.
What a view ran is a line in the transcript, never something the agent reads.

An agent's page can do the same: an artifact with an `mcp-app.json` beside its `index.html`,
`{"bridge": "mcp-apps", "server": "<one of the session's servers>"}`, is opened as a view of
its session as well, and its calls go to that server. The page speaks MCP Apps over
`postMessage`; its scripts are its own files, as for any page here. What a view may reach is
in [the administrator's page on views](../admin/artifacts.md). Troupe ships a skill for it,
`mcp-apps-view`, offered to every agent where `publish_artifact` is: how to declare a
tool's page, what the page is sent and when, what a call from it does, and what the sandbox
blocks. Ask an agent to give a tool of your MCP server a page, or to make a page that works
with the session, and it reads it.

## State a page keeps

An artifact's page keeps one state document on the plane: what the page saves (a list ticked
off, a form's answers, a board's cards) is what everyone who opens it next sees, you and
everyone who reads the artifact alike, and the agent reads it on its next run. It is one
document, not one per person; anyone who reads the artifact may change it.

- **Saving.** The page saves over the version it read. If somebody saved in between, the save
  is refused with what is there now, and the page shows it to you to save again; nothing is
  merged without you.
- **Seeing a change.** A page open in the console, the app or the desktop window shows
  another frame's save at once, and anybody else's when you come back to its window. A page
  opened as a link in a browser tab reads it again when you come back to the tab.
- **The agent.** At each wake the session finds each of its artifacts' state in its workspace
  (`.troupe/artifacts/<artifact id>/state.json`), and an agent can read or save it now with
  `artifact_state`. Nothing of it reaches the agent unasked.
- **Where you see it.** The session's Files tab lists it under the artifact it belongs to: its
  size, version and who saved it last; choosing it opens the document.
- **Limits.** At most 256 KiB of JSON. A new version of the artifact keeps the state; deleting the
  artifact, or its being removed when it is kept no longer, takes it. It is not a place for passwords or
  keys: everyone who reads the artifact reads it.
