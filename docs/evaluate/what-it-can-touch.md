# What the agent can touch

## On a laptop and on a pod

On a laptop a command runs as the person once they allow it, outside any sandbox unless
the session has a mount besides its workspace and bubblewrap is installed. On a pod every
command runs in bubblewrap over the session's own directory, and a pod that cannot start it
runs no command.

## Repositories

Clones use a read-only token for one repository, which the agent's shell never holds. The
pod's own tools push only the session's `troupe/*` branch, never with force, only to
repositories the team lists, and private ones unless the profile allows public. A pull
request opens as a draft, and no tool merges
([how far a run may go](../admin/github.md#7-how-far-a-run-may-go)).

## Egress

Each profile has a network policy. With Cilium a worker reaches its
allowlist, by name, and nothing else.

## Credentials

The model, object-store and MCP keys are Secrets you create; the plane reads none. A
person's own MCP tokens never reach a pod. By default every profile's pods share one
OpenBao role, so one profile's pods can read another's session keys.

## IT signs off the tools

An administrator puts per-tool `deny`, `ask` and `allow` rules on a worker profile, and
every session on its pods obeys them. Within one scope the most specific rule decides;
across scopes the strictest holds, so a repository's files and a person's own cannot
loosen them. The check runs in the harness before the tool runs, with no model call in it.
A refused call names the rule and the profile. On a gitops plane a profile change is a
reviewed commit.

![A profile's tool rules](../assets/evaluate/profile-tool-rules-dark.png)

*The desktop app's profile page, shown on its offline example data.*

What rules do not do:

- **A rule is not a sandbox.** A script runs what no `shell(...)` pattern sees. To allow no
  scripts, deny `shell` outright.
- **An approved shell inherits the worker's environment**, the model key included, until
  the sandbox clears it ([#625](https://github.com/it-minds/troupe/issues/625)).
- **Without Cilium**, egress is any public host on the web ports, and the allowlist is
  checked only when a profile is admitted.
- **On laptops**, an organisation's limits are a guardrail, not a lock.
- **A denied tool is still offered to the model**, and refused when called.

## Reference

- [Security](../admin/security.md)
- [Per-tool rules on a profile](../admin/profile-options.md#per-tool-rules-on-a-profile)
- [Profiles from a repository](../admin/gitops.md)
