# What happens when it fails

- **A pod is lost or drained.** A pod stopped by a delete, a node drain or an eviction
  drains itself: running turns get a grace period, then its sessions are put to sleep in
  object storage ([drains](../admin/profiles-and-policy.md#3-upgrades-and-drains)). If a
  worker's volume is lost, its sessions restore from object storage, and a live one loses
  what had not been sealed yet ([a worker volume](../admin/backup-restore.md#a-worker-volume)).
- **The runtime under a session dies.** Its sessions come back dormant. One that was
  mid-turn makes no model call until someone activates it
  ([failure matrix](../developer/architecture.md#14-failure-matrix)).
- **The plane is down.** Live sessions on pods do not notice, because the plane is not in
  their data path. Nothing can be opened or created until it is back.
- **The database is lost.** Restore it from your own point-in-time backup and rebuild the
  session index from object storage. What lived only in the database after the restore
  point is lost: audit rows, runs, service principals, settings, client versions, team
  admins ([the plane's database](../admin/backup-restore.md#the-planes-database)).
- **Object storage is lost.** There is no recovery: a dormant session's sealed segments
  exist nowhere else.
- **OpenBao is down.** No session can be opened; live sessions keep their keys in memory
  ([installing §6](../admin/installing.md#6-a-worked-example-on-managed-services)).
- **OpenBao is lost.** Every sealed session is unreadable. Troupe ships no OpenBao
  snapshot; taking them is yours ([OpenBao](../admin/backup-restore.md#openbao)).
- **The identity provider cannot let you in.** People sign in at the provider, never at
  the plane. For administrators, break-glass exchanges a token kept in a Secret for a
  short-lived plane token that only administers
  ([break-glass](../admin/roles-and-permissions.md#4-break-glass)).
- **An upgrade goes wrong.** A failed migration stops the upgrade and the old plane goes on
  serving. `helm rollback` undoes neither the CRDs nor the migrations, and no test rolls a
  release back; the tested way back is a restore
  ([going back](../admin/upgrading.md#6-going-back)).
- **A node cannot run the sandbox.** The pod refuses every command and never runs one
  unconfined.
- **The model provider is down.** A failed model call ends as `llm_error`, and the root
  agent rests. No page says what an administrator sees or does, or whether there is any
  failover.

## Not documented yet

Recovery targets beyond a worker volume's, multi-zone or multi-region, and what a running
turn sees when the plane restarts.

## Reference

- [Backup and restore](../admin/backup-restore.md)
- [Upgrading](../admin/upgrading.md)
- [Monitoring](../admin/monitoring.md)
- [Installing §0](../admin/installing.md#0-before-the-first-command)
- [Roles and permissions §4](../admin/roles-and-permissions.md#4-break-glass)
