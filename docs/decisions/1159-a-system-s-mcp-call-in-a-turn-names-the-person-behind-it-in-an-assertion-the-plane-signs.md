---
number: 1159
title: A system's MCP call in a turn names the person or team behind it in an assertion the plane signs, on a server the profile marks actingFor, and names nobody for a repository trigger
date: 2026-12-03
status: accepted
issue: 1385
paths:
  - apps/troupe_plane/lib/troupe/plane/acting_for.ex
  - apps/troupe_worker/lib/troupe/worker/acting_for.ex
  - apps/troupe_core/lib/troupe/mcp.ex
  - apps/troupe_core/lib/troupe/agent/server.ex
  - apps/troupe_protocol/lib/troupe/mcp/server.ex
  - apps/troupe_protocol/lib/troupe/mcp/client.ex
  - apps/troupe_plane/lib/troupe/plane/bundles/effective.ex
  - charts/troupe/crds/workerprofile.yaml
gist: "mcpServers[].actingFor (bundle acting_for) on a client_credentials server: each call in a turn carries X-Acting-For-Assertion, an ES256 JWT the plane signs with troupe-session-tokens (JWKS every version), iss base URL, aud server URL, act = identity subject (the bearer's), sub/email/preferred_username/groups or a team's groups, src, 600 s; asked over mcp.acting_for; turn's person (if they may steer) else owner / own trigger's owner / team trigger's groups; none for a repository trigger; reused per server, re-signed once on an expired 403; never in the MCP session key"
---

A profile calls a client-credentials server as one caller (747), so the server cannot tell
whose turn a call is in and shows every person what the system may see.

- **Turned on per server**: `actingFor: true` on a profile's `mcpServers` entry, `acting_for`
  in a bundle, only beside `client_credentials`. A bundle that says it elsewhere is refused;
  a profile is reported in `identity_problems` and the flag is not carried to the pods.
  Narrows 747: the plane projects `actingFor` onto `mcpServers` beside `credentialMode`.
- **The plane signs, the pod asks.** `mcp.acting_for {session_id, server, actor}` for a
  session the pod holds. The plane reads whom to name off its rows, the server's URL and the
  identity's subject off the profile, and signs with the session-token transit key, whose
  JWKS already publishes every version: one issuer and one key set for servers to trust,
  and no new key for pods to hold. `act` is `MCPIdentity.subject/1`, the name the client
  assertion (978) makes the bearer token's subject. Audited, the assertion never.
- **Who.** The turn's person, kept on the agent's state from the input that started the
  turn, inherited by a sub-agent and folded back on a restart, and taken only where they
  may steer the session; else the owner; an own trigger's owner; a team trigger's linked
  groups with no `sub`. Nobody, and no header, for a repository trigger, a principal's
  session or a test call. A deactivated person fails the call.
- **Narrows, never widens.** A call the header should go with and cannot is not made; there
  is no fallback to the system alone.
- **Reused** per session, server and person until a minute before expiry; a 403 saying the
  assertion expired gets one new one and one retry, any other reason fails the call.
- **Not in the MCP session key** nor its `ends_with`, which stay server and credential (746):
  the session is the system's, shared across the people whose turns use it.

Not chosen: a key of each profile's own in transit (servers would trust one issuer per
profile, and rotation would be per profile); the pod signing (it would hold the directory's
answers); token exchange at the identity provider (not every provider offers it, and the
server would need a second client).

Undone, the server answers every turn as the system again, and a person sees what the
system may.
