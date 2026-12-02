---
number: 1142
title: "A gitops plane may leave the triggers to the plane (`gitops_triggers: plane`): a pass makes no row of a `Trigger` resource, every trigger write works as on a direct plane, the resources are listed to copy, and the rows a pass followed become copies of their resources at the switch"
date: 2026-12-02
status: accepted
issue: 1316
paths:
  - apps/troupe_plane/lib/troupe/plane/gitops.ex
  - apps/troupe_plane/lib/troupe/plane/gitops/triggers.ex
  - apps/troupe_plane/lib/troupe/plane/admin.ex
  - apps/troupe_plane/lib/troupe/plane/triggers/own.ex
  - apps/troupe_plane/lib/troupe/plane/proposals.ex
  - charts/troupe/templates/plane-rbac.yaml
  - apps/troupe_core/lib/troupe/session/proposals.ex
  - apps/troupe_core/lib/troupe/instructions/harness.ex
gist: "gitops_triggers repository (default) | plane, deployment only; plane = no Trigger pass, writes/yes/own put as direct, repository listing + copy, Role get/list; followed rows released as copies once, audited; provisioning.mode {mode, triggers}; handed-back yes is not on"
---

Issue #1316. Extends Decisions 737 and 971 and narrows 1111's and 1131's gitops refusal to
a plane whose repository holds the triggers.

**The setting.** `TROUPE_GITOPS_TRIGGERS` / `plane.gitops.triggers`, `repository` (the
default, 737 as it was) or `plane`, read only in gitops mode and not editable in the
console, as `provisioning_mode` is not: who owns a trigger is how the plane was deployed.
`Gitops.triggers/0` answers it, `:plane` on a direct plane, and every check that was "gitops
mode" for a trigger is now "a repository holds the triggers" (`Gitops.triggers_held?/0`):
`admin.trigger.put`/`.delete`, `admin.triggers.repository`, `admin.trigger.copy`, the
gitops part of `admin.triggers.list`, a proposal's mode and yes, and `trigger.own.*`.

**With `plane`** a pass reads bundles, profiles, policy and the GitHub App, and no
`Trigger` (`Gitops.sources/0` leaves the kind out), so nothing follows, nothing is reported
`missing`, and a removed resource removes nothing. The resources are listed and copied as on
a direct plane (971). The chart's gitops Role keeps `get` and `list` on `triggers`, no
`watch`, as direct mode's.

**The switch.** Before each pass on such a plane, `Gitops.Triggers.release/0` turns every row
with a `resource_generation` into a copy: `copied_from` the resource's name,
`copied_generation` that generation, `resource_generation` cleared, audited once as
`trigger.copy` by `system:gitops` with `via: gitops_triggers`. The row keeps its id, key,
runs and revisions; drift then shows as a copy's does, and a pass's old trigger reports go.
Switching back adopts each row by name, as a switch from direct does (971).

**Said.** `admin.provisioning.mode` answers `{mode, triggers}` instead of the bare mode;
the console's `modeOf` already read either shape, and its Triggers page locks on `triggers`.
Where a yes is handed back as YAML, the session's rerun list marks it `on: false` with the
path, the root's next turn is told it is not on until committed and applied and not to say
it is scheduled, and the clients' lines say so.

## Not chosen

- Splitting bundles or the GitHub App the same way: out of scope (#1198 splits bundles).
- Leaving followed rows as they were at the switch: they would be deleted by nothing and
  report nothing, a third kind of row no listing explains.
- A console switch: a console that took the triggers back would make rows the repository's
  applier never sees, which is why the mode itself is deployment only.

## If undone

A gitops plane hands every member's yes back as a file nobody commits, and the member thinks
a rerun is on that never fires.
