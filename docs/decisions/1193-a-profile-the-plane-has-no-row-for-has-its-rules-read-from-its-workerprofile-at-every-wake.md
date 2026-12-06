---
number: 1193
title: A profile the plane has no row for, applied to the cluster directly, has its rules and the rest of what a session takes from its spec read from its WorkerProfile at every wake, and no row is made of it
date: 2026-12-06
status: accepted
issue: 1438
paths:
  - apps/troupe_plane/lib/troupe/plane/harness.ex
  - apps/troupe_plane/lib/troupe/plane/provision.ex
  - apps/troupe_plane/lib/troupe/plane/fleet/extends.ex
gist: "No row for a session's profile: the activation reads the WorkerProfile live (Provision.unrecorded/1) and sends its permission_rules, sensitive_rules, agent rule, personal_tools, refuse_stale_writes and repository_overrides_bundle as a row's; the pin stays the session's version; a row always wins; no row is written, so the plane never scales or rewrites it; a cluster that will not answer is logged and the session starts without the rules"
---

A `WorkerProfile` applied with `kubectl` (as `scripts/remote-up` makes its profile) runs pods
and takes sessions, and the plane has no row for it. The activation read rules only from a
row, so a `permissions.deny` on such a resource did nothing, against what
[profile-options](../admin/profile-options.md) promises.

- **Read at every activation.** Where a session's profile has no row, the plane reads its
  resource (`Provision.unrecorded/1`) and sends what a row's activation sends from its spec:
  `permission_rules`, `sensitive_rules`, the agent rule, `personal_tools`,
  `refuse_stale_writes`, `repository_overrides_bundle`. A change made with `kubectl` holds
  from a session's next wake, as a console edit does. The pin is the session's version
  alone, as it always was without a row: a channel and its raises are a row's.
- **A row always wins.** A profile made through the console, the admin API or a gitops pass
  is never read from its resource here, whatever a resource of the same name says.
- **extends.** A resource that names a parent is walked through the parent's row
  (`Extends.rules/1` takes the profile it is given for its own row), so 913's per-profile
  scopes hold for it too.
- **A cluster that will not answer** is logged, naming the profile and the session, and the
  session starts without the profile's rules rather than not at all. No cluster, or no
  resource of the name, is no rules, as before.

Not chosen: writing a row from the resource. In direct mode a row makes the plane the
profile's writer: the scaler would set its replicas from demand and rewrite the whole
resource from a size class (remote-up's two sessions a pod is `heavy`, whose requests a
kind node does not hold), which nobody who applied it asked for. Refusing the resource in the
operator: whoever writes YAML expects it to work. Documenting that rules reach sessions only
through the plane: the promise is the better behaviour.

Undone, a deny on a profile applied with `kubectl` again silently refuses nothing.
