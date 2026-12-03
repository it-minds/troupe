---
number: 1157
title: An administrator's test call of a profile's MCP tool runs on a pod of the profile, never on the plane, says each step and keeps nothing
date: 2026-12-03
status: accepted
issue: 1378
paths:
  - apps/troupe_plane/lib/troupe/plane/admin/mcp_call.ex
  - apps/troupe_worker/lib/troupe/worker/mcp_probe.ex
  - apps/troupe_worker/lib/troupe/worker/plane/commands.ex
  - apps/troupe_protocol/lib/troupe/mcp/client.ex
  - clients/gui/apps/console/src/views/ToolCall.tsx
gist: "admin.mcp.call {profile, server, tool?, arguments?, confirm?}, platform admin: plane pushes mcp.probe to a healthy pod of the profile, which calls through MCP.authorized + Client as a session does; steps credential/connection/discovery/call, stop at first failure; claims never the token; non-read-only tool needs confirm = its name; person explained; no pod said; audited mcp.call without arguments or answer; answer stored nowhere"
---

- **Where.** `admin.mcp.call` pushes `mcp.probe` over the control channel to a healthy pod of
  the profile, the least busy first, and the pod calls the server with the server as its
  bundle loaded it, `Troupe.MCP.authorized/2` and `Troupe.MCP.Client`: the network, egress
  and identity its sessions have. The client tells a `trace` function on the server of each
  request (method, status, headers without the credential header, time). With no pod up the
  answer is `no_pod` with what to do; nothing is started for it.
- **What it says.** Four steps, each `ok`, `failed` or `skipped` with when it started and
  how long it took: the credential (the mode; for `client_credentials` the token's claims,
  never the token), the connection (the name resolved, `initialize`, and the cluster
  policy's word on the host, added by the plane), discovery (`tools/list`, the allowlist,
  `readOnlyHint`, the chosen tool's input schema) and the call (`tools/call`, the error
  object, the raw result, cut past 64 KiB). The first failure stops it, named in
  `stopped_at`. Without a tool it ends after discovery.
- **Guard rails.** A platform admin's alone: the server answers as the profile, whose data is
  every granted team's, and a team admin administers a team. A tool the server does not mark
  read-only is called only with `confirm` equal to its name; otherwise the call is skipped
  and the answer is `confirm`. A `person` server is explained without a push. Each attempt is
  audited as `mcp.call` on the profile with the server, tool, outcome, step and pod, never
  the arguments or the answer, which is shown to whoever asked and stored nowhere.

**Not chosen.** Calling from the plane's own pod: another network path and identity, which
passes where sessions fail and the other way round. A copy of the session's call path in the
probe: it would drift from what sessions do. Keeping answers, or the token in the answer: a
tool's answer may hold people's data, a token is a credential. A short-lived job with the
profile's identity when no pod is up: more than the check needs today. Team admins: a
profile is not one team's.

**If undone.** A call from the plane proves nothing about the pods; a stored answer is
people's data kept where no retention reaches it; a token in an answer is a credential in
the browser and the logs; without the confirmation a test call can change a real system.
