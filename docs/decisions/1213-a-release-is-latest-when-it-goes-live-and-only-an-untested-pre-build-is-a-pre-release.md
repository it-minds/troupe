---
number: 1213
title: A release is Latest when it goes live, and only an untested `-pre.` build is a GitHub pre-release
date: 2026-12-08
status: accepted
issue: 1488
paths:
  - .github/workflows/release.yml
  - .github/workflows/prerelease.yml
gist: release.yml marks a pre-release only for a version with a `-pre.` segment and sets Latest itself in the step that undrafts the release (--prerelease=false --latest); every other version, beta and rc included, is a full release; prerelease.yml unchanged
---

Issue #1488. `release.yml` marked every version with a hyphen as a GitHub pre-release,
which made every `-beta` one, and the maintainer set Latest by hand after each run.
`prerelease.yml` publishes untested `-pre.<run>` builds into the same tag space. So
GitHub's latest-release endpoint answered whatever was last marked by hand, and a
deployment that wants the newest release had to list the releases, drop `-pre.`, sort
by SemVer and take the top, where Flux's image automation or Renovate would have done it
from the tag alone.

*What counts as a pre-release.* GitHub's flag means untested here: a version with a
`-pre.` segment, built by `prerelease.yml` and by nothing else in practice. A beta or a
release candidate has run the whole suite, the soak and the cluster suite on the commit
it releases (669, 676), so it is a release. The classification is one `case` line in the
`version` job; the run's other conditions (no tag yet, VERSION changed on a push) are
untouched.

*Who sets Latest.* The run, in the `publish` job's last step, which undrafts the release:
`gh release edit --draft=false --prerelease=false --latest`. A release is signed and its
chart is in the registry before that step, so Latest names a release that finished and
the latest-release endpoint, the installers' default and `troupe update --latest` agree
with the image tags and the notes' table. GitHub refuses `--latest` on a pre-release,
which is why `-pre.` takes the other branch and `prerelease.yml` stays as it is.

*Not chosen.* Latest by hand after the release has "run somewhere": it keeps the gap
the issue names, and a deployment that wants to wait can pin a version, which 735 already
says it does. A release candidate is Latest too: `-rc.N` is tested exactly as a beta is.

*What breaks if undone.* A pipeline that asks GitHub for the newest release gets the
last one somebody remembered to mark, or an untested build.
