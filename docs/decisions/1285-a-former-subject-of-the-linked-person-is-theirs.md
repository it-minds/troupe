---
number: 1285
title: The plane keeps the subjects a person had before and names them in me, and a daemon takes a private session made under one of them as the linked person's
date: 2026-12-29
status: accepted
issue: 1589
supersedes: [784]
paths:
  - apps/troupe_gateway/lib/troupe/gateway/private.ex
  - apps/troupe_gateway/lib/troupe/gateway/plane.ex
  - apps/troupe_gateway/lib/troupe/gateway/invites.ex
  - apps/troupe_gateway/lib/troupe/gateway/remote.ex
  - apps/troupe_plane/lib/troupe/plane/identity.ex
  - apps/troupe_plane/lib/troupe/plane/identity/user.ex
  - apps/troupe_plane/lib/troupe/plane/identity/tombstone.ex
gist: "users.former_subjects, answered in me less any value another person has or had; the daemon compares owner to all of them; the log's owner is never rewritten"
---

Issue #1589. Decision 784 compared a private session's owner with the linked subject as
written, so a person moved to another claim (751) lost their earlier private sessions on
each computer. This replaces that one rule of 784. The rest of it stands: somebody else's
session is left alone, and the plane is asked nothing about it.

- **Kept on the person's row.** `users.former_subjects` gains the subject a person leaves,
  in the transaction that moves them, by a sign-in or by an administrator settling a pair.
  A tombstone keeps a removed person's. A migration fills both from the audit trail, in order.
- **Answered in `me`,** and so in the `initialize` a daemon asks at each link with a token,
  before it carries anything on. The word is the plane's, on the person's own token, and
  never a client's.
- **A value two people have used names neither.** One that another person or a removed
  person ever had is left out: on a shared computer it cannot say whose a session is.
- **Held for whom it was answered about.** The daemon keeps the names in memory beside the
  token and takes an answer only while the same person is linked at the same plane.
- **The log is not rewritten.** `session_created` keeps the owner it was written with; the
  comparison knows the person's other names.
- **A key is not made twice.** A session sealed before is carried on only where its first
  key is under the person's name. Two rows folded into one keep one name (755), and a
  second key would leave a sealed copy that no one key opens.

**Not chosen:** a policy over both subjects, or moving keys, since the key's path has not
named the subject since 755; reading the audit trail at each `me`, which would have to work
out who held each value when; the key-manager name alone, which is only the first subject.

**Undone,** a changed claim strands private sessions on every computer that has them. With
the shared-value rule undone, one person's session is sealed under another's key.
