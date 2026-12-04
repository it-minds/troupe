---
number: 1173
title: The GUI's suites run once more under load in the light check, and the nightly's GUI flake hunt runs them under load
date: 2026-12-04
status: accepted
issue: 1041
paths:
  - clients/gui/scripts/test-load.ts
  - .github/workflows/dev-check.yml
  - .github/workflows/ci.yml
gist: "pnpm test:load: console, desktop and editor vitest suites at once, a worker per core each, files and tests shuffled from a printed seed, the client's suite beside them; dev-check's GUI job runs one pass after pnpm test; the nightly's 5 GUI hunt runs are test:load passes; narrows 915 (TROUPE_TEST_SHUFFLE gone) and 1147 (one load pass is not the soak)"
---

Issue #1041. A GUI test that waits on a proxy, a thing true both before and after what it
means to wait for, passed `pnpm test` in its own pull request, on a quiet runner and in the
files' order, and failed one run in ten under the release's six runs of the suites. Chunk 67
fixed three such races only after they had reached a release run.

- **`pnpm test:load [passes] [--seed <n>]`** in `clients/gui` runs the console's, the desktop
  app's and the editor's vitest suites at once, each with as many workers as the machine has
  cores and its files and tests shuffled from one seed, and the protocol client's suite
  beside them on Node's runner, which has no shuffle. Three passes by default; it stops at
  the first that fails, and every pass prints its seed and a failed one the command that
  runs that order again.
- **The light check meets load.** dev-check's GUI job runs `pnpm test:load 1` after
  `pnpm test`. A pass on a hosted runner takes about as long as `pnpm test`, so the job
  stays inside its fifteen minutes. This narrows 1147's "no soak": one pass is not a soak,
  and the GUI's suites are the ones a release soaks six times.
- **The nightly hunts under load.** The flake hunt's five more GUI runs are
  `pnpm test:load 1` passes, each with its own seed, in place of `pnpm test` with
  `TROUPE_TEST_SHUFFLE=1` (915, point 6), which the vitest configurations no longer read.
  The plain `pnpm test` run before them stays as it was.

Not chosen: shuffling `pnpm test` itself, which would make an ordinary run's failure one
nobody can rerun in the same order; and a second plain run in dev-check, which meets
neither load nor another order.

Undone, a race in a GUI test is found by a release run again, after the chunk that made it
was merged.
