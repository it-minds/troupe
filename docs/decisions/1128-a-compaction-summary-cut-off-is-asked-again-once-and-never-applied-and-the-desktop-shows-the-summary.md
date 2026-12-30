---
number: 1128
title: "A compaction summary the output cap cut off is asked again once, briefer and with a larger cap, and never applied; the desktop shows a compaction's summary under its line, shut until opened, with the range it folded and the model that wrote it"
date: 2026-11-28
status: accepted
issue: 1273
paths:
  - apps/troupe_core/lib/troupe/agent/server.ex
  - apps/troupe_core/lib/troupe/agent/state.ex
  - apps/troupe_protocol/lib/troupe/protocol/schema.ex
  - clients/gui/packages/client/src/transcript.ts
  - clients/gui/apps/desktop/src/views/Session.tsx
  - clients/gui/apps/desktop/src/views/Frames.tsx
  - clients/tui/lib/troupe/remote/translate.ex
gist: "summariser first cap clamp(last prompt/10, 4000, 8000) with a word limit; stop max_tokens: compaction_failed {truncated, asked_again, stopped}, asked again briefer with twice that cap (<=16000); cut again: compaction_failed {truncated}, conversation kept, /compact told by llm_error; desktop: compacted line names folded_through and model, summary in a shut reasoning-style frame"
---

Issues #1273 and #1272. Narrows Decision 659, which asks a turn's cut-off reply again once
and left the summariser's reply unlooked at, and Decision 774, whose "a summary that fails"
now includes one cut off twice. A summary that stopped at `max_tokens` replaced everything
before it with text that ends mid-thought, logged as a whole `compacted`.

**Asked again once.** The first call is capped at a tenth of the tokens of the last prompt,
4,000 to 8,000, and its instruction names a word limit under the cap. Its cut-off reply is
not applied. It is written as `compaction_failed` with `truncated: true` and
`asked_again: true`, its call as `stopped`, so the listing, the ledger (a row of its own,
under its own request id), the session's summary and a replay count it as any call given up
on. The summariser is asked again with the same split and twice the first call's cap, at
most 16,000, held as every call is to the model's cap and an enforced `max_tokens`, and an
instruction that says the last summary was cut off and asks for fewer words than the first
did. Both: a ceiling can leave the cap where it was, and the shorter ask still helps.

**Cut off again: not compacted.** The conversation stays as it was, the second call is
written as `compaction_failed` with `truncated: true` and the error "the summary was cut off
at its cap of N tokens twice", and a `/compact` is told in the `llm_error` sentence a
refused summary gets. The worker log says each step under `root turn N summary`.

**`reason` keeps its meaning.** It says why the compaction ran (`manual`, `threshold`,
`context_overflow`), which clients read to tell a person's `/compact` from the harness's;
`truncated` beside it says how the summary failed. A client draws nothing for one with
`asked_again`: a `compacted` or a second `compaction_failed` says how it ended.

**The desktop shows the summary.** The `compacted` line says which part it folded and who
wrote the summary ("…: cheap-model summarised everything through event 412", from
`folded_through` and `model`, each left out where a log does not carry it). Under it the
summary is drawn in the reasoning block's control, shut until opened (open at the
everything level, as thinking is), its head "summary · N words". The console draws no
lifecycle lines, so it is unchanged.

Not chosen: applying the second cut-off summary marked `truncated: true` on `compacted`
(the session would still go on from a summary that ends mid-thought, the thing #1273 is
about); summing both calls onto one event (the ledger reconciles per gateway request id,
and one row for two requests reads as one missing and one mismatched); a profile setting
for the summariser's cap (left for a later issue: the bounded rule covers the case seen).

If undone, a summary the cap cut off stands for the whole session before it, and a person
cannot see what a compaction kept.
