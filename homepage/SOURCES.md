# Where the home page's words come from

One row per sentence or label on `index.html`, with the file and heading it was taken
from. `origin/main:` marks text read from `main` before the documentation was
consolidated; the rest is in this tree. A row marked **new label** is wording written for
this page: a heading, a caption or a control, which states nothing the source does not.
`scripts/homepage.py` leaves this file out of the site.

## The first screen

| On the page | Source |
| --- | --- |
| `<title>` Troupe: an open-source harness for AI agents, run under profiles you control | the lede below |
| The description, Open Graph and Twitter tags | the lede below; the image is docs/assets/social-card.png and its alt text the documentation's (docs/overrides/main.html) |
| troupe (the bar's mark and name) | the name |
| Evaluate it · Docs · GitHub (top links) | **new label** (the brief's two doors) |
| troupe (wordmark) | the name |
| An open-source harness for running AI agents remotely, under deterministic profiles: a profile decides which tools and MCP servers its agents can use, and the harness checks every call against it. | the maintainers' wording (2026-12-06); docs/admin/profile-options.md#per-tool-rules-on-a-profile ("an enforced layer"), docs/evaluate/what-it-can-touch.md ("The check runs in the harness before the tool runs, with no model call in it.") |
| On Linux or macOS / On Windows, in PowerShell | docs/quick-start.md#1-install |
| The two install commands | injected at build from docs/quick-start.md#1-install (`<!-- quick-start: sh -->`, `<!-- quick-start: powershell -->`) |
| Copy / Copied | **new label** |
| Beta · Apache-2.0 · nothing to sign up for | docs/quick-start.md#quick-start ("Troupe is a beta, Apache-2.0, and has nothing to sign up for.") |
| The desktop app, unsigned for now | origin/main:docs/README.md#troupe |
| The Troupe mask (image name) | afterglow.tokens.json `mark` |
| A session on a profile whose rules deny curl, paused where the rule refused its call. (hidden caption) | **new label**; describes homepage/replay/refused-curl.json |
| ↻ Replay | **new label** |
| The played lines: > Check with curl whether https://example.com answers, and tell me the status code. · session created as build · ✗ shell curl -sS -o /dev/null -w '%{http_code}\n' https://example.com | homepage/replay/refused-curl.json: an excerpt of the worker's events.jsonl of `troupe run "..." --profile fixing --headless` on the development stack (troupe 0.57.0-beta, 2026-12-05), a profile with `permissions: {deny: ["shell(curl)"]}`, from its first event to the refused call; the model's words and the harness's are their own |
| refused | homepage/replay/refused-curl.json (the harness's message: "This call to shell was refused by the rule ...") |
| Refused by the harness itself. | the maintainers' wording (2026-12-06); homepage/replay/refused-curl.json: the refusal is the harness's message (apps/troupe_core/lib/troupe/tool.ex, `describe({:denied_by_rule, ...})`; `Permissions.describe/1`) |
| Nothing in the agent's own permissions stopped this call. A rule on its profile did, and no agent, repository or prompt can loosen that rule. | the recording: the agent `build` allows `shell` (apps/troupe_core/priv/agents/build.md), the refusal names the profile's rule; docs/admin/profile-options.md#per-tool-rules-on-a-profile ("across scopes the strictest holds", "nothing in a repository's .troupe/config.yaml loosens them") |
| shell, and the command | homepage/replay/refused-curl.json (the recorded shell call's args) |
| deny shell(curl) from the profile fixing | the same message: "refused by the rule deny shell(curl), from the profile fixing" |
| Nobody was asked. The harness checked the rule before the command ran, with no model call in it. | docs/evaluate/what-it-can-touch.md ("The check runs in the harness before the tool runs, with no model call in it."); the recording has no approval_requested for the call |

## Facts

| On the page | Source |
| --- | --- |
| Beta | docs/quick-start.md#quick-start |
| Apache-2.0 | LICENSE; docs/quick-start.md#quick-start |
| Nothing to sign up for | docs/quick-start.md#quick-start |
| On your own machine and on your team's Kubernetes cluster | origin/main:docs/README.md#troupe |

## What is different

| On the page | Source |
| --- | --- |
| // What is different; What is different | origin/main:docs/README.md#what-is-different |
| A session outlives its client | origin/main:docs/README.md#a-session-outlives-its-client |
| A session lives in the daemon on your machine, or on a worker pod of your team's plane, not in the terminal you started it from. | same |
| Close the terminal and the agent carries on. | same |
| `troupe daemon run`; Every client on the machine then sees the same sessions. | docs/quick-start.md#3-a-first-session |
| Quick start, a first session (link) | **new label** |
| An open protocol: bring your own client | the maintainers' wording (2026-12-06) for origin/main:docs/README.md#one-protocol-and-no-other-way-in |
| The protocol is a published contract, with JSON Schema for every message, and the terminal client and the desktop app have no other way in. Implement it and a script, a bot or an editor plugin of yours is a client too. | origin/main:docs/README.md#one-protocol-and-no-other-way-in ("a program of yours gets everything they get") |
| What every client reads is the session's own event stream, the events its log keeps, in order. | PROTOCOL.md (`subscribe` streams the log's events); diagram 2's "one protocol · same events everywhere" |
| `protocol/schema/v1/` | the directory the schema lives in |
| The conformance client is a client in Python's standard library that CI runs against a real daemon. | origin/main:docs/README.md#writing-a-client (item 3) |
| The conformance client (link) | **new label** |
| Every session is a log you can replay and audit | origin/main:docs/README.md#every-session-is-a-log-you-can-replay-and-audit |
| What a session did is its log: every prompt, model reply, approval and tool call, in order, each event carrying the hash of the one before. | same |
| The two events (shortened) | test/fixtures/approvals/open.jsonl, events 3 and 4 |
| Two events from a log the test suite keeps, shortened. | **new label** |

## IT signs off the tools

| On the page | Source |
| --- | --- |
| // IT signs off the tools | **new label** (reports/docs-consolidation/PLAN.md §6a) |
| An agent's tool list decides who does the work. The profile decides what can reach the session. | the maintainers' brief (2026-12-06): a profile's tool config against an agent's tool permissions; docs/admin/profile-options.md#which-agents-a-profile-has ("`agents` says who exists, `permissions` says what any of them may do") |
| The `support` profile, `account-desk` and `writer`, `mcp.crm.getClient` | **new label**: example names; an MCP tool's name is `mcp.<server>.<tool>` (apps/troupe_core/lib/troupe/mcp.ex, `tool_name/2`) |
| the harness refuses writer's own call | apps/troupe_core/lib/troupe/agent/definition.ex, `allows_tool?/2` ("The allowlist is enforced here, in the harness") |
| writer can delegate to account-desk and get the client's record back | apps/troupe_core/lib/troupe/tools/delegate.ex (a child's `finish` comes back to its parent) |
| a repository can bring an agent of its own that lists the tool | docs/admin/profile-options.md#a-repositorys-agents-and-skills-on-a-pod ("Other names are read as on a laptop") |
| in most harnesses they are the only line there is | the maintainers' claim (2026-12-06) |
| On the agent · agents/writer.md; its `tools:` list | an agent file's front matter (apps/troupe_core/priv/agents/answer.md) |
| Which agent may call what, inside one session. Another agent in the same session can still make the call. | the rows above |
| On the profile · WorkerProfile build; `permissions: deny: ["mcp(crm)"]` | docs/admin/profile-options.md#per-tool-rules-on-a-profile; `mcp(server)` is every tool of a server (docs/user/configuration/permissions.md) |
| What any session on the profile's pods may do. No agent, repository or prompt loosens it: across scopes the strictest rule holds. | docs/admin/profile-options.md#per-tool-rules-on-a-profile ("every session on its pods obeys them", "across scopes the strictest holds") |
| Troupe adds the profile. A team keeps support, with the CRM, beside build, which denies it, and privileged and restricted work run side by side, in different sessions on different profiles. Every session on build has its CRM calls refused, whichever agent asks. | the maintainers' brief (2026-12-06); docs/admin/profile-options.md#per-tool-rules-on-a-profile |
| Within one scope the most specific rule decides, and a refused call names the rule and the profile. | docs/admin/profile-options.md#per-tool-rules-on-a-profile |
| The desktop app's profile page, on its offline example data: one profile's rules and what each does. | **new label**; the images are the desktop app's profile page on its fake plane (reports/docs-consolidation/it-signoff) |
| What a rule does not do | **new label** |
| A rule is not a sandbox. A script, `sh -c '...'` or an alias runs what the rule never sees. | docs/user/configuration/permissions.md#recipe-per-tool-permission-rules ("A shell line is the commands it runs") |
| An allowed command sees the worker's environment, the profile's model key among it, until the sandbox clears it (#625). | docs/admin/security.md#3-a-worker-isolation-and-egress ("What a command inherits") |
| A profile that must keep its key from the agent denies `shell`. | same |
| Without Cilium a worker reaches any public address on 443 and 80, and the allowlist is checked only when a profile is admitted. | docs/admin/profiles-and-policy.md#4-troupepolicy ("Without Cilium the external ones are one wide rule, public addresses on 443 and 80, and the allowlist is a check at admission and reconcile, not on the wire.") |
| What the agent can touch (link) | docs/evaluate/what-it-can-touch.md title |
| Egress, with and without Cilium (link) | **new label** for docs/admin/profiles-and-policy.md#4-troupepolicy, which owns it |

## Built on Elixir

| On the page | Source |
| --- | --- |
| // Built on Elixir | **new label** |
| Built on Elixir, on the Erlang VM, which was made to run telephone switches that were not allowed to go down. | the stack (mix.exs); Erlang's origin at Ericsson, for telephone switches, is its own history (erlang.org) |
| Every agent is a state machine; An agent is an OTP gen_statem moving between idle, thinking, acting, compacting and done. The model call and each tool call run in processes of their own, the tool calls side by side, so the agent never blocks, and a message that arrives mid-turn waits for the turn's end instead of cutting into it. | apps/troupe_core/lib/troupe/agent/server.ex, the moduledoc ("The mailbox never blocks", "Input arriving while busy is postponed") |
| Event-sourced; A session's snapshots and checkpoints are only a cache: throw one away and replaying the log gives the same state. Every event carries a schema version, so a new release reads a log an old one wrote without rewriting a byte of it. | docs/developer/architecture.md#5-reading-old-logs ("Snapshots are cache", "A checkpoint event is cache in the chain", "Every durable event carries a schema version", "The hash chain is not recomputed") |
| Failure is supervised; An agent that crashes is restarted by its supervisor and rebuilt from its own log, and its tasks, its OS processes and its subagents go down with it rather than run on unwatched. A tool that fails becomes an error the model reads and corrects for. | apps/troupe_core/lib/troupe/agent/server.ex, the moduledoc ("Failure is supervision") |
| The architecture: the harness (link) | **new label** for docs/developer/architecture.md#1-the-harness |

## How Troupe works

| On the page | Source |
| --- | --- |
| // How Troupe works; How Troupe works | docs/how-it-works/index.md#how-troupe-works |
| The log is the session | docs/how-it-works/index.md#how-troupe-works |
| A session is its append-only, hash-chained log, and every client view, restart and audit is a fold over it. | same |
| Diagram 1, two windows over one log: its words (APPROVAL: edit_file, Change a file?, Allow once, the event names) | reports/docs-consolidation/homepage/study-3-one-log-two-windows.html; docs/assets/tui-session.png; calls.ts |
| Where the work runs | docs/how-it-works/index.md#where-the-work-runs |
| The same harness runs on your laptop as the daemon and on the cluster as a worker. | same |
| Diagram 2's words | docs/diagrams/media/02-where-the-work-runs.svg |
| The plane and the pods | docs/how-it-works/index.md#the-plane-and-the-pods |
| The plane is the server a team runs on its own Kubernetes cluster. People sign in there, administrators keep the profiles there, and it is what sends each session to a pod. | docs/how-it-works/index.md#the-plane-and-the-pods ("The plane assigns a pod"); docs/admin/installing.md; docs/admin/profiles-and-policy.md |
| A laptop needs none of it, since the daemon on it is the whole harness. | docs/how-it-works/index.md#the-plane-and-the-pods ("A laptop's daemon starts a session on its own, without the plane"); the "You work alone on one machine" row below |
| The plane handles routing and permissions | docs/how-it-works/index.md#the-plane-and-the-pods |
| and never reads a session. One exception: while its owner offers a laptop session for steering, what it says passes through the plane unsealed, and the plane keeps none of it. | docs/admin/security.md#what-it-never-does ("The plane never reads a session … One exception"), #9-what-is-logged-and-how-a-session-is-erased-or-kept-private ("A private session"); docs/developer/architecture-remote.md ("A laptop's session offered for steering") |
| Diagram 3's words | docs/diagrams/media/03-the-plane-and-the-pods.svg (its FIVE IMAGES row left out), except the two below |
| 3 · The session, directly. The plane never reads it. | docs/admin/security.md#what-it-never-does ("The plane never reads a session"), in place of the diagram's "never sees it" |
| Offered for steering, what it says passes through the plane unsealed, and the plane keeps none of it. (the daemon's box) | docs/admin/security.md#9-what-is-logged-and-how-a-session-is-erased-or-kept-private ("A private session") |
| A profile is the configuration | docs/diagrams/media/14-a-profile-is-the-config.svg (title) |
| Usually each laptop decides its own model, tools and approvals. On a team's plane an administrator decides them once, in a profile and the bundle it follows, and each session is pinned to the bundle version it started on, so an audit can say months later which agents and tools applied to a turn. | docs/how-it-works/sessions-and-profiles.md (the bundle paragraph: pinned, the audit months later; the laptop-layers paragraph: each machine decides its own model, approvals and tools) |
| Diagram 4's words, example names and values | docs/diagrams/media/14-a-profile-is-the-config.svg (simplified) |
| How it works: sessions and profiles / where the work runs / the plane and the pods / policy, profile, bundle (links) | **new label**, after the target headings |
| Diagram descriptions (aria-label) | **new label**, each restating its diagram |

## When you do not need it

| On the page | Source |
| --- | --- |
| // When you do not need it; When you do not need it | origin/main:docs/why-troupe.md#when-you-do-not-need-it |
| You work alone on one machine. The daemon and a client are the whole product for you, and a plane adds nothing you would use. Install them and skip the rest. | same |
| Nothing you do needs to outlive the terminal, and the agent CLI you use does what you want. Troupe's differences are about where work lives and who can see it; if neither matters to you, switching buys little. | same |
| You want a hosted service. There is nothing to sign up for, and a plane is yours to run. | same |
| You want a sandbox on your laptop. On your machine a command runs as you once you allow it, outside any sandbox unless the session has a mount besides its workspace and bubblewrap is installed. On a pod every command runs in bubblewrap, behind the profile's network policy. | heading from origin/main:docs/why-troupe.md#when-you-do-not-need-it; text from docs/admin/security.md#1-where-it-runs, the current statement |
| You need a stable 1.0. Releases are betas, and the binaries are not code-signed (#656), though every release's manifest is signed with the release key and checked before anything installs. | origin/main:docs/why-troupe.md#when-you-do-not-need-it |
| Should we, and when not (link) | **new label** for docs/evaluate/should-we.md |

## Install and the end

| On the page | Source |
| --- | --- |
| // Install; Install | docs/quick-start.md#1-install |
| `--gui` (`-Gui`) adds the desktop app. | docs/quick-start.md#1-install |
| The programs carry no Apple or Microsoft signature yet. | same |
| From the latest release; Windows x64-setup.exe or .msi · macOS universal .dmg · Linux .AppImage, .deb or .rpm | origin/main:docs/README.md#troupe |
| Past the operating system's warning (link) | **new label** for docs/quick-start.md#1-install |
| Then, in a new terminal, `troupe config` sets up a model and `troupe` in a project directory opens a session. | origin/main:docs/README.md#troupe |
| Where next (hidden heading) | **new label** |
| A session on a pod keeps going with no client attached, sleeps when idle and wakes when opened. | origin/main:docs/why-troupe.md#what-the-plane-buys |
| the ghost light stays on | docs/design/lines.json |
| Evaluate it · Docs | **new label** (the brief's two doors) |
| Figtree, DM Mono and VT323, under the SIL Open Font License: | **new label**; homepage/fonts/*-OFL.txt, docs/assets/fonts |
