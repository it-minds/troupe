# A tour for contributors

For someone with the repository open who wants to change something: where things live,
running the suite, adding a tool, and how the event log works. Each part stops where a
page of this track takes over; operators have [their own track](../admin/README.md).

## 1. Where things live

One Elixir umbrella under `apps/`, the terminal and desktop clients under `clients/` (and
`clients/vscode`, which opens the terminal client in VS Code), a Helm chart under
`charts/troupe`, and the documentation. The clients and the plane reach a session only
through the protocol, and the build fails on any other call
([ARCHITECTURE.md §3](../../ARCHITECTURE.md#3-boundaries)), so the place a change goes is
usually the only place it can go.

| To change | Look in |
|---|---|
| what an agent does in a turn | `apps/troupe_core/lib/troupe/agent/` — `server.ex` is the state machine, `node.ex` its supervisor |
| a tool | `apps/troupe_core/lib/troupe/tools/`, and the list in `tools.ex` (§3 below) |
| a built-in agent | `apps/troupe_core/priv/agents/*.md` |
| the log and replay | `apps/troupe_core/lib/troupe/session/log.ex`, `lib/troupe/log/` (§4 below) |
| a model provider | `apps/troupe_core/lib/troupe/llm/` |
| a command or an event on the wire | `apps/troupe_protocol` (the schema), `apps/troupe_gateway/lib/troupe/gateway/dispatch.ex` (the handlers), and [PROTOCOL.md](../../PROTOCOL.md) |
| the daemon's command line | `apps/troupe_daemon` |
| a worker pod | `apps/troupe_worker` |
| the plane, the console, an admin method | `apps/troupe_plane`: `admin.ex`, `admin/api.ex`, `web/live/` |
| what the operator makes of a profile | `apps/troupe_operator` |
| the terminal client | `clients/tui/lib/troupe/ui/tui/` for the screen, `lib/troupe/remote/` for a plane |
| the graphical client | `clients/gui/apps/desktop/src/views/`, over `clients/gui/packages/client/src/` |
| the chart | `charts/troupe`, its CRDs in `charts/troupe/crds/` |

[The tree](#the-tree) below has the whole repository, and
[ARCHITECTURE.md](../../ARCHITECTURE.md) the apps and where each kind of state is kept;
[architecture.md](architecture.md) and [architecture-remote.md](architecture-remote.md) have their supervision trees.

## 2. Running the suite

The toolchain and its pins are in [tech-stack.md](tech-stack.md#toolchain). On Windows,
`scripts/setup-windows-toolchain.ps1` installs it. Then, from the root:

```sh
scripts/dev-up                # PostgreSQL, OpenBao and MinIO in Docker, for the suites that need them
mix deps.get
mix check                     # the gate
mix test apps/troupe_core/test/troupe/tools/read_tools_test.exs    # one file

(cd clients/tui && mix deps.get && mix check)    # the TUI
(cd clients/gui && pnpm install && pnpm build && pnpm test)    # the GUI
```

`mix check` is [the gate](conventions.md#1-the-gate) a pull request is held to. A suite without the services it needs
says so in a `SKIPPED:` block naming the command that brings them up, rather than passing
quietly ([testing.md §2](testing.md#2-what-each-suite-needs)). No suite needs a model: the
`fake` provider replays a script of steps, one per model call, and records every request,
which is how the harness is tested end to end. [local-setup.md](local-setup.md) has the
rest, including a whole plane on kind.

## 3. Adding a tool

A tool is a module implementing `Troupe.Tool`, in `apps/troupe_core/lib/troupe/tools/`.
`glob.ex` is a short one to copy the shape from.

1. **The five callbacks.** `name/0` is what the model calls. `description/0` is what the
   model reads to choose it, so say when to use it instead of `shell`. `schema/0` is the
   JSON Schema of its arguments. `default_permission/0` is `:auto` for a tool that only
   reads and `:ask` for one that writes or runs anything; an agent definition's
   `permissions:` overrides it. `run/2` gets the arguments and a `%Troupe.Tool.Ctx{}`,
   which is everything a tool may know, and returns `{:ok, content}` or
   `{:error, reason}`.
2. **What the harness already does.** The gate in `Troupe.Tools` checks the allowlist and
   the permission, and asks a person, before `run/2` is called, so a tool never checks
   either. The runner turns a raise, an exit or a timeout into an error result the model
   can read, so a tool does not rescue. An `{:error, reason}` becomes prose through
   `Troupe.Tool.Result.describe/1`: give a new reason a clause there that says what the
   model should do instead.
3. **What a tool must do itself.** Resolve every path with `Troupe.Workspace.resolve/3`,
   so a write never leaves the workspace. Bound the result where it is made — the head
   and tail of output, a window of a file — with a marker naming the exact call that
   returns the rest ([architecture.md §1.3](architecture.md#13-tools)). Start any OS
   process with `Troupe.Reaper.open/3`, so it dies with the VM.
4. **Register it** at the end of `@builtins` in `apps/troupe_core/lib/troupe/tools.ex`.
   The order is the order the model sees, and a fixed order is what keeps the provider's
   prompt cache.
5. **Agents.** A definition with a `tools:` list (`explore`, `plan`, `reviewer`) gets the
   tool only if it names it; one without a list gets every tool its `permissions:` do not
   deny.
6. **Test it** in `apps/troupe_core/test/troupe/tools/`, calling `run/2` with a `Ctx` over
   a temporary workspace, as `read_tools_test.exs` does. When it matters what the agent
   does with the result, drive a session with the `fake` provider.

Nothing on the wire changes: a call arrives at every client as `tool_call_started`,
`tool_call_completed` and `tool_results`, whatever the tool. A judgment call a reader
could have made differently is a file of its own in `docs/decisions/`.

## 4. How the event log works

**The log is the session.** Each session has one `Troupe.Session.Log` process, which owns
one file, `events.jsonl` under the state directory, and is the only thing that writes
durable events. What an agent does, it logs first and acts on second; what a client sees,
it sees because the log published it.

```mermaid
sequenceDiagram
  participant C as Client
  participant G as Gateway
  participant A as Agent.Server
  participant L as Session.Log
  participant F as events.jsonl
  C->>G: input.send {command_id}
  Note over G: the command_id is claimed first,<br/>so a retry gets the same answer
  G->>A: the input
  G-->>C: accepted
  A->>L: append input_accepted
  L->>F: write one line, fsync
  L-->>A: seq
  L-)C: the event, on every subscription
  A->>L: append llm_request
  Note over A: the model streams back:<br/>llm_delta ephemerals, never logged
  A->>L: append llm_response, tool_call_started, …
  L-)C: each event, as written
```

- **Append is a synchronous call, and the file is fsynced before it returns**, so an
  agent never acts on something that was not persisted. One process per session is what
  makes `seq` gapless and the order of the file the order of the session.
- **Each event carries `prev_hash`**, so anyone can check a log from its bytes alone:
  `Troupe.Protocol.Event.verify/1` in Elixir, and the Python conformance client in a few
  lines of the standard library. Ephemerals (`llm_delta`, `presence`, `agent_state`, …)
  are never written.
- **Replay.** A crashed agent folds its own events back into its state; a dormant session
  has no processes at all, and the next activating command starts its tree and the fold
  brings it back ([architecture.md §1.2](architecture.md#12-the-agent)).
- **Old logs.** `Troupe.Log.Upcast` brings an old event up a step at a time, and
  `fold_test.exs` replays every recorded version in `test/fixtures/logs/` against the hash
  of its fold, so a fold that quietly changed meaning fails CI. A moving hash is a bug to
  find, never a fixture to re-record ([architecture.md §5](architecture.md#5-reading-old-logs)).

Adding an event is a recipe in [conventions.md §6](conventions.md#6-recipes); the events,
the hash chain and what a client may rely on are in [architecture.md §2](architecture.md#2-the-wire)
and [PROTOCOL.md](../../PROTOCOL.md).

## The tree

```
.
├── AGENTS.md                notes for coding agents; points at fixing-issues.md
├── ARCHITECTURE.md          the map of the design: the apps, their boundaries, the transports, where state lives
├── PROTOCOL.md              the normative wire document for client authors
├── README.md                the front door
├── VERSION                  the one version of everything released (Decision 668)
├── mkdocs.yml               the documentation site: docs/ and the documents its nav names (Decision 739)
├── .github/                 the workflows (ci.md) and Dependabot
├── apps/                    the umbrella: eight Mix projects (ARCHITECTURE.md §2)
├── charts/troupe/           the Helm chart (platform and GUI), its CRDs, values.small/example
├── clients/tui/             the terminal client: its own Mix project, the harness by path
├── clients/gui/             the graphical client: a pnpm workspace (client, bench, desktop)
├── clients/vscode/          the VS Code extension that opens the TUI in a VS Code terminal: a pnpm project
├── config/                  config.exs (compile time) and runtime.exs (prod only)
├── dev/                     docker-compose.yml, kind/ (dependencies, values), toolbox/, known-local-failures
├── docker/Dockerfile        the four server releases (the fifth image, the GUI, builds from clients/gui)
├── docs/                    the user, admin and developer tracks, decisions/ (a file per decision), design/; overrides/ is the site's theme and hooks
├── fixtures/sample_repo/    a small Mix project the core's workspace tests read
├── install.sh, install.ps1  install troupe and troupe-daemon from a release
├── mix.exs, mix.lock        the umbrella: the check alias, four releases, credo
├── protocol/schema/v1/      GENERATED JSON Schema (commands/, events/, index.json)
├── scripts/                 dev-up, toolbox, remote-up, build-images, release, pitr-drill, version.exs, locks-agree.exs, doc-links.exs, doc-size.exs, check-neutral.exs, decision-citations.exs, console-rig.exs, …
└── test/fixtures/logs/      recorded log fixtures, one directory per released version
```

Gitignored and local: `.local/` (a person's own kubeconfigs and values, never committed),
`/.worktrees/`, `apps/troupe_core/priv/reaper/`, and `site/`, what `mkdocs build` writes.

The root holds what somebody arriving at the repository needs, and what a tool reads from
there; everything else is under a directory (Decision 739). Documents that code, CI or
GitHub read where they are stay where they are, and the site shows them from there: the
nav of `mkdocs.yml` names them by their path from the root, and
`docs/overrides/hooks.py` puts them on the site and points their links at it.

Each app has `lib/`, `test/troupe/**/*_test.exs`, `test/support/` (compiled only in test)
and `priv/` where it ships data, and shares the root's `_build`, `deps`, `mix.lock` and
`config/`. Notable locations:

| Where | What |
|---|---|
| `apps/troupe_core/priv/agents/*.md` | the built-in agent definitions |
| `apps/troupe_core/native/reaper/reaper.zig` | the process-tree reaper, one source for every target |
| `apps/troupe_core/lib/mix/tasks/` | `compile.reaper`, `troupe.boundaries`, `troupe.fixtures.record`, `troupe.bench`, `troupe.prefix`, `troupe.config.schema` |
| `apps/troupe_protocol/lib/mix/tasks/` | `troupe.schema.gen`, `troupe.schema.diff`, `troupe.egress`, `troupe.release.check`, `troupe.decisions`, `compile.troupe_version` |
| `apps/troupe_plane/lib/mix/tasks/` | `troupe.theme`, `troupe.index.rebuild`, `troupe.ledger.reconcile` |
| `apps/troupe_plane/priv/repo/migrations/` | the database |
| `apps/troupe_plane/priv/static/` | the front page's assets, mostly generated |
| `apps/troupe_plane/lib/troupe/plane/admin/api.ex` | the admin method table; the plane has no administrative pages of its own, and `web/admin_moved.ex` sends `/admin` to the console (`clients/gui/apps/console/`) |
| `apps/troupe_plane/lib/troupe/plane/breakglass.ex` | the break-glass door behind `POST /auth/breakglass` |
| `apps/troupe_operator/lib/mix/tasks/troupe.e2e.ex` | the cluster suite |
| `apps/troupe_gateway/test/conformance/` | the Python conformance client, a test fixture |
| `apps/troupe_daemon/` | its own `config/runtime.exs` and README |
| `charts/troupe/crds/` | `WorkerProfile`, `TeamVolume`, `TroupePolicy`, `Trigger`, hand-written; the admission policy is a template |
| `clients/gui/docs/design/themes/*.tokens.json` | the four themes: the GUI's and the TUI's, and the front page's (Signal), one copy |

Generated files and what writes them: [build.md §3](build.md#3-generated-committed-files).

**What the image build sees.** `docker/Dockerfile` copies `mix.exs`, `mix.lock`, each `apps/*/mix.exs`, `config/` and
`apps/`. `.dockerignore` removes `clients/`, `_build`, `deps`, `priv/reaper`, every
`test/`, `fixtures`, `docs`, `charts`, `dev`, `scripts` and `*.md`, which is why
`theme.css` is generated into the plane's `priv/` rather than read from `docs/`.

## Where next

[conventions.md](conventions.md) for the gate, commit style and the other recipes (a
command, an admin method, a setting, a GUI view); [fixing-issues.md](fixing-issues.md)
for how issues are worked through; and [architecture.md](architecture.md) for why it is all this way.
