# Known limits

## Releases

- **A beta.** Anything outside the protocol can change between releases.
- **Unsigned apps.** The desktop app and binaries carry no OS signature. Pre-releases and
  container images are not signed by the release key.
- **No test rolls a release back.** The tested way back is a restore.
- **A skipped release is tested nowhere.** Upgrades are tested one at a time.

## Isolation

- **The inherited environment.** A `shell` command on a pod sees the worker's variables,
  the model key among them (#625).
- **Laptop commands run as the person**, unsandboxed but for one case.
- **Laptop limits are a guardrail.** The person can delete the plane's signed copy, and a
  build of their own is bound by none.
- **Without Cilium**, egress is not held to hostnames.
- **The shared OpenBao worker role.** By default every profile's pods can read every
  granted team's session keys.
- **A plane-light** keeps OpenBao's unseal key on its own disk and serves plain HTTP.
- **The audit chain is not keyed**: it proves nothing against whoever can rewrite the
  table.
- **Pushed content is not scanned for secrets**; only paths are.

## Money

- **Unpriced models count as free.** No money budget applies to their calls.
- **The ledger reconcile cannot run.** Nothing configures the gateway it reads.
- **A laptop has no money budget**, only per-agent limits.

## Data

- **Retention is set but not acted on.** Nothing erases a session when a team's retention
  period passes (#635).
- **Team volumes are not yet in sessions**, only on pods.

## Not documented yet

- Whether a money ceiling stops a turn already running.
- Whether subagent, compaction and librarian calls on a plane are metered.
- How to refuse a model priced nowhere.
- A hard money cap on laptops.
- The desktop app's approval screens.
- How long an approval waits on a pod.
- Leaving Troupe, or exporting sessions.
- A model-provider outage, and any failover.
- Production sizing, OpenBao high availability, recovery targets, multi-zone, and a
  supported Kubernetes matrix.
- Who maintains Troupe, what support exists, when 1.0 comes.
- Whether the VS Code extension is alpha or beta.
- Client operating systems and architectures.
- What a running turn sees when the plane restarts.

## Reference

- [Security](../admin/security.md)
- [Upgrading](../admin/upgrading.md#6-going-back)
- [Budgets](../admin/budgets.md#unpriced-calls)
- [A plane-light](../admin/plane-light.md#1-what-a-plane-light-does-not-give-you)
- [The GitHub App](../admin/github.md#7-how-far-a-run-may-go)
- [Team volumes](../admin/profiles-and-policy.md#5-teamvolume)
