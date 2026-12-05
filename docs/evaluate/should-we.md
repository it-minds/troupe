# Should we, and when not

Troupe runs coding agents. It is a beta, Apache-2.0, with nothing to sign up for. It runs
on a laptop, or with a [plane](../glossary.md#plane): the server a team runs on its
own Kubernetes cluster. Coming from an agent CLI, Troupe reads `AGENTS.md` as other tools
do, and brings their own files in once
([onboarding](../user/instructions.md#onboarding-another-tools-files)).

## Laptop or plane

| | On a laptop | With a plane |
|---|---|---|
| **Where a session runs** | in the daemon, so closing a client does not stop it | on a worker pod, so every laptop can be closed |
| **Who can look** | every client on the machine at once | any machine, and colleagues you share it with |
| **What is kept** | the session's log, append-only and hash-chained | the same, sealed to object storage under keys the plane cannot use |
| **What it may spend** | per-agent limits on calls, tokens and time | those, plus money budgets |
| **Who acts** | you | a person or a team's service principal, named on every event |

A plane also adds teams drawn from your identity provider's groups, an administrative audit
trail, triggers that start work unattended, and worker profiles that say
what a team's pods run and may reach.

## When you do not need it

- **You work alone on one machine.** The daemon and a client suffice.
- **Nothing you do needs to outlive the terminal**, and your agent CLI does what you want.
- **You want a hosted service.** There is none; you run the plane.
- **You want a sandbox on your laptop.** There, a command runs as you once you allow it,
  outside any sandbox unless the session has a mount besides its workspace and bubblewrap
  is installed.
- **You need a stable 1.0.** Releases are betas. CI refuses a breaking change to the
  protocol; the rest can change between releases.

## Unsigned builds

The desktop app and the `troupe` and `troupe-daemon` binaries carry no Apple or Microsoft
signature yet, so macOS and Windows warn the first time one runs. A release's manifest is
signed with the project's release key (a pre-release's is not), which `troupe update` and
the desktop app check before installing.

## Reference

- [How Troupe works](../how-it-works/index.md)
- [Instruction files and onboarding](../user/instructions.md)
- [Security](../admin/security.md)
- [Budgets](../admin/budgets.md)
- [PROTOCOL.md §11](../../PROTOCOL.md#11-schemas-and-compatibility)
