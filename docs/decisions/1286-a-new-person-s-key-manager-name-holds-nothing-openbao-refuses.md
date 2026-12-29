---
number: 1286
title: A person first known from now on is named at the key manager by their subject with `/`, `*` and `+` written out, and a name already given is never rewritten
date: 2026-12-29
status: accepted
issue: 1611
paths:
  - apps/troupe_plane/lib/troupe/plane/identity.ex
  - apps/troupe_plane/lib/troupe/plane/identity/user.ex
symbols:
  - Troupe.Plane.Identity.User.name_for/1
gist: A new person's key-manager name writes `/`, `*`, `+` as `_2F`, `_2A`, `_2B`; names already given are never rewritten
---

OpenBao 2.6 and later refuse, unless a policy says otherwise, a templated value holding
`/`, `*` or `+`, and a person's policy is templated on their name at the key manager.

- **What is written out.** Those three and no other, each as `_` and its two hex digits.
  `@`, `|` and the rest OpenBao takes as they are, so a subject without the three is its own
  name, as before, and the tree still reads as the people in it.
- **No escape for `_`.** Writing it out would change names that are already clean. Two
  subjects written alike are told apart where every clash is: the later person is named
  by their own id.
- **At the first sight, not at every reading.** A name is where a person's keys and
  credentials are, and erasure destroys what is under it. Rewriting a name already given
  would leave their private sessions unreadable and an erasure looking in the wrong place.
  Somebody already named with one of the three keeps it; on 2.6 their administrator lets
  the policy take it (`allow_wildcards_in_identity_templates`,
  `allow_slashes_in_identity_templates`), as docs/admin/openbao.md says.
