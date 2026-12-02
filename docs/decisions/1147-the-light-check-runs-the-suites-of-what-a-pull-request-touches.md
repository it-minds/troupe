---
number: 1147
title: The light check runs the test suites of what a pull request touches, with the legs and the steps the gate into main uses
date: 2026-12-02
status: accepted
issue: 1043
paths:
  - .github/workflows/dev-check.yml
  - .github/workflows/umbrella-tests.yml
  - .github/workflows/ci.yml
  - scripts/test-legs
gist: dev-check tests each touched app and its dependents (scripts/test-legs, umbrella-tests.yml, shared with ci.yml), the TUI and the GUI; docs alone run no suite; no soak, native or e2e
---

A pull request into a `development-*` chunk ran no test suite, so a test one fix broke
failed first on the chunk's pull request into `main`, after later fixes were built on it.

- **The suites of what changed.** An umbrella app's suite when its files changed, and the
  suite of every app that depends on it: a change to the plane runs the plane's and the
  worker's. The dependents are in because they are what the change can have broken, and
  the legs run side by side, so they cost runner minutes and not waiting. The TUI's suite
  when `clients/tui` or the core, gateway or protocol app changed, since it builds them by
  path. The GUI's when `clients/gui` or `protocol/` changed.
- **One plan, one job, two callers.** `scripts/test-legs` turns the changed apps into legs
  (which apps, which of the native tools, the three services and the migrated database
  each needs) and `umbrella-tests.yml` runs a leg. `ci.yml` and `dev-check.yml` both call
  them, as they both call `cluster.yml`, so a suite that passes into a chunk has passed
  the steps it meets into `main`. A copy of the job in `dev-check.yml` was not chosen: the
  two would drift at the first new service.
- **Docs alone run no suite.** Nor does a change to `PROTOCOL.md`, the version, the
  generated command reference or a workflow other than `umbrella-tests.yml`, each of
  which runs everything into `main`. What every suite stands on does run all eight:
  `config/`, the Mix files, `protocol/`, the root fixtures, `scripts/dev-up`, the plan
  and the job themselves.
- **What stays out.** The soak, the native builds, macOS, the bench, the chart's lint, the
  Python client, the GUI against a plane, the plane-light, the desktop crate's `cargo
  test` and the VS Code extension's tests in a real editor. Each is slow, or needs more
  than Postgres, MinIO and OpenBao, or is a finding of #1043 with its own slice. The
  chunk's pull request into `main` still runs them once.
- **Beside the compile, not after it.** A leg compiles the umbrella for itself, from the
  cache; waiting for the compile job would add its minutes to every check. The cluster
  suite still waits, because a cluster is what is dear.
- **`dev-ok` needs the legs.** A failed leg fails the gate a branch protection names; a
  leg skipped because its part did not change counts as passed.

Undone, a regression is again found by the chunk's pull request, where nobody can say
which of the chunk's fixes made it.
