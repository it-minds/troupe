# Notes for coding agents

This file is read by agent harnesses that follow the `AGENTS.md` convention. What a
person needs is in [README.md](README.md) and [docs/developer/](docs/developer/README.md);
this adds only what an agent working in the repository must not miss.

- **Fixing GitHub issues.** Follow [docs/developer/fixing-issues.md](docs/developer/fixing-issues.md):
  one issue at a time, each reproduced, fixed, installed with `scripts/install-local.ps1`,
  checked with `scripts/verify-local.ps1`, and put up as a pull request into the run's
  `development-<date>` branch, never straight into `main`. It has a coordinator role
  (triage, the queue, the chunk) and a fixer role (one issue).
- **A defect found in passing** is a GitHub issue: where, what and how bad, worded neutrally,
  with its component label (`plane`, `harness`, `tui`, `gui`, `documentation`) and `bug` when
  it is wrong behaviour. Before touching code, search the open issues for its path.
- **Decisions.** Before changing a file, run `mix troupe.decisions --for <path>` at the
  repository root: it lists the decisions that govern the path, number and one-line gist,
  superseded ones marked. Read the ones that bear on the change in
  [docs/decisions/](docs/decisions/README.md) and do not undo one without saying so. A
  decision you make is a new file there, one per decision
  (`docs/decisions/<four-digit number>-<slug>.md`, the TUI's under `tui/`), never an entry
  appended to a shared file; `mix troupe.decisions --check` checks its front matter.
- **Code cites no decision number.** A comment states the invariant in its own words;
  the decision names the code in its `paths`. CI fails a change that adds `Decision N`
  to a code file (`elixir scripts/decision-citations.exs --base origin/<your base>`);
  the citations already there go when you touch their part of the file
  ([conventions.md](docs/developer/conventions.md) section 4).
- **No attribution** in commits or pull requests: no `Co-Authored-By:` trailer, no
  "Generated with ..." line. **Sign off** every commit (`git commit -s`), the person's who
  submits the work. Both rules, and why, are in
  [conventions.md](docs/developer/conventions.md#4-comments-decisions-and-messages).
- **PowerShell scripts are ASCII only**; Windows PowerShell 5.1 misreads UTF-8 without a BOM.
- The gate is `mix check` ([conventions.md](docs/developer/conventions.md#1-the-gate)); the CI job
  on a machine is `scripts/ci`.
