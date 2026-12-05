# The plane's own model

Every model call a session makes is the session's, from a pod or a person's own machine.
The plane can also have a model of its own, for a few things it does for its
administrators before or beside any session. It is **off** until a platform admin turns
it on, it spends on a key the **deployment** gives it, and each thing it is asked for is a
**purpose** with a switch of its own.

## What it is, and what it is not

- **One client in the plane.** It speaks OpenAI's Chat Completions shape, not streamed, and
  asks for an answer in JSON to a schema each purpose gives. A gateway such as LiteLLM,
  OpenAI, Ollama, OpenRouter, Azure OpenAI and Gemini's OpenAI endpoint are reached that
  way; a provider that speaks only its own API, Anthropic's included, is reached through a
  gateway.
- **Never a session's words.** A purpose hands the model what the plane already holds: a
  ledger figure, a team's or a profile's name, a trigger's webhook event. A transcript, a
  prompt or a tool's answer is not the plane's to hand.
- **Not a session.** No session reaches this model, it runs no tools, and nothing a
  person's own machine sees comes from it. The plane stays out of a live session's data
  path.
- **Not anybody's budget.** Its calls are kept in a table of their own, not in the ledger
  sessions are charged in, and no ceiling counts them: the spend is on the deployment's
  key.

## Turning it on

On **Policy**, the group *What the plane may ask a model*:

| Setting | Default | What it is |
|---|---|---|
| `assistant` | off | whether the plane may ask its model at all |
| `assistant_provider` | `openai` | the type of API: `openai`, `ollama`, `openrouter`, `azure_openai` or `gemini`. `anthropic` is refused: it does not speak Chat Completions. A gateway is `openai` with its address |
| `assistant_base_url` | empty | where the provider is: a gateway's URL, Azure's resource (`https://<resource>.openai.azure.com`), an Ollama server. Empty is the provider's own API |
| `assistant_auth` | the provider's own header | how the key is presented: `api-key` for Azure and a bearer token for the rest, or `Authorization: Bearer` everywhere |
| `assistant_model` | empty | the model, as the provider names it; for Azure, the deployment's name |
| `assistant_<purpose>` | off | one per purpose, listed while `assistant` is on |

The type picks the default address, the header the key goes in, and Azure's `api-version`
(`2024-10-21`), as a profile's provider types do. Ollama's own address is a person's
machine, which the plane may not reach, so an Ollama server needs `assistant_base_url`, as
Azure does.

### The key

The key is `TROUPE_ASSISTANT_KEY`, from a Secret the chart names:

```yaml
plane:
  assistant:
    secretName: troupe-plane-assistant
    secretKey: api-key
```

Both are empty by default, and then no variable is rendered. The key is never a setting
and never a row: it is read from the environment, sent in one header to the provider, and
nowhere else, not in a log line and not in an error. The group's line on Policy says
*Key: set* or *Key: missing* and nothing more. Ollama needs none.

With `assistant` on and the key, the address or the model missing, every ask answers
*not configured*, and the line under the group says which is missing.

## Egress

`assistant_base_url` is held to exactly what a trigger's `notify_url` is held to: an
absolute `http` or `https` URL, not loopback, link-local, the unspecified address or a
cloud's metadata address, by its name and by every address the name resolves to, checked
when it is saved and again at every call, and the request goes to the address that passed
with no redirect followed. A model on the cluster's own network has a private address,
which passes. There is no exception list and no setting that loosens it.

The host must be on the plane's egress allowlist ([What Troupe dials](../egress-allowlist.md)):
the gateway's, the Azure resource's, or with no address set the provider's own
(`api.openai.com`, `openrouter.ai`, `generativelanguage.googleapis.com`).

## A call

One request, with a timeout of sixty seconds:

- `response_format` with the purpose's schema, and the schema in the instructions as well.
  A provider that refuses the request with a 400 is asked once more without
  `response_format`. Whatever it did, the answer is parsed and held to the schema; one that
  does not hold is *a malformed answer* and is not shown.
- A 429 or a 5xx is tried once more, a moment later.
- Every call names Troupe: `User-Agent: troupe-plane/<version>`. To a gateway, an `openai`
  provider with an address, LiteLLM's `metadata.tags` (`troupe-plane`,
  `troupe-plane-<version>`, `troupe-plane-<purpose>`) and `metadata.spend_logs_metadata`
  (`client`, `version`, `purpose`) as well. A provider's own API gets the User-Agent alone.

What an ask can answer besides the answer, each with a sentence the console shows:

| Class | When |
|---|---|
| `assistant_off` | `assistant`, or the purpose's switch, is off |
| `assistant_not_configured` | the key, the address or the model is missing |
| `provider_refused` | the provider answered 4xx (a wrong key, an unknown model, a 429 twice) |
| `provider_unreachable` | no answer, a 5xx twice, or an address the plane may not reach |
| `malformed_answer` | an answer that does not hold to the purpose's schema |

## Cost, and the record of calls

The cost is the gateway's: `usage.cost` in the answer, else its `x-litellm-response-cost`
header, read whatever the provider type, in millionths of a dollar on the digits. Where
neither is there the call is **unpriced**, recorded at 0. There is no price table.

Every ask that reaches for the provider is one row in `assistant_calls`, whatever
happened: the purpose, the model, input and output tokens, `cost_micros` and `priced`, the
gateway's request id, who asked (the administrator's subject, or `plane` for a call
nobody asked for), how long it took, and how it ended (`answered`, `refused`, `unreachable`
or `malformed`, with `_unformatted` where it was asked again without `response_format`
and `_retried` where a 429 or a 5xx was tried again). An ask refused before any request,
off or not configured, writes none. Rows older than thirteen months are removed by an
hourly pass; the ledger keeps its own rows, so there is no longer period to follow.

`admin.overview` carries, for a platform admin, `assistant`: this calendar month's (UTC)
`calls`, `cost_micros`, `unpriced` and `since`, zeros where there were none, and `asks`,
the purposes that may be asked now.

## Purposes

Each purpose is one module (`Troupe.Plane.Assistant.Purpose`) and one switch,
`assistant_<name>`, off. It declares what it tells the model, the schema of the answer,
and what it hands the model, built from what the plane holds.

| Purpose | Switch | What it does |
|---|---|---|
| `usage_analysis` | `assistant_usage_analysis` | a short written reading of a month's spend |

### Reading the month's spend

`admin.assistant.usage`, a platform admin's, with `team` (optional; absent is every team)
and `period` (`this_month`, the default, or `last_month`, calendar months in UTC). The
model is handed the ledger's figures for the period: the totals, by model, by profile and
by team, the calls nobody priced, and the ceilings of the platform, the teams and the
profiles with a monthly budget, each with what has been spent against it. Never a
person's subject, name, ceiling or spend (a small team's figures could name one), no
session id and nothing a session said.

It answers `{analysis, model, cost_micros, priced, asked_at}`: where the spend went, what
is unpriced, and which ceiling will bind first. An answer is kept ten minutes per team and
period and served again with the `asked_at` of the call that made it, so a second click
spends nothing and writes no row. Over MCP it is the tool `admin_assistant_usage`, as
every admin method is.

On the console's **Overview**, a card *Ask the plane* is there while `assistant` and
`assistant_usage_analysis` are both on: one button, **Read this month's spend**, the answer
as text with the model and its cost under it, or the class's sentence in its place.
