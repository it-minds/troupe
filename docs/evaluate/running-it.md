# What it asks of us to run

A laptop needs only the install ([quick start](../quick-start.md)). A plane is a real
deployment.

## What a plane needs

A Kubernetes cluster with a CNI that enforces network policy, an ingress controller, and
nodes where bubblewrap can start, since every command on a pod runs in it. Cilium is
optional; without it, egress is not held to hostnames. Beside the cluster you bring
PostgreSQL, an S3-compatible bucket with versioning on, OpenBao or Vault, and an OIDC
identity provider that issues a group claim. The chart installs none of these,
deliberately: each is something an organisation already has opinions about. It creates no
Secret either; you create them first.

The Kubernetes floor, the node requirements and what breaks without each are in
[installing.md §0](../admin/installing.md#0-before-the-first-command), the services in
[§1](../admin/installing.md#1-what-troupe-does-not-run-for-you), and what each must provide
in [integrations.md](../admin/integrations.md).

## What ships

A Helm chart, its CRDs, a database migration job, and the server images: plane, operator,
worker, A2A facade, and the GUI that serves the console. People install `troupe` and the
desktop app from the release page.

## What does not ship

No backup of any kind, no metrics exporter, no OpenBao snapshot, no scheduled ledger
reconcile, and no object-storage lifecycle or replication
([backup-restore.md §3](../admin/backup-restore.md#3-what-it-does-not-provide)).

## What you keep doing

- Upgrade one release at a time, applying the CRDs by hand, since Helm never upgrades them.
- Delete a drained worker pod yourself; nothing restarts it on the current revision.
- Write the OpenBao policies the plane needs. It can only check what its role holds.

## Smaller options

- **[A plane-light](../admin/plane-light.md)** runs the plane and one worker on one machine
  from one compose file, with no Kubernetes. It gives up admission and network policy, TLS
  and replicas, and keeps OpenBao's unseal key on the same disk.
- **[A worker on a machine you already have](../admin/single-machine.md)** takes sessions
  from a plane without admission policy, network policy, hostname egress or a disruption
  budget. A platform admin must allow each team onto it by name.

## Not documented yet

A minimum cluster or PostgreSQL size for production, OpenBao high availability beyond one
replica, a multi-zone story, and a supported Kubernetes matrix.
[Sizing](../admin/profiles-and-policy.md#7-sizing) says how to size from what happened.

## Reference

- [Installing](../admin/installing.md)
- [Integrations](../admin/integrations.md)
- [Backup and restore](../admin/backup-restore.md)
- [Upgrading](../admin/upgrading.md)
- [Upgrades and drains](../admin/profiles-and-policy.md#3-upgrades-and-drains)
- [OpenBao policies](../admin/openbao.md)
