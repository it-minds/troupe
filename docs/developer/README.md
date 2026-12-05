# Developer track

For whoever changes Troupe itself. Start with [CONTRIBUTING.md](../../CONTRIBUTING.md) and
[the tour](tour.md), then [ARCHITECTURE.md](../../ARCHITECTURE.md); the rest is here to be
looked things up in. What Troupe is and why it is shaped this way is on
[How it works](../how-it-works/index.md).

| File | What it covers |
|---|---|
| [tour.md](tour.md) | Where things live, the tree, running the suite, adding a tool, how the event log works |
| [architecture.md](architecture.md) | The harness and its clients: a session, the agent, tools, the failure matrix, the wire, lifecycle, the core's and the daemon's trees, the TUI and GUI internals |
| [architecture-remote.md](architecture-remote.md) | The plane, the pods, the operator and the admin surface; bundles, triggers, cost, entitlements, what belongs to a person; their trees |
| [tech-stack.md](tech-stack.md) | The toolchain pins, every runtime, library and binary, and why |
| [local-setup.md](local-setup.md) | Prerequisites, the toolbox, development services, a plane on kind, development variables |
| [testing.md](testing.md) | Running the suites, what each needs, fixtures, the checks that are tests in all but name |
| [bench.md](bench.md) | `troupe bench`: what a turn costs and does, held to budgets; reading the report, moving a budget, the report's schema; the live bench against a real model, its cap and its history |
| [build.md](build.md) | The images, the native builds, the reaper, generated files, `VERSION`, and how a build reaches a cluster |
| [ci.md](ci.md) | CI, pre-releases, releases, the nightly, and the documentation site |
| [conventions.md](conventions.md) | The gate, seams (no public plugin boundary, Decision 1150), the formatter's blind spot, commit style and sign-off, naming, recipes |

The design: [ARCHITECTURE.md](../../ARCHITECTURE.md) (the map: the apps, the boundaries, the
transports, where state lives) and [PROTOCOL.md](../../PROTOCOL.md). The clients:
[clients/tui](../../clients/tui/README.md), [clients/gui](../../clients/gui/README.md),
[clients/vscode](../../clients/vscode/README.md) and the daemon's
[README](../../apps/troupe_daemon/README.md).

## The decisions

Every judgment call that still holds is a file in the
[decision log](../decisions/README.md), one per decision, by number; the terminal client's
and the daemon's logs are linked from there. `mix troupe.decisions --for <path>` lists the
decisions that govern a path ([conventions.md §4](conventions.md#4-comments-decisions-and-messages)).

## In the repository, not on the site

These stay in the repository as files, for the people who need them.

- Working through GitHub issues in chunks, a process for coding agents:
  [fixing-issues.md](https://github.com/it-minds/troupe/blob/main/docs/developer/fixing-issues.md).
- OS code signing: [buying and setting it up](https://github.com/it-minds/troupe/blob/main/docs/developer/code-signing.md)
  and [the release operator's signing-day runbook](https://github.com/it-minds/troupe/blob/main/docs/developer/signing-day.md).
- The spike on a co-edited document through `y_ex`:
  [1353](https://github.com/it-minds/troupe/blob/main/docs/developer/spikes/1353-co-edited-document-through-y-ex.md).
- The Stage 1 gate, the issue template a release's walk is recorded in:
  [stage-1-gate.yml](https://github.com/it-minds/troupe/blob/main/.github/ISSUE_TEMPLATE/stage-1-gate.yml).
- The design of what the clients render:
  [frames.md](https://github.com/it-minds/troupe/blob/main/docs/design/frames.md),
  [DESIGN.md](https://github.com/it-minds/troupe/blob/main/clients/gui/docs/design/DESIGN.md) and
  [THEMES.md](https://github.com/it-minds/troupe/blob/main/clients/gui/docs/design/themes/THEMES.md).
- The graphical client's [throughput bench](https://github.com/it-minds/troupe/blob/main/clients/gui/docs/bench.md)
  and [end-to-end tests](https://github.com/it-minds/troupe/blob/main/clients/gui/docs/e2e.md).
- [The code of conduct](https://github.com/it-minds/troupe/blob/main/CODE_OF_CONDUCT.md) and
  [the security policy](https://github.com/it-minds/troupe/blob/main/SECURITY.md).
