---
number: 1291
title: A session's reasoning effort and temperature are set from the chat and kept in its log, and every call is held to one ceiling, max_effort, the organisation's or the profile's
date: 2026-12-30
status: accepted
issue: 1520
paths:
  - apps/troupe_protocol/lib/troupe/protocol/effort.ex
  - apps/troupe_protocol/lib/troupe/protocol/organisation.ex
  - apps/troupe_core/lib/troupe/config.ex
  - apps/troupe_core/lib/troupe/agent/server.ex
  - apps/troupe_core/lib/troupe/llm/catalog.ex
  - apps/troupe_plane/lib/troupe/plane/fleet/extends.ex
  - apps/troupe_operator/lib/troupe/operator/resources.ex
  - clients/gui/apps/desktop/src/views/EffortSwitch.tsx
symbols:
  - Troupe.Config.effort_in_force/3
  - Troupe.Protocol.Effort.hold/2
gist: The session's effort and temperature are an event the root folds; `max_effort` (org, or profile `llm.maxEffort`) holds every call, lower-only
---

- **The choice is the session's.** `session.effort.set` has the root write
  `session_effort_changed` with the whole choice, so a resume, a move and a branch keep it.
  It is stored as asked and held at each call, so a ceiling that changes applies from the
  next turn.
- **Between turns.** A change waits for a running turn to end, as an agent switch does:
  a provider refuses thinking switched on inside a tool loop.
- **Who has it.** The root, and a subagent on the same model as the agent that delegated.
  An effort chosen for one model says nothing of another, which may refuse it. The
  summariser keeps its model's own.
- **One ceiling, `max_effort`.** An organisation enforces it and a profile sets it as
  `llm.maxEffort`, given the pods as `TROUPE_MAX_EFFORT`. It is lower-only along `extends`
  and across layers, as `max_tokens` is. It holds the model entry's effort, the session's,
  subagents' and the summariser's, and the person is told once a session.
- **One order for words and tokens.** The words are ordered; a budget in tokens is held to
  the tokens the ceiling's word stands for. A word nobody knows becomes the ceiling's under
  any ceiling but `max`.
- **A model that thinks unasked** is sent a ceiling of `medium` or lower even with no effort
  set, since its own default is `medium` or `high`. `none` and `minimal` go as `low`, the
  least it takes. Any other model with no effort set is sent none: a word could switch its
  reasoning on, so a ceiling does not reach a default the provider keeps to itself.
- **Temperature gives way.** It is never sent beside an effort, nor to a Claude model from
  4.7 on, which refuses it with or without thinking.
- **What a model takes** is the listing's word, then its name's. Unknown is allowed, and
  the provider's refusal is shown: a pod has no listing.
