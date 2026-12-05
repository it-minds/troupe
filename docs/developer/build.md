# Build

What comes out of this repository: five server images and a Helm chart for a cluster;
`troupe-daemon`, `troupe` and the desktop app for a machine; and a few generated files
that are committed. How a build reaches a cluster is [Deployment](#deployment) at the end.

## 1. The server images

There are five images: `troupe-operator`, `troupe-plane`, `troupe-worker` and `troupe-a2a`,
which are the umbrella's four server releases, all built from `docker/Dockerfile` with
`RELEASE` picking which (default `troupe_operator`), and `troupe-gui`, built from
`clients/gui` (`.github/workflows/images.yml` is the matrix). Anywhere else that says
"four" means the four umbrella releases; the count of images is five. The Dockerfile has two stages:

- **build**, on `hexpm/elixir` (Elixir, OTP and Debian versions as build arguments):
  dependencies are fetched from the `mix.exs` files first so the layer caches, then
  `config/` and `apps/` are copied and `mix release ${RELEASE}` runs. For
  `RELEASE=troupe_worker` it installs a pinned Zig so `mix compile.reaper` can build the
  two Linux `reaper`s, and then **fails the build** if the release has no
  `*-linux-musl/reaper` — without it the image starts and answers every `shell` call with
  `:reaper_missing`, a failure that only ever shows in a pod.
- **runtime**, on Debian slim: uid/gid 1000 (what the operator's pod spec asks for), the
  release, and `ENTRYPOINT exec /app/bin/${RELEASE_NAME} start` so a SIGTERM becomes a
  graceful stop. `git`, `bubblewrap` and `inotify-tools` are installed for the worker
  image only: a sandbox helper and a network client are the last things to want in the
  internet-facing plane or the operator that holds cluster privileges, and `inotifywait`
  is what lets a pod report a deleted file at all (the polling fallback never does). Ports
  and probes are the chart's business.

`.dockerignore` keeps out `clients/`, `docs/`, tests, `_build`, `deps` and a laptop's
`priv/reaper` (the wrong architecture with the right name). `troupe-gui` is built from
`clients/gui` as its own context.

```bash
scripts/build-images                          # all five, tagged dev, loaded into kind if troupe-dev exists
scripts/build-images troupe_worker            # a subset
TROUPE_REGISTRY=registry.example.com/troupe TROUPE_IMAGE_TAG=0.15.0-beta TROUPE_PUSH=true scripts/build-images
```

Images are `linux/amd64` explicitly, so a non-amd64 laptop does not build one the node
pool cannot run. A rebuilt image under an unchanged tag changes nothing in a pod spec:
`scripts/remote-up` follows the build with `kubectl rollout restart`.

## 2. The machines' builds

All on native runners in `.github/workflows/native.yml` ([CI](ci.md)):

- **`troupe-daemon`**: `MIX_ENV=prod mix release troupe_daemon` in `apps/troupe_daemon`,
  a tarball per target, with the host's `reaper` inside.
- **`troupe`**, the TUI: a Burrito binary per target from `clients/tui`
  (`clients/tui/scripts/build-local` for this host). Linux targets link musl.
- **The desktop app**: Tauri, from `clients/gui/apps/desktop`: `.dmg`, `.exe`/`.msi`,
  `.deb`/`.rpm`/`.AppImage`, not signed by the operating systems
  ([why](../admin/security.md); [installing it](../../clients/gui/docs/install.md)).

The VS Code extension is `troupe.vsix`: `pnpm package` in `clients/vscode` builds it with
`vsce`, CI keeps the one it builds as the run's artifact, and a release or pre-release
attaches its own, which the installers' `--vscode` (`-VSCode`) installs. It is on no
marketplace ([vscode.md](../user/vscode.md)).

`install.sh` and `install.ps1` at the root install `troupe-daemon`, and on request `troupe`,
the desktop app and the VS Code extension, from a release, and check them against its
`SHA256SUMS` and, where `minisign` is installed, the signed `manifest.json` (Decision 865). On this Windows machine,
`scripts/setup-windows-toolchain.ps1` and `scripts/install-local.ps1` build and install
from a checkout.

### The reaper

`mix compile.reaper` is a compiler appended to `troupe_core`'s: it runs `zig build-exe
native/reaper/reaper.zig` (under `apps/troupe_core`) into
`apps/troupe_core/priv/reaper/<triple>/`, for the host triple by default, every triple
with `TROUPE_REAPER_TARGETS=all`, or a comma-separated list. Without Zig it warns and
skips, and `shell` does not run. A release sets the two Linux triples.

## 3. Generated, committed files

| Generated | Written by | Checked in CI by |
|---|---|---|
| `protocol/schema/v1/**` | `mix troupe.schema.gen` from `Troupe.Protocol.Schema` | `mix troupe.schema.diff` (add-only), then regenerate and `git diff --exit-code` |
| `apps/troupe_plane/priv/static/themes.css` | `pnpm tokens` in `clients/gui` (`scripts/tokens.ts`), from `clients/gui/docs/design/themes/*.tokens.json`: the home page's `themes.css`, byte for byte | `pnpm tokens:check` |
| `apps/troupe_plane/priv/static/brand/{favicon.ico,apple-touch-icon.png}` | `python scripts/brand-icons.py` (Pillow), when the mark changes | a test that they exist |
| `protocol/schema/config/v1.json`, and `docs/user/configuration.md` between its markers | `mix troupe.config.schema`, from the key table in `Troupe.Config.Schema` the loader validates against | `--check`, in the `lint` job, `dev-check` and `scripts/ci` |
| `PROTOCOL.md` §9, the admin method table between its markers | `mix troupe.admin.reference`, from the methods `Troupe.Plane.Admin.API` declares (name, role, risk, arguments, summary) | `--check`, in the `lint` job, `dev-check` and `scripts/ci`, and a plane test |
| `docs/egress-allowlist.md` | `mix troupe.egress`, from what each component declares it dials | a test that it is current |
| `docs/third-party-licences.md`, `THIRD-PARTY-NOTICES.txt`, `charts/troupe/{LICENSE,NOTICE}` | `elixir scripts/licences.exs`, from the two Mix locks, the two pnpm workspaces (`clients/gui`, `clients/vscode`) and the Cargo locks (the desktop app's and `ex_ratatui`'s), once their packages are fetched: the inventory, the licence texts the shipped packages carry, and the chart's copies of the root's | `--check` in `licences.yml`, which also refuses a licence outside the script's policy |
| `clients/gui/apps/desktop/src/{tokens.css,mark.ts}` | `pnpm tokens`, from `clients/gui/docs/design/themes/*.tokens.json` | `pnpm tokens:check` |
| `clients/tui/lib/troupe/ui/tui/palette.ex` | `mix troupe.palette` in `clients/tui`, from every `clients/gui/docs/design/themes/*.tokens.json`: the TUI's colours by role in each theme, with their xterm-256 and sixteen-colour stand-ins, and the mask in two cuts (Decision 716) | `--check`, in the TUI's `mix check` |
| `docs/user/cli-reference.md`, between its markers | `mix troupe.cli.reference` in `clients/tui`, from the command lines beside the parser (`Troupe.CLI.commands/0`) and the harness's slash commands (`Troupe.Commands`), the two tables `troupe --help` prints (Decision 767) | `--check`, in the TUI's `mix check` and in `dev-check` |
| `clients/gui/apps/desktop/src-tauri/icons/*` | `pnpm icons`, from `mark.ts` and the Signal tokens: every icon the bundler wants, the NSIS images and the dmg background (Decision 703) | `pnpm icons:check`, on the pixels |
| `test/fixtures/logs/<version>/` | `mix troupe.fixtures.record <version>`, meant for every release, though only 0.2.0 and 0.3.0 have been recorded; refuses to overwrite | `fold_test.exs` replays every version |

There is no npm or esbuild in the umbrella: the plane serves no JavaScript of its own
beyond the front page's, and the console is built in `clients/gui`.

## 4. Version

`VERSION` is the version of everything this repository releases (Decision 668): the
umbrella's apps and the daemon read it, and so does the TUI. The chart, the GUI's
packages and the desktop app cannot, and carry a copy that `elixir scripts/version.exs
check` compares (CI's `versions` job) and `elixir scripts/version.exs set <version>`
writes. The desktop app gets the version without its pre-release part, because WiX
refuses a non-numeric one. A release is a merged change to `VERSION`
([ci.md](ci.md#release-the-full-suite-then-everything)).

The editor's committed build (`apps/troupe_plane/priv/static/editor`) carries no version: it
is a build of its source alone, so a bump of the package's copy changes nothing in it and
`pnpm editor:check` needs no rebuild on a release branch.

Mix writes an app's `.app`, where its version is compiled, again only when `mix.exs` or the
config changed, so every project that reads `VERSION` lists `troupe_protocol`'s
`:troupe_version` compiler after `:app` (`compilers: Mix.compilers() ++ [:troupe_version]`).
It has `:app` write the `.app` again when its version is not `VERSION`'s, which is what makes
a checkout that built the previous release build the new one (Decision 768). A new
`mix.exs` that reads `VERSION` lists it too.

## Deployment

How a build reaches a cluster. Installing and operating one is the admin track:
[installing](../admin/installing.md), [configuration](../admin/configuration.md) and
[routine tasks](../admin/routine-tasks.md#upgrade).

### Environments

This repository deploys nothing and holds no credential for any cluster. It has one
environment of its own, for development; a real deployment lives in a repository of its
own, which pins a release and keeps its values (Decision 734).

| Name | What | Values | Brought up by |
|---|---|---|---|
| dev | kind on one machine: single replicas on `emptyDir`, Dex, a static OpenBao token | `dev/kind/values.yaml`, `dev/kind/dependencies.yaml` | `scripts/remote-up` ([local-setup.md §4](local-setup.md#4-a-plane-and-a-worker-on-kind)) |
| a deployment | the published chart and images at one release, with values of its own (from `values.small.yaml` or `values.example.yaml`) | its own repository | whatever that repository runs, or [routine-tasks.md](../admin/routine-tasks.md#upgrade) by hand |

### A release publishes, and stops there

This repository deploys nothing and holds no credential for any cluster; what a release
runs and publishes is in [ci.md](ci.md#release-the-full-suite-then-everything), and a
deployment picks the release up from what was published. Rolling a release, by whatever does
it, is: the chart's CRDs applied server-side, `helm upgrade --wait` rolling back on
failure, the rollouts waited for, and `/.well-known/troupe` checked for the release's
version and commit. Read every pod's running digest too: a tag that already exists with
`imagePullPolicy: IfNotPresent` leaves the old image serving while Helm reports success,
which is why CI never publishes a floating tag. The commands are in
[routine-tasks.md](../admin/routine-tasks.md#upgrade).

### What a roll does

- **CRDs** are applied before the chart every time ([why](../admin/upgrading.md#2-the-crds)).
- **Migrations** run in the `troupe-plane-migrate` hook Job (`pre-install,pre-upgrade`,
  weight −5, `backoffLimit: 1`), `bin/troupe_plane eval "Troupe.Plane.Release.migrate()"`
  with `TROUPE_PLANE_AUTOSTART=false` and `RELEASE_DISTRIBUTION=none`. A failed Job is kept
  for its logs. Never from application boot: two replicas would both migrate.
- **The plane** rolls by `Recreate` with one replica or without distribution (two
  unclustered planes would both place sessions and reserve budget), otherwise by
  `RollingUpdate` with a PDB. Startup probe 60 s, readiness 5 s, liveness 10 s. The Erlang
  cookie is baked into each image build, so two builds may not cluster during a rolling
  update.
- **Workers** are `OnDelete` StatefulSets: a new image is `UpgradePending` until each pod
  has been drained by the plane, once it holds no active session, and replaced by the
  operator, one at a time ([../admin/profiles-and-policy.md §3](../admin/profiles-and-policy.md#3-upgrades-and-drains)).
  A cluster whose `WorkerProfile` CRD predates `status.podsBehind` drops it, and the roll
  stays manual until the CRDs are applied.
  In direct mode, profiles whose image is `release` are rewritten by the upgraded plane; in
  GitOps mode the repository pins its images.
- A namespace made by an older operator gets its `troupe.dev/workers=true` label at the
  next reconcile; until then its pods cannot reach the control port.

### Rolling back

| Option | What it does |
|---|---|
| the deployment pinned to an earlier release | rolls that release's chart the same way as a new one |
| `helm rollback troupe <revision>` | reverts the release; the hook migrates up again and undoes no migration |
| `Troupe.Plane.Release.rollback(repo, version)` | migrations down to a version; by hand, from a one-off pod shaped like the migrate Job ([../admin/backup-restore.md](../admin/backup-restore.md#a-bad-migration)) |
| the database | the managed provider's PITR, then `mix troupe.index.rebuild` |

Nothing rolls back a CRD change, and removing a CRD removes every object of its kind.

### Checking a deployment

`GET /healthz` (200), `GET /.well-known/troupe` (discovery, protocol version and the
build's commit), `GET /.well-known/jwks.json` (503 means OpenBao is unreachable), a pod's
`/health/ready` (`draining` while drained), `kubectl -n troupe-system get wp`. More in
[../admin/monitoring.md](../admin/monitoring.md).
