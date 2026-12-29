# Bundles from a repository

In `gitops` mode ([gitops.md](gitops.md)) a repository may hold a channel's bundle as a
`ConfigBundle` resource in the plane's namespace, named for the channel, its `spec` the
document exactly as `admin.bundle.publish` takes it. Every fifteen seconds, before the
profiles, the plane lists them, so a profile and the prompt its bundle gives it can land in
one commit and one pass.

```yaml
# bundles/stable.yaml
apiVersion: troupe.dev/v1alpha1
kind: ConfigBundle
metadata:
  name: stable
  namespace: troupe-system
  annotations:
    troupe.dev/revision: 4f2a9c1   # optional, shown and never trusted
spec:
  schema: 1
  agents:
    - name: pr-reviewer
      definition: |
        ---
        mode: primary
        ---
        You review pull requests against the house checklist.
```

- **Published on change.** A resource is checked as a publish is and, when its content's hash
  differs from what this resource last published, becomes the channel's next version by
  `system:gitops`, audited as `bundle.publish` with the resource's generation and revision.
  The hash is `sha256:` over the spec's canonical JSON, which `admin.bundle.validate`
  answers for the file, so a version can be matched to a commit (a skill read from a ConfigMap changes this, [below](#what-each-hash-is-of)). A first resource whose
  content is already the channel's current version holds it with no new version
  (`bundle.hold`). A revert commit is a new version carrying the old content: the number
  never goes back.
- **At most 1 MiB** of JSON (a bundle published by hand may be 4 MiB). Apply it
  server-side, as Flux does: a client-side `kubectl apply` stops near 256 KiB. One the API
  server refuses never reaches the plane; `flux get kustomizations` says why.
- **Refused**, with the reasons in the log once, in `admin.bundle.channels` and on the
  console's Toolkits page: the channel keeps its current version.
- **Held.** `admin.bundle.publish` on the channel is refused as `managed_by_gitops`;
  `admin.bundle.retire` stays a person's. The pass does not publish a retired version again
  (it reports `retired`); a commit that changes the content does. Every other channel is
  published by hand as before, so a plane moves one channel at a time.
- **Removed.** A resource that goes releases its channel (`bundle.release`): no version is
  retired, the current one stays, and pinned sessions notice nothing.

Prompts, skill files, MCP server URLs and tool lists become as public as the repository; a
credential never is, since a bundle names only the variable it is in. A channel whose name
is not a Kubernetes name cannot be held. `admin.bundle.channels` lists each channel with its
current version, its profiles and what the last pass made of it.

## A skill from a directory

A skill may name a ConfigMap in the plane's namespace in place of its `files`:

```yaml
spec:
  schema: 1
  skills:
    - name: review
      from:
        configMap: skill-review
        items:
          - {key: SKILL.md, path: SKILL.md}
          - {key: check.py, path: scripts/check.py}
```

The plane reads the ConfigMap on every pass and puts its `data` in as the skill's files.
`SKILL.md` is required among them, and where the entry has no `description` or `agents`,
the frontmatter of `SKILL.md` says them. A ConfigMap key cannot hold a slash, so
`items` gives a key a path; with it only the keys listed are taken, and without it every
key is a file under its own name. What comes out is an ordinary version: one inline
document, hashed and never changed, which a pod fetches as any other. A changed ConfigMap
is the channel's next version within fifteen seconds. `admin.bundle.publish` keeps taking
inline text only.

The pass refuses a ConfigMap that is not there or that it may not read, one with neither
`data` nor `binaryData`, a `from` beside `files` or `assets` or naming
anything but `configMap` and `items`, and the files an inline skill would be refused for
(a path with `..` or a leading `/`, no `SKILL.md`, one skill over 512 KiB). The reason is
said as any refusal is and the channel keeps its version.

A Flux or `kubectl apply -k` repository can generate the ConfigMap from the directory:

```yaml
# bundles/kustomization.yaml
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
namespace: troupe-system
resources: [stable.yaml]
configMapGenerator:
  - name: skill-review
    files:
      - skills/review/SKILL.md
      - check.py=skills/review/scripts/check.py
configurations: [kustomizeconfig.yaml]
```

```yaml
# bundles/kustomizeconfig.yaml
nameReference:
  - kind: ConfigMap
    version: v1
    fieldSpecs:
      - {group: troupe.dev, kind: ConfigBundle, path: spec/skills/from/configMap}
```

`files` lists files; kustomize refuses a directory. The generated name carries a hash of
the content, so a changed skill is a new ConfigMap that the `ConfigBundle` names in the
same commit, and a commit applied halfway never becomes a version. With the suffix turned
off (`disableNameSuffixHash: true`) a ConfigMap applied before the rest may become a
version on its own.

A skill's text counts against its ConfigMap's 1 MiB, not the resource's; one skill's files
are at most 512 KiB, and the whole resolved bundle at most 4 MiB.

The plane may read any ConfigMap in its own namespace by name, and a bundle's content is
shown to administrators: whoever may apply a `ConfigBundle` can show them the text of a
ConfigMap there that has a `SKILL.md` key. A ConfigMap holds no secrets.

## Files a skill carries

A file that is not text, a template or an image, goes in the ConfigMap's `binaryData`; a
Kustomize `configMapGenerator` puts such a file there by itself. Its keys become the
skill's `assets`, base64, and `items` gives them paths as it does `data`'s. A bundle
published by hand may say `assets: {path: base64}` on a skill.

The 512 KiB a skill may be counts its text files only, since a model reads them. Assets count
against the one limit on the whole bundle, 4 MiB of JSON, about 3 MiB of raw bytes since
base64 adds a third; a ConfigMap stops at 1 MiB, so no one asset is larger.

On the pod an asset is written beside `SKILL.md`, read-only to the session. The `skill` tool
lists its path, its size and where a shell command reads it; its bytes never enter the
conversation. Upgrade the workers before a skill carries one: a worker from before it loads
the version without the files.

## What each hash is of

| Where | Hash of |
|---|---|
| the version, on the console and in `admin.bundle.get` | the resolved document |
| `admin.bundle.validate` given `admin.bundle.get`'s `content` | the resolved document, so equal |
| `admin.bundle.validate` given the resource's file with a `from` | none: refused, a reference is resolved from a `ConfigBundle` only |

`admin.bundle.channels` and the console name each ConfigMap a version was read from, with
its resource version. Read from ConfigMaps, so the resource's own file does not have this
version's hash.
