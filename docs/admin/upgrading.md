# Upgrading Troupe

From the release you run to the next one: what to do, in order, what to watch while it
rolls, how to go back, and how to restore when going back is not enough. The commands
assume the release `troupe` in `troupe-system`, with `$chart` and `$version` as in
[installing.md §2](installing.md#2-crds-then-the-chart). A release's own steps, where it
has any, are in its release notes, under *Before you upgrade a plane*; read the ones
between your release and the next before you start.

## One release at a time

Go from the release you run to the next one, and from there to the one after. The cluster
suite upgrades the release before each new one to it, on every pull request into `main` and
on every release ([../developer/ci.md](../developer/ci.md#the-upgrade-from-the-previous-release)):
the previous release's chart and images from the registry, an organisation seeded through
the API, then the steps below and nothing else, and every seeded thing asked for again. It
never upgrades across two releases, so **a skipped release is tested nowhere**: 0.23 to
0.25 directly may work, and nobody has seen it do so.

## Finding the newest release

A release is marked Latest on GitHub by the run that publishes it, and only an untested
`-pre.<run>` build is a GitHub pre-release. A pipeline that follows the newest release has
two ways to ask:

- **The latest-release endpoint**: `gh release view --repo <owner>/troupe --json tagName`,
  or `https://github.com/<owner>/troupe/releases/latest`, which redirects to the tag.
- **An image tag filter** that leaves out `-pre.` builds, with Flux's image automation:

  ```yaml
  apiVersion: image.toolkit.fluxcd.io/v1beta2
  kind: ImagePolicy
  metadata:
    name: troupe-plane
  spec:
    imageRepositoryRef:
      name: troupe-plane
    filterTags:
      pattern: '^(?P<version>[0-9]+\.[0-9]+\.[0-9]+(-(beta|rc\.[0-9]+))?)$'
      extract: '$version'
    policy:
      semver:
        range: '>=0.0.0-0'
  ```

  The range names pre-release versions on purpose: a beta such as `0.61.0-beta` is a
  SemVer pre-release, and a range without a pre-release part skips it. A release's image
  tag is its version with no `v`; the `sha-` tags and the `-pre.` builds never match the
  pattern.

Either way, read the notes of every release between yours and the newest, and go one at a
time (above): the newest is not where you go next unless it is the next.

## 1. Back up

Before anything changes, so that a migration that goes wrong has somewhere to go back to:

1. **The plane's database**: a snapshot of the managed instance, or `pg_dump -Fc` of the
   database in the `troupe-plane-database` Secret. It is the only copy of principals,
   triggers, runs, settings, the audit trail and the client version policy
   ([backup-restore.md §1](backup-restore.md#1-where-state-lives)).
2. **Object storage** needs no step of its own if versioning is on, as it must be: an
   upgrade writes no session object, and the workers go on sealing as before.
3. **OpenBao**: `bao operator raft snapshot save` where you run it yourself. An upgrade
   does not touch its keys, but a backup that is a day old is not one.

## 2. The CRDs

Helm installs `crds/` once and never upgrades them, so a field a new release adds is
invisible to the API server until you apply them:

```bash
helm show crds "$chart" --version "$version" | kubectl apply --server-side --force-conflicts -f -
```

Until they are applied, the API server does not know a profile field the release adds, such
as `spec.sensitive` ([sensitive sessions](sensitive-sessions.md)) or a server's `actingFor` in
`spec.mcpServers` ([naming the person behind an MCP call](mcp-identity.md#naming-the-person-behind-a-call)) or
`spec.refuseStaleWrites` ([profiles and policy](profiles-and-policy.md#1-what-an-administrator-sets)) or a trigger's
`spec.lifespan` ([triggers from a repository](triggers-from-a-repository.md)), and prunes it from every
resource written: a repository's manifest that sets it loses it. A CRD the API server refuses fails here, before anything
else changes, with the rule it refused. Fix nothing by hand: a refusal is a defect in the release; stay where you are and
report it.

## 3. The chart, and the migration before it

```bash
helm upgrade troupe "$chart" --version "$version" -n troupe-system \
  --values my-values.yaml --wait --timeout 10m
```

Your own values file, as you installed with, and the image tags empty unless you pull
through a registry of your own (empty is the chart's `appVersion`). `--rollback-on-failure`
(`--atomic` on Helm 3) undoes a release that does not become ready; without it, a failed
upgrade stays where it failed for you to read.

The chart's `pre-upgrade` hook runs the plane's migrations as a Job, `troupe-plane-migrate`,
before any new pod starts: a migration runs once per release, never from a plane's own
start. If it fails, the upgrade stops there, the old plane goes on serving, and the Job is
kept for its log:

```bash
kubectl -n troupe-system logs job/troupe-plane-migrate
```

With `bao.setup.tokenSecret` set, a second hook Job, `troupe-plane-openbao-setup`, runs
after the migration: it writes every OpenBao policy and role the new release needs, so a
grant a release adds is applied by the upgrade, with a line per step (`wrote`, `unchanged`,
`failed`). Its token lasts a day ([openbao.md §1](openbao.md#1-before-the-plane-starts)):
make a fresh one into the Secret before you upgrade. A failed step fails the upgrade, the
old plane goes on serving, and the Job is kept for its log
(`kubectl -n troupe-system logs job/troupe-plane-openbao-setup`). Without it, the Overview
says what a release adds and prints the lines to run (§5).

**A migration that rewrites rows.** `artifact_teams` (#1238) makes an artifact's readers a
set: each artifact that was for one team is that team in the set, and each that was for
the people of one worker profile is every team granted that profile at the time of the
upgrade, both then `private`, so nobody who read one stops reading it. A profile no team
was granted gave nobody access and its artifacts stay private; the Job's log line counts
each kind (`artifact readers made a set`). The conversions are not in the audit trail: who
reads each artifact does not change. A desktop app or terminal client from before that
publishes to a team, or moves an artifact to one, is refused with a sentence naming
`artifact.access.set` until it is upgraded; one that moves an artifact between private and
the organisation, and every read, works as before. Rolled back, the old plane reads the
converted artifacts as private, their owners' and their links' alone, until it is upgraded
again.

**A migration that builds indexes.** `plane_query_indexes` (#1275) adds indexes and
changes nothing else: on usage records by time, audit events by action, sessions by
repository and pull request, and trigger runs by issue and by those still waiting for a
session. Each is built concurrently, so the plane goes on reading and writing while the
Job runs, and only where it is missing. A plane from before it ignores the indexes, so
`helm rollback` keeps working, and its down drops them. A build that is interrupted (the
Job killed, the database restarted) leaves an index Postgres marks invalid, which the
Job's retry would take as there: find it with
`SELECT indexrelid::regclass FROM pg_index WHERE NOT indisvalid`, drop it with
`DROP INDEX CONCURRENTLY <name>`, and upgrade again.

**A migration that adds tables, a new kind and a wider grant.** `notification_channels`
(#1346) adds the webhook notification channels and each person's handle on one, and changes
nothing that was there. Their signing keys are transit keys named `troupe-channel-<id>`,
which the grant `troupe-plane-trigger-signatures` now covers beside `troupe-trigger-*`:
an OpenBao administrator writes that policy again from [openbao.md](openbao.md) before the
first channel is made, and the console's Overview says it is missing until then; no role
changes. A gitops plane reads a new kind, `NotificationChannel`, which §2 applies; until it
is applied the pass says once that the cluster does not serve it, and every other kind goes
on. Rolled back, the old plane ignores the tables and posts to no channel.

**A migration that adds two columns.** `own_notification_channels` (#1347) adds
`notification_channels.user_id`, whose channel is a person's own webhook, and
`push_subscriptions.name`, what a person calls a browser; both may be empty and nothing that
was there changes. A person's own webhook signs with a `troupe-channel-<id>` key under the
grant above; nothing more to do. Rolled back, the old plane takes a person's own webhooks for
the organisation's channels: it lists them to administrators by host, offers them to everybody,
and posts everybody's events to one its owner made on by default. Delete them first where you
roll back: `DELETE FROM notification_channels WHERE user_id IS NOT NULL`.

**A migration that adds two tables and two columns.** `fleet_history` (#1343) adds the
plane's record of how each profile's pods were used, `fleet_minutes` and
`fleet_pod_minutes`, and `workers.memory_bytes` and `workers.cpu_millicores`; nothing that
was there changes. The record starts empty at the upgrade and fills a minute at a time; a
worker from before the upgrade sends no memory or CPU until it is replaced. Rolled back,
the old plane ignores both tables and records nothing; the rows stay until the next upgrade
sweeps them.

**A migration that adds a column.** `session_activation_error` (#1459) adds
`sessions.activation_error`: what failed when a pod could not wake the session (`class`,
`message`, `attempts`, `last_at`, `next_at`), empty until it does; nothing that was there
changes. The plane then tries such a session again after a wait that doubles up to ten
minutes, and parks one whose restore was refused or would not decrypt after three tries.
A new method, `session.retry`, is what a client's Try again calls; a client from before it
never calls it. Rolled back, the old plane ignores the column and tries a failing session
on every pass again.

## 4. What to watch

1. **The rollout.** `kubectl -n troupe-system rollout status deployment/troupe-plane` and
   `deployment/troupe-operator`. A single plane replica rolls by `Recreate`: seconds without
   a plane, and live sessions on pods do not notice, since the plane is not in their data
   path.
2. **The build.** `curl -sS https://<plane host>/.well-known/troupe | jq .plane.build`: the
   version and commit must be the ones you rolled, or the rollout has not finished or a tag
   did not move. `kubectl -n troupe-system get pods -o
   custom-columns='POD:.metadata.name,IMAGE:.status.containerStatuses[0].imageID'` shows
   the digest each pod runs: a tag that already existed with `IfNotPresent` leaves the old
   image serving while Helm reports success.
3. **The workers.** A profile whose image is `release` follows the chart: the plane writes
   it again with the new image, the profile reports `UpgradePending`, and each pod is
   replaced once it holds no active session, by the plane draining it and the operator
   deleting it, one at a time ([profiles-and-policy.md §3](profiles-and-policy.md#3-upgrades-and-drains)).
   `kubectl -n troupe-system get wp` until every profile is `Ready` and none
   `UpgradePending`; its message says how far each pod has got. A profile that names its
   image keeps it until `admin.profile.put`.
4. **The overview.** `admin.overview`, or the console's Overview, and a dormant session
   opened from a client.

## 5. What the plane checks, and how to read it

Some of what a plane needs is not the chart's to give: the OpenBao policy its role holds,
the Pod Security level of the namespaces, the identity provider's groups. The plane and the
operator check these rather than fail on the first request that needs one, and say what is
missing where an administrator looks:

- **A profile's conditions** (`kubectl -n troupe-system get wp <profile> -o yaml`, or the
  console's profile page): `PolicyViolation`, `SecretMissing`, `MCPIdentityMissing`,
  `PlaneCAMissing` and `EndpointUnreachable` each name what is missing and what to do
  ([profiles-and-policy.md, status conditions](profiles-and-policy.md#status-conditions)).
- **What OpenBao grants the plane**, checked when the plane starts and on the console's
  Overview, and answered by `admin.overview` as `openbao` ([openbao.md](openbao.md)).
  Nothing in it is something the upgrade did; each is a grant the release needs that the
  installation does not yet give, and its lines are the step, run by whoever holds an
  OpenBao administrator's token, or by the setup Job at the next `helm upgrade` where
  `bao.setup.tokenSecret` is set.
- **Pod Security levels** are the chart's and the operator's to set (`podSecurity` in the
  values): the chart labels `troupe-system` where it makes the namespace, and the operator
  labels each worker namespace at every pass, one made before the upgrade included, so an
  upgrade that changes a level needs no `kubectl label`. With `podSecurity.labels: false`
  they are yours, and a worker pod the level refuses is a `FailedCreate` event on its
  StatefulSet (`kubectl -n troupe-w-<profile> get events`).
- **The plane's log** at start, where a check could not be made at all (OpenBao or the
  identity provider not answering): that is the installation, not the release.

A precondition the release newly needs is in its notes, before the upgrade rather than
after.

## 6. Going back

```bash
helm history troupe -n troupe-system
helm rollback troupe <revision> -n troupe-system --wait
```

`helm rollback` puts the previous chart and images back. It does not undo the CRDs, which
Helm never touched, and it does not undo the migrations: the old plane then runs against
the new schema. Whether it can depends on what the migrations between the two did, and
**no test rolls a release back**: the suite proves the way forward, and the tested way back
is the restore (§7). Roll back when the new release fails to start and its migration
added only what the old one ignores, which its notes say; restore otherwise. What the old
plane ignores it also does not enforce: a plane from before `spec.sensitive` marks no session
and refuses nothing for it, and its pods do not either.

To take the schema back as well, which is for an operator with a problem and not part of a
deploy: run the plane image with the database URL, `TROUPE_PLANE_AUTOSTART=false` and
`RELEASE_DISTRIBUTION=none`, evaluating
`Troupe.Plane.Release.rollback(Troupe.Plane.Repo, <version>)`, where `<version>` is the
newest migration of the release you go back to ([backup-restore.md, a bad
migration](backup-restore.md#a-bad-migration)). A migration that cannot be reversed says so
and stops.

Workers that were replaced on the new image stay on it until their profile names the old
one again, which the rolled-back plane does for a profile that follows the release; their
pods then roll as they empty, as on the way up.

## 7. Restore

When going back is not enough (a migration that lost data, a database left half migrated),
restore from the backup of step 1, in this shape:

1. Scale the plane to zero: `kubectl -n troupe-system scale deployment/troupe-plane
   --replicas=0`. Live sessions keep running; nothing can be opened or created.
2. Restore the database as a **new** instance (a dump into a new database, or the managed
   provider's restore), and point `troupe-plane-database` at it.
3. Roll back the chart to the release the backup was taken under (§6), so the plane and
   the schema agree, and scale it back up.
4. Rebuild the session index from object storage, which a restore leaves behind by however
   long passed since the backup ([backup-restore.md §2](backup-restore.md#2-what-the-repository-provides)).
5. Check, as after an upgrade: `admin.overview`, `admin.audit.verify` (the audit chain
   holds), `admin.sessions.list`, and a dormant session opened from a client. What was
   written only to the database after the backup is lost: audit rows, runs, principals,
   settings, client versions.

`scripts/dev-restore-rehearsal` is this restore rehearsed on the development stack, timed:
a database and a bucket dumped, dropped, restored, and every table, the audit chain, the
organisation's memory, an object's bytes and the index rebuilt from the bucket checked
against what was there before. It is the shape this section follows, not a tool for a real
installation; [backup-restore.md §4](backup-restore.md#4-restore-procedures) has the rest of
what can be lost and how each comes back.
