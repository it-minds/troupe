---
number: 1126
title: "The daemon's mcp.tools and mcp.call keep one MCP session per connection and workspace, ended when the connection closes or the entry goes; ending a caller's sessions is one bounded wait; and a person's renewed token on a pod drops their own older session"
date: 2026-11-28
status: accepted
issue: 1046
paths:
  - apps/troupe_gateway/lib/troupe/gateway/mcp_sessions.ex
  - apps/troupe_gateway/lib/troupe/gateway/local_sources.ex
  - apps/troupe_gateway/lib/troupe/gateway/daemon.ex
  - apps/troupe_core/lib/troupe/session/mcp.ex
  - apps/troupe_core/lib/troupe/mcp/tool.ex
  - apps/troupe_protocol/lib/troupe/mcp/sessions.ex
  - apps/troupe_protocol/lib/troupe/mcp/client.ex
  - apps/troupe_protocol/lib/troupe/mcp/server.ex
gist: "daemon mcp.tools/mcp.call: one Troupe.MCP.Sessions per {connection, workspace} under Gateway.MCPSessions, ended on close, retained on mcp.add/remove and each call; end_all one 1.5 s wait, DELETE killed not timed out; person-mode superseded by Server.owner"
---
Issue #1046 (known defects D50, D51, D119). Narrows Decisions 746 and 757.
**A connection's calls are one MCP session.** `mcp.tools` and `mcp.call` opened a session
per call: `initialize`, the request, a `DELETE`. Now the connection that asked holds a
`Troupe.MCP.Sessions` for each workspace it names (`nil`, the person's own files), started
on its first call under `Troupe.Gateway.MCPSessions`, last in the daemon's tree, and watching
the connection: it stops when the connection closes, and its sessions are ended then. A
server's entry written or taken out (`mcp.add`, `mcp.remove`) ends, in every holder, the
sessions of what its workspace may no longer call, and every call does the same first, so a
file edited by hand is caught up with. A server that issues no session id is called without
one, as before; a call with no connection opens and ends its own, as 746 has it.
**Ending is one bounded wait.** A holder's stop and `retain/2` send every `DELETE` at once
and wait 1.5 s for them all, not 3 s each, eight at a time; one `DELETE` on its own (a
replaced session, a `400`) is waited 3 s. Each runs in a process that is killed when the
wait is up rather than cut off by a receive timeout: Finch puts a connection whose request
timed out back in its pool still waiting on that answer, and the next request lent it waited
behind it; one whose process died is closed and dropped.
**A person's renewed token on a pod.** A person-mode call now carries whose credential it
is, the session's owner from its attribution (`Troupe.MCP.Server`'s `owner`), and the
session it opens takes out the same owner's older one for that server. The pod still holds
no credential to end it with, so it is dropped from the table and left to the server's
expiry. A person-mode session with no owner said replaces nothing, as before.
## Not chosen
- One holder per connection across workspaces: a workspace's file may give a name another
  meaning, and a call in one workspace would end the sessions another still calls.
- Ending sessions in the background after a stop returns: the daemon's own stop would take
  the `DELETE`s down with it before they were sent.
- Ending a person's replaced session on a pod: it needs their old credential kept past the
  call, which 746 refuses; the plane would have to hand the pod a way to end it.
## If undone
Every call a desktop app relays to a person's server is three requests and a session the
server must forget; a slow server makes every stop take seconds per session and the next
request to it wait; a pod's table grows by a session at each renewal of a person's token.
