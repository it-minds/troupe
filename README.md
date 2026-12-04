# Troupe

[![ci](https://github.com/it-minds/troupe/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/it-minds/troupe/actions/workflows/ci.yml?query=branch%3Amain)
[![quick start](https://github.com/it-minds/troupe/actions/workflows/quick-start.yml/badge.svg)](https://github.com/it-minds/troupe/actions/workflows/quick-start.yml)
[![release](https://img.shields.io/github/v/release/it-minds/troupe?label=release)](https://github.com/it-minds/troupe/releases/latest)
[![protocol](https://img.shields.io/badge/protocol-v1-blue)](PROTOCOL.md)
[![licence](https://img.shields.io/github/license/it-minds/troupe?label=licence)](LICENSE)

Troupe runs coding agents for you and your team: give one a task in a directory, and it
reads the code, changes it and runs commands there, asking you first before each change
and each command. The work is a [session](docs/glossary.md#session) that lives in a daemon
on your machine or on a pod in your team's Kubernetes cluster, not in the window you
started it from, and every client, ours or yours, reaches it over
[one documented protocol](PROTOCOL.md).

What it is not:

- **A model.** It calls the [provider](docs/glossary.md#provider) you configure, with your
  key, and counts what each call used.
- **A hosted service.** There is nothing to sign up for. It runs on your machine and, if
  you want one, on your cluster.
- **A sandbox on your laptop.** There, commands run as you, once you approve them; on a pod
  they run under bubblewrap, behind a network policy.
- **An editor.** It works beside yours, from a terminal, a desktop app, a browser or your
  own program.
- **1.0.** Releases are betas.

## Where next

- [The site](https://it-minds.github.io/troupe/) has all of it.
- [Should we adopt it?](docs/evaluate/should-we.md) is the page for a tech lead deciding.
- The [quick start](docs/quick-start.md) installs it and runs a first session in ten
  minutes. CI runs its commands against the latest release every night.
- The [documentation index](docs/README.md) lists every page, by the reader it is for.

This repository is all of it: the platform, the daemon and the clients, with one
`VERSION` and one release.

## Licence

Apache-2.0: [LICENSE](LICENSE) and [NOTICE](NOTICE). The packages Troupe depends on, and
their licences, are in [docs/third-party-licences.md](docs/third-party-licences.md), and
their licence texts in [THIRD-PARTY-NOTICES.txt](THIRD-PARTY-NOTICES.txt), which every
download and image carries with LICENSE and NOTICE. [SECURITY.md](SECURITY.md) says how to
report a vulnerability privately, and [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md) how we
treat each other.

**The name.** The licence grants no rights to the name "Troupe" or to its logo, the mask
(section 6). Use the name to say truthfully what your work is: that it is built on
Troupe, is a fork of it, packages it or works with it. Do not call a fork, a product or a
service "Troupe", or use the name or the mask so that it looks as if the project or its
maintainers made or endorse something they did not. A changed build you give to others
carries a name of its own.
