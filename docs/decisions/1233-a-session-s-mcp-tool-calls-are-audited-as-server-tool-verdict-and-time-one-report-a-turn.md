---
number: 1233
title: "A pod session's MCP tool calls are audit rows of server, tool, verdict and time, one report a turn of at most 500 calls, never arguments or results, a sensitive session's the same"
date: 2026-12-12
status: accepted
issue: 1564
paths:
  - apps/troupe_core/lib/troupe/session/mcp_calls.ex
  - apps/troupe_core/lib/troupe/tools.ex
  - apps/troupe_core/lib/troupe/agent/server.ex
  - apps/troupe_worker/lib/troupe/worker/mcp_calls.ex
  - apps/troupe_worker/lib/troupe/worker/session/manager.ex
  - apps/troupe_plane/lib/troupe/plane/audit/mcp_calls.ex
  - apps/troupe_plane/lib/troupe/plane/control/connection.ex
  - config/runtime.exs
gist: "Gate records server/tool/verdict(allowed|asked+answer|refused)/agent/at per MCP call; pod sends one session.mcp_calls a turn, <=500 calls + truncated; plane writes session.mcp_call rows as the owner; never args/results; sensitive the same"
---

# A pod session's MCP tool calls are in the audit as server, tool, verdict and time, one report a turn

"Could reach" is a claim; "did call, when, with what outcome" is evidence, which the audit lacked.

## Decision

- **What is recorded.** Every call to an MCP server's tool a pod session makes has its
  verdict recorded at the gate (`Troupe.Tools`), once, where the verdict is final: `refused`
  where `authorize/4` refuses it (a profile's deny, a rule's deny, a sensitive session's
  deny), `allowed`, `asked` with the `answer` the gate heard (`allow`, `deny`, or
  `unattended` where nobody was there) in `run_task/4`, and `allowed` for a view's call,
  which nobody is asked about. With it the server, the tool's name at the server, the agent
  that called and the time. A built-in tool's call and a person's client's tool's are not
  MCP calls; a call to a tool the session was never offered has no verdict to record.
- **What is never recorded.** The arguments, the result, any word of the session's. The pod
  does not send them, the plane's writer takes none, and an argument can hold what the
  session read. A sensitive session's calls are recorded the same way: the tool's name is
  the rule's word, not the session's.
- **One report a turn.** The pod's collector holds a turn's verdicts and sends them in one
  `session.mcp_calls` notification when the root's `turn_ended` is logged, so a turn of
  thirty calls is one message. A turn keeps at most 500 calls; past that they are counted,
  and the report says `truncated: k`, which the plane writes as one
  `session.mcp_calls_dropped` row with `count`, so the audit says where its evidence stops.
  A turn with no calls sends nothing. A notification, not a request as `usage.batch` is:
  there is no watermark to learn and the link queues what it cannot send yet.
- **The rows.** One `session.mcp_call` per call, kind `session`, subject the session, actor
  and `on_behalf_of` the session's owner as its row names them (a trigger's run's its
  principal), detail `{server, tool, verdict, answer?, agent, at}`. `occurred_at` is when
  the plane wrote the row, since the chain is walked in that order and a row dated back
  into it would break the chain; the call's own time is `at`. A pod reports only for a
  session it holds, without an epoch: a call made before a pod was fenced was still made.
  The rows of one report go in one transaction, so the chain's lock is taken once a turn.
- **Read as everything else.** `admin.audit.list` narrowed by subject lists one session's
  calls; a team admin sees their teams' sessions' through the existing session clause. The
  console's Audit page renders the rows with its existing columns; no new method.

## Not chosen

- Deriving verdicts from the session's log events: a refusal has no event of its own, and
  the gate is where the verdict is given. A laptop session's calls: no plane sink there.
- The call's time as `occurred_at`: a row dated before the chain's head breaks `verify`.

## If undone

A record taken anywhere but the gate covers some transports and not others; an argument in
a row puts a session's words before readers they are not for; an unbounded report lets a
runaway turn write thousands of chained rows under one lock.
