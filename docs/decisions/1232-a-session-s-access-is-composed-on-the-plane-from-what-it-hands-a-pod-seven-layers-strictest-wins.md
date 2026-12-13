---
number: 1232
title: A session's access is composed on the plane from what it hands a pod, seven layers, strictest wins, nothing of the session's content
date: 2026-12-12
status: accepted
issue: 1563
paths:
  - apps/troupe_plane/lib/troupe/plane/admin/session_access.ex
  - apps/troupe_plane/lib/troupe/plane/admin/api.ex
  - apps/troupe_protocol/lib/troupe/protocol/agent_check.ex
gist: "admin.session.access {session_id, as_of} and admin.access.check {filter, server, as_of}, both roles: tools × {verdict allowed|ask|refused, decided_by, 7 layers: toolkit server (grant), toolkit tool list, reach, identity, agent permission, profile rules, sensitive}; strictest wins as the pod's gate judges; no person's own rules on a pod, said in words; last_turn from the row's per-turn toolkit record else now with reason; answer names toolkit version+hash, profile generation, read time; never content; protocol carries each built-in's default permission"
---

- **Where it is composed.** On the plane, in `Troupe.Plane.Admin.SessionAccess`, from the
  same sources an activation reads: the bundle the session's pod loaded (its servers, each
  one's tool list and credential mode, under the team's grant), the profile's egress and
  the cluster policy, the profile's `mcpIdentities`, the agent's definition, the profile
  chain's rules as `Extends.rules/1` hands them to a pod, and the row's sensitive mark with
  the profile's `sensitive` rules. A client composing this itself would say what the bundle
  says rather than what the plane enforces, and would have to copy the pod's gate to say it.
- **How a verdict is reached.** Seven layers in a fixed order, each `ok`, `ask`, `no` or
  `na` with its value and the source it was read from. The strictest wins, judged as the
  pod's gate judges a call: a `no` anywhere refuses; a rule's `allow` runs a call the agent
  would have asked about; else an `ask` asks. Within one profile's rules the most specific
  covering rule holds, across the chain the strictest. A rule naming an MCP server with no
  dot covers the server's every tool; one with a dot names `server.tool`. A rule with a
  pattern on a built-in narrows some calls, which no tool-level verdict can judge, and is
  named rather than counted. The plane does not depend on the harness, so the protocol
  carries each built-in's default permission (`AgentCheck.default_permission/1`), held to
  the tool modules by core's test.
- **No person's own rules.** A pod reads no file of the person's and none of the
  organisation's enforced rules, which are for people's own computers. Layer 6 says so in
  words and the answer carries `own_rules: none_on_platform`, so a reader does not wonder
  what else might narrow it.
- **Two readings.** `last_turn` reads the toolkit version and hash from the per-turn record
  on the session's row where it has one the plane still holds; otherwise it answers as
  `now` and says why in `reason`. `now` resolves the toolkit as the next wake will. The
  profile, its rules and reach are read as they stand; the answer names the toolkit's
  version and hash, the profile's generation and the time of reading.
- **Tools the toolkit does not list.** A `tools: all` server has rows only for the tools a
  rule or the agent names outright; a named tool a list leaves out has a row refused at
  layer 2, so a rule written for it is seen idle. The rest are learnt by `admin.mcp.call`.
- **Who may read.** Both roles: a team admin their teams' sessions as `admin.sessions.list`
  draws them, `not_found` for another's. A private session is `invalid_params`: it runs on
  its owner's computer under their own configuration, which the plane does not read.
  Nothing of a session's content is in either answer.

**Not chosen.** Asking the pod what it would decide: a sleeping session has no pod, and the
answer must be the same for a hundred sessions in one read. Calling `Troupe.Config.Permissions`
from the plane: the plane depends on the protocol alone. Keeping a profile's history to read
rules as of the last turn: the plane keeps none, and the answer says what it read instead.
