---
name: mcp-apps-view
description: Give an MCP tool an interactive page (MCP Apps, specification 2026-01-26) that Troupe shows under the call and that may run the server's own tools with the person's approval. Read before adding `_meta.ui.resourceUri` to a tool, writing the `ui://` page, publishing an artifact with `mcp-app.json`, or deploying a server whose page must reach another site.
---
Troupe shows a tool's page as a **view** of the session: framed under the call in the console
and in the app opened in a browser, as a link in the terminal, and as "Open its view in the
browser" in the desktop window, which opens it in the console. A view is kept only for a
session on a pod with artifacts on; a session on a person's computer shows the tool's text and
nothing else, though you may still write a server's page there. The page is served by the
artifacts host, sandboxed, and every tool call it makes is put to the person first. Nothing
about the view reaches you: you see the tool's text as before.

## Declaring the view

In `tools/list`, name the page on the tool:

```json
{
  "name": "pick_slot",
  "description": "Offers the free slots of a day",
  "annotations": { "readOnlyHint": true },
  "_meta": { "ui": { "resourceUri": "ui://scheduler/pick-slot" } },
  "inputSchema": { "type": "object", "properties": { "day": { "type": "string" } } }
}
```

The older flat key `_meta["ui/resourceUri"]` is read too. The URI starts with `ui://` and is
at most 2048 bytes.

Answer `resources/read` for that URI with one content entry:

```json
{
  "contents": [{
    "uri": "ui://scheduler/pick-slot",
    "mimeType": "text/html;profile=mcp-app",
    "text": "<!doctype html>...",
    "_meta": { "ui": { "csp": { "connectDomains": ["https://api.scheduler.example"] } } }
  }]
}
```

Any `text/html` type is taken, with or without the profile, and the document may come as
`text` or as a base64 `blob`. The page is read **after a call that succeeded**, by the
session's server on the pod with the call's own credential, never by the person's browser. A
failed call has no view. Limits: the document at most 2 MiB, at most 16 connect domains. Over
a limit, or with a refused domain, the view is not kept and the call's event carries
`view_error` with the sentence.

The plane takes each inline `<script>` out into a file of the view's own, so an inline script
works in a server's page. An `onclick=` attribute or a `javascript:` address does not; put
handlers in script.

## What the page gets, and when

The bridge is JSON-RPC 2.0 over `postMessage` to `parent`. The order is fixed:

1. The page sends `ui/initialize` (`protocolVersion`, `appInfo`, `appCapabilities`). The host
   answers with `protocolVersion: "2026-01-26"`, `hostInfo: {name: "troupe"}`,
   `hostCapabilities` (`serverTools`; `openLinks` where the client opens links) and
   `hostContext`: `theme` (`light` or `dark`), `locale`, `timeZone` where known,
   `displayMode: "inline"`, `availableDisplayModes: ["inline"]`, `containerDimensions`
   (`maxWidth`, `maxHeight`), `platform: "web"` and `toolInfo` (the tool's name).
2. The page sends `ui/notifications/initialized`. Only then does the host send
   `ui/notifications/tool-input` (`{arguments}`) and `ui/notifications/tool-result`
   (`{content: [{type: "text", text}], isError}`).
3. The page may send `ui/notifications/size-changed` (`{width, height}`); the host keeps it
   within `containerDimensions`. `ui/request-display-mode` always answers `inline`.
   `ui/open-link` opens an `http` or `https` address where the client offers it, else `-32601`.
4. The host sends `ui/notifications/host-context-changed` when the theme or locale change, and
   `ui/resource-teardown` when the view closes.

**The result is text.** `tool-result` carries the call's text content and `isError`;
`structuredContent` is not relayed. Put what the page needs into the text, JSON in the text if
that is easiest, and have the page parse it. A method the host does not offer is answered
`-32601`; handle that answer rather than waiting on it.

## Calling tools from the page

The page sends `tools/call` (`{name, arguments}`). What happens:

- The person sees the tool, its server and the arguments, and chooses **Run it** or **Don't
  run**. A declined call answers the page an error whose message is "The person declined this
  call." No answer stands for the next call: there is no "always allow", and a page that asks
  often will be told no often.
- One call at a time. A second `tools/call` waits for the answer to the first.
- The call runs **as the person**, through the session's gate, under the profile's rules. A
  `deny` rule refuses it; a tool the profile does not give the session is "no such tool". Only
  the view's own server can be called.
- A person who only follows the session cannot approve; the page must not assume a caller.
- Each call is logged as `view_tool_called` and shown in the transcript. You never see it, so
  a call from the page does not inform you. Where you must know what the person did, keep it
  in the page's shared state (below) or have the person tell you.

Design for this: no calls on load, no polling, no call per keystroke. Collect the person's
input on the page and send one call that does the whole thing, named so the approval reads
well ("book_slot {day, time}" rather than "do {op: 7}").

## The sandbox

The view runs under the artifacts host's policy with no origin of its own:

- Scripts, styles, images and fonts come from the view's own files or `data:`. A CDN script,
  a web font from elsewhere, an `import` from a URL and a module script are blocked.
- `localStorage`, `sessionStorage` and cookies throw. Keep what must last in the shared state
  (below), or in the server behind a tool call.
- `fetch`, `XMLHttpRequest`, `WebSocket` and `EventSource` reach only the origins in
  `connectDomains`. These are reached **from the person's browser**, not from the pod: they
  must be on the person's network path, and the pod's egress allowlist does not apply to them.
  The pod's egress must still let the pod reach the MCP server itself.
- A declared domain is `https://` or `wss://` (`http://` or `ws://` only to `localhost` or
  `127.0.0.1`), a host and an optional port, nothing after: no path, query or credentials.
  `https://api.example.com` and `https://*.example.com` are accepted.
- The plane scans the page's files for what the policy would block and lists it as `blocked`
  on the view; the clients show it. A blocked reference is a bug in the page, not a setting
  to change.

## Your page as a view

An artifact you publish with an `mcp-app.json` beside `index.html`,
`{"bridge": "mcp-apps", "server": "<one of the session's servers>"}`, is opened as a view of
the session, speaks the same bridge, and calls that server's tools under the same approval.
Everything above holds for it, except that its scripts are its own files (no inline script).

## Keeping state

An artifact's page, with or without `mcp-app.json`, keeps one shared state document on the
plane: a JSON value of at most 256 KiB. Everyone who may read the artifact reads the same
document, and anyone of them saves over it; it is not per person, and it is not for secrets.
Load the host's script with `<script src="/_bridge.js"></script>` (that one absolute path is
allowed) and use its three calls:

- `await troupe.state.get()` answers `{document, version, updated_by}`; `document` is `null`
  and `version` `0` before the first save.
- `await troupe.state.put(document, version)` saves over the `version` you read and answers
  the new row. If somebody saved since, it rejects with an error whose `code` is
  `"version_mismatch"` and whose `current` is the row as it is now: merge the person's change
  into `current.document` and save again with `current.version`. Nothing is merged for you.
- `troupe.state.onChange((row) => ...)` is called when somebody else's save is seen: at once in
  a framed page in the same client, otherwise when the page's window comes back into focus.

The script works framed (through the bridge) and opened as a bare link (through the artifacts
host), so the page is written once. You read the state on your next run from
`.troupe/artifacts/<artifact id>/state.json` in the workspace, or now with the
`artifact_state` tool, which also saves it under the same rule. A server's own view (not an
artifact) has no shared state: keep its state in the server.

## Deploying a server with views

- The plane needs an artifacts host and artifacts on. With either missing, no view is kept and
  the call says so.
- The server must be in the profile the session runs on, with the tools the page calls
  allowed. Leaving a server out of a profile, or denying its tools, is how a view is turned off
  for that profile: the page draws, every call is refused.
- Views cost no team storage and never appear in the gallery. They are deleted with the
  session.
- A view's address is signed for one person and one view for two hours and rechecked against
  the session on each request. The client fetches a new one when the page is reopened.

## Before shipping a view

- `tools/list` names the `ui://` URI; `resources/read` answers it with `text/html;profile=mcp-app`.
- The page sends `ui/initialize`, then `ui/notifications/initialized`, and reads the result
  from `tool-result`'s text.
- No external script, style or font; no storage; every `fetch` target is in `connectDomains`
  as an origin, and reachable from a person's browser.
- Each `tools/call` is one the person would say yes to when shown the arguments.
- Tested on a pod session from the console or the web build; the terminal and the desktop
  window show the link only.
- The document is under 2 MiB, at most 16 domains, and the plane's `blocked` list is empty.

## A minimal page

```html
<!doctype html>
<html><head><meta charset="utf-8"><title>Pick a slot</title></head>
<body>
<p id="slots">Waiting for the host.</p>
<button id="book" disabled>Book</button>
<script>
let next = 1, chosen = null;
const send = (m) => parent.postMessage({ jsonrpc: "2.0", ...m }, "*");
const ask = (method, params) => { const id = next++; send({ id, method, params }); return id; };
const init = ask("ui/initialize", {
  protocolVersion: "2026-01-26", appInfo: { name: "scheduler", version: "1" }, appCapabilities: {}
});
addEventListener("message", (e) => {
  const m = e.data;
  if (m.id === init) { send({ method: "ui/notifications/initialized" }); return; }
  if (m.method === "ui/notifications/tool-result") {
    const slots = JSON.parse(m.params.content[0].text);
    const p = document.getElementById("slots");
    p.textContent = "";
    for (const s of slots) {
      const b = document.createElement("button");
      b.textContent = s;
      b.addEventListener("click", () => { chosen = s; document.getElementById("book").disabled = false; });
      p.append(b, " ");
    }
    send({ method: "ui/notifications/size-changed", params: { height: document.body.scrollHeight } });
  }
  if (typeof m.id === "number" && m.id > init && m.error) document.getElementById("slots").textContent = m.error.message;
  if (typeof m.id === "number" && m.id > init && m.result) document.getElementById("slots").textContent = m.result.content[0].text;
});
document.getElementById("book").addEventListener("click", () =>
  ask("tools/call", { name: "book_slot", arguments: { slot: chosen } }));
</script>
</body></html>
```

The server's `pick_slot` returns its slots as a JSON array in the text; `book_slot` is the one
call the person approves.
