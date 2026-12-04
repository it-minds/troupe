# The runtime bet, and the way out

## Elixir on the BEAM

Troupe is written in Elixir on Erlang/OTP; the pinned versions are in
[the tech stack](../developer/tech-stack.md#toolchain). Most of its failure handling comes
from the runtime rather than from code the project wrote. Every agent, model request, tool
run and subagent is a process, and they handle failure by supervision:

- a tool that crashes returns an error, and the agent carries on;
- an agent that dies is restarted and rebuilt from the session's log;
- if the runtime itself dies, its sessions come back dormant, and one that was mid-turn
  makes no model call until someone activates it.

The project accepts the cost: a runtime fewer people know.

![One session as a tree of processes, and a ledger of what the BEAM brings against Rust or Go](../diagrams/media/11-why-the-beam.svg)

## One harness, laptop and pod

The daemon on a laptop and the worker on a pod are one codebase. The terminal, the desktop
app and anything written against the protocol work in both places. Either can restore the
other's sealed sessions, and a session sealed on a plane-light restores on a cluster.

## One open protocol

Everything a client does goes over [PROTOCOL.md](../../PROTOCOL.md), with a JSON Schema for
every message. Troupe's own clients use no other door, and a conformance client written
from the protocol alone proves it in CI. Within version 1, fields and event types are only
ever added, and CI fails a breaking change. MCP, ACP and A2A are ways in that grant nothing
of their own.

## The way out

No page documents how to leave Troupe or how to export your sessions. The facts that bear
on it:

- A local session's log is a plain JSONL file on the person's machine. On a plane, sealed
  segments are compressed JSONL, encrypted under keys in your OpenBao.
- The model is a line of configuration: Anthropic, OpenAI, or a gateway you already run.
- The clients can be replaced: any client can do what Troupe's own do.
- The services under a plane, PostgreSQL, object storage, OpenBao and the identity
  provider, are yours.

## Reference

- [Tech stack](../developer/tech-stack.md)
- [The harness](../developer/architecture.md#14-failure-matrix)
- [A worker pod](../developer/architecture-remote.md#12-a-worker-pod)
- [How Troupe works](../how-it-works/index.md)
- [ARCHITECTURE.md](../../ARCHITECTURE.md#5-where-state-lives)
- [PROTOCOL.md §11](../../PROTOCOL.md#11-schemas-and-compatibility), [§14](../../PROTOCOL.md#14-which-protocol-carries-which-boundary)
