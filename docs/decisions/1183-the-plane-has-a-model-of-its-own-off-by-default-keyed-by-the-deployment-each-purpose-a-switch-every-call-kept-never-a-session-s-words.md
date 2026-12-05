---
number: 1183
title: The plane has a model of its own, off by default and keyed by the deployment, one client in the plane, each purpose a module with its own switch, every call kept, and never a session's words; the first purpose reads a month's spend
date: 2026-12-05
status: accepted
issue: 1441
paths:
  - apps/troupe_plane/lib/troupe/plane/assistant.ex
  - apps/troupe_plane/lib/troupe/plane/assistant/client.ex
  - apps/troupe_plane/lib/troupe/plane/assistant/purpose.ex
  - apps/troupe_plane/lib/troupe/plane/assistant/usage_analysis.ex
  - apps/troupe_plane/lib/troupe/plane/settings.ex
  - apps/troupe_plane/lib/troupe/plane/admin.ex
  - charts/troupe/templates/plane-deployment.yaml
  - clients/gui/apps/console/src/views/AskThePlane.tsx
gist: "Troupe.Plane.Assistant: one Chat Completions client (JSON to a schema, response_format dropped once on a 400, one retry on 429/5xx), settings group assistant (off) + provider/base_url/auth/model, key TROUPE_ASSISTANT_KEY from plane.assistant.secretName only; base URL held to notify_url's checks; assistant_calls (13 months), not usage_records; purposes are modules with assistant_<name> switches; usage_analysis = admin.assistant.usage + Overview's Ask the plane; narrows 675"
---

Issue #1441. **Narrows Decision 675**: the plane now holds one model key, the deployment's
own, which it uses for itself and hands to nobody. Decision 288 (no price table) and 932
(the plane never depends on the core at run time) stand.

- **One client, in the plane.** `Troupe.Plane.Assistant.Client` makes one non-streaming
  Chat Completions call in the plane's own words, not a copy of the core's adapters: the
  type's address, key header and Azure `api-version` from `Troupe.Protocol.ProviderTypes`,
  `response_format` with the purpose's schema and the schema in the instructions, asked
  once more without it on a 400, one retry on a 429 or a 5xx, sixty seconds. The answer is
  parsed and held to the schema whatever the provider did. Classes: `assistant_off`,
  `assistant_not_configured`, `provider_refused`, `provider_unreachable`,
  `malformed_answer`, each a sentence. `User-Agent: troupe-plane/<version>` on every call;
  LiteLLM's `metadata.tags` and `spend_logs_metadata` only to `openai` at a base URL.
- **Configured by settings, keyed by the deployment.** `assistant` (off), the provider
  (the Chat Completions types, not `anthropic`), base URL, auth and model, in a group of
  their own. The key is `TROUPE_ASSISTANT_KEY` from `plane.assistant.secretName`: never a
  setting, a row, a log line or an error; the group says set or missing, and what an ask
  lacks. The base URL is held to exactly `notify_url`'s checks, at save and at every call,
  through `Notify`; a private address passes, and nothing loosens it.
- **Each purpose a module and a switch.** `Assistant.Purpose`: name, instructions, schema,
  input, and `assistant_<name>` (off, shown while `assistant` is on). A purpose hands the
  model what the plane holds, never a session's words; no session reaches this model.
- **Every call kept.** One row in `assistant_calls` per ask that reached for the provider,
  the outcome naming a retry; cost from `usage.cost` or `x-litellm-response-cost` on the
  digits, else unpriced at 0. Not `usage_records`, no budget counts it, removed past
  thirteen months since the ledger keeps its rows. `admin.overview` carries the month's.
- **The first purpose.** `usage_analysis`: `admin.assistant.usage {team?, period?}`, a
  platform admin's, hands the period's figures by model, profile and team and the
  platform's, teams' and profiles' ceilings, never a person, a session id or content;
  answers kept ten minutes per team and period. Overview's *Ask the plane* card.

Not chosen: a setting for the key (anybody who reads settings would read it); the ledger's
table (a plane call would count against a team); a price table or `llm.prices` here (288);
an exception list for the address (one more way round the check). Undone, the plane has
no model, and the purposes that follow (#1442, #1443, #1444) have nothing to ask.
