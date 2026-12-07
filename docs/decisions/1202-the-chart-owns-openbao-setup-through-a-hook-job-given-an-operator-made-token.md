---
number: 1202
title: The chart owns OpenBao setup through a hook Job given an operator-made token, which widens roles and never narrows them
date: 2026-12-07
status: accepted
issue: 1483
paths:
  - apps/troupe_protocol/lib/troupe/kms/setup.ex
  - apps/troupe_protocol/lib/troupe/kms/policy.ex
  - apps/troupe_protocol/lib/troupe/kms/open_bao.ex
  - apps/troupe_plane/lib/troupe/plane/release.ex
  - apps/troupe_plane/lib/troupe/plane/kms_check.ex
  - charts/troupe/templates/plane-deployment.yaml
  - charts/troupe/values.yaml
symbols:
  - Troupe.KMS.Setup
  - Troupe.KMS.Policy.setup_token/1
  - Troupe.Plane.Release.openbao_setup/0
gist: "bao.setup.tokenSecret renders troupe-plane-openbao-setup, a pre-install/pre-upgrade hook after the migration, that writes engines, the plane's transit keys, every rendered policy (worker per granted profile, mcp-identity, person with bao.people.enabled) and the roles; idempotent, a line per step, non-zero on any failure; roles widened never narrowed; never deletes, reads a key or writes under secret/; token's policy from Policy.setup_token/1, named outside troupe-*; by-hand stays"
---

Every release that added a plane grant (signing, the split grants, the GitHub App's,
trigger signatures, Web Push) was a hand step for every adopter, found at a 503 when missed.
The chart now writes what the release renders, with a credential the operator made for it.

- **A Job, `troupe-plane-openbao-setup`,** rendered only when `bao.setup.tokenSecret` names
  a Secret: a `pre-install,pre-upgrade` hook in the plane image, its own ServiceAccount,
  weight `-1`, after the migration (`-5`), since it reads the grants from the plane's
  tables; both finish before the plane starts. Kept with its log when it fails. The token
  reaches it as `TROUPE_BAO_SETUP_TOKEN` and nothing else reads it.
- **What it writes** (`Troupe.KMS.Setup`), in order, a line each `wrote`, `unchanged` or
  `failed`: the transit and KV v2 engines where missing; the plane's own transit keys where
  missing, not exportable; every policy the release renders, each profile's for the teams
  granted it, and `troupe-worker-mcp-identity`, rewritten where the text differs; the
  plane's role and one role per profile; with `bao.people.enabled`, the `jwt` method, the
  person policy, its keys and role. A failed step is said, the rest done, the Job fails.
- **A role is widened, never narrowed:** the release's policies first, then every policy
  the role already carried. **Never** a delete, a session key read, a write under the KV
  mount, a `troupe-w-*` key, or a key already there.
- **The token's policy** is `Policy.setup_token/1`, on `openbao.md` §1: exactly that, its
  own name outside `troupe-*` so it cannot rewrite itself, a day's lifetime.
- **By hand stays**, under "Without the Job", and the Overview's lines for a missing grant
  keep their `bao` lines behind one comment line saying the upgrade re-runs the Job. A hook
  Job is deleted once it succeeds, so `kubectl create job --from` has nothing to copy.

This adds an owner to Decision 934's precondition and changes nothing of it: the plane's
own role still cannot write a policy, and the plane still checks its grants look-only.

**Not chosen:** the plane writing policies at boot with its own role, which would then hold
policy-writing rights, and a plane that can grant itself anything is no plane to trust. An
operator-side script in the docs: what adopters write today. A Job that deletes stale
policies: an operator's own are indistinguishable from Troupe's old ones.

**Undone,** every adopter applies the rendered policies by hand after every release and
finds a missed grant at a 503; the person role goes unset where nobody remembered it.
