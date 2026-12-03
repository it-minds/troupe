---
number: 1150
title: There is no public plugin boundary before 1.0; every seam is an internal behaviour with a named failure policy, reached through the behaviour, with its first implementation in the tree
date: 2026-12-03
status: accepted
issue: 1348
supersedes: [1145]
paths:
  - apps/troupe_plane/lib/troupe/plane/notifications.ex
  - apps/troupe_plane/lib/troupe/plane/triggers/notify.ex
  - apps/troupe_plane/lib/troupe/plane/fleet/provisioner.ex
  - apps/troupe_protocol/lib/troupe/kms.ex
  - apps/troupe_core/lib/troupe/llm/provider.ex
gist: No public plugin boundary before 1.0; a seam is a behaviour with a failure policy in its moduledoc, in-tree first; chat tools through one webhook channel; reopened by an outside connector or 1.0
---

- **Decided.** Troupe publishes no plugin boundary before 1.0: no wire contract, no
  connector resource or manifest, no marketplace. Each seam (list below) is an Elixir
  behaviour, or a TypeScript interface in the clients, whose moduledoc names its failure
  policy (fails open or fails closed, and what the caller does). Callers reach a seam
  through the behaviour and name no implementation; the first implementation is in the
  tree and reviewed; the behaviour says it has no public contract
  ([conventions.md](../developer/conventions.md) section 2a). Chat tools are reached by one
  templated webhook channel (#1346), never by code written for a tool.
- **Answers 1145's open line** on the shape of a channel a plugin could provide: there is
  none yet: a channel stays internal to `notifications.ex` and is reached by the webhook.
- **Internal seams**, each a behaviour with a policy of its own: notification channel and
  event; inbound event source; source-control and credential provider; connector
  configuration; secret grant; file viewer; navigation and commands; LLM provider
  (`provider.ex`); and, as before, where workers run (`provisioner.ex`) and key
  management (`kms.ex`). The ones that check a request or hand out a credential fail
  closed; the ones that tell a person something fail open and say what was lost.
- **Not chosen.**
  - Third-party code in the plane's BEAM: the plane holds the credential vault, and what
    runs in it holds what it holds; in-process sandboxes have been escaped and withdrawn.
  - Plugin script in a host origin: forbidden by 803 and by what the artifact host's
    sandbox exists to prevent (948, 1048).
  - A marketplace: nobody has asked, and it needs signing and review nobody staffs.
  - A wire contract before 1.0: the schema changes most releases, and a contract frozen
    now is either broken, which makes it worthless, or stops a redesign still finding its
    shape (1131, 1132, 1140 and 1145 moved the areas it would freeze within a fortnight).
- **What reopens it**: the first outside organisation that commits to writing a
  connector, or 1.0, whichever comes first. The behaviours are then one design chunk from
  a contract.
- **What any future boundary keeps.** Third-party code runs out of process on a versioned
  wire contract with the current and the previous version served. A person's screen gets
  host-rendered declarations or sandboxed iframes on MCP Apps, never script in the host
  origin. Secrets stay with the plane, narrowed per call (1132). A manifest declares
  reach (hosts, grants, events) and the host enforces it. No plugin depends on another.

Undone, a seam is written without a failure policy and a lost delivery or a missing
credential has no answer, or a contract is published while the schema still moves and
each release breaks it.
