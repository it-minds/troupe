---
number: 1262
title: "A private session's key is put in an invitee's slot with a credential for that slot alone, which the plane vouches for, and a person's own credential reaches nobody else's area"
date: 2026-12-24
status: accepted
issue: 1590
supersedes: [949]
paths:
  - apps/troupe_protocol/lib/troupe/kms/policy.ex
  - apps/troupe_protocol/lib/troupe/kms/setup.ex
  - apps/troupe_plane/lib/troupe/plane/tokens.ex
  - apps/troupe_plane/lib/troupe/plane/connections.ex
  - apps/troupe_plane/lib/troupe/plane/harness.ex
  - apps/troupe_gateway/lib/troupe/gateway/invites.ex
symbols:
  - Troupe.KMS.Policy.invite/2
  - Troupe.Plane.Connections.invite_grant/2
gist: "No person policy rule on another's area; session.invite_slot answers an assertion for one invitee and session, role troupe-invite, create only"
---

Decision 949 gave every person `create` under every person's `invited/`, so that an owner's
daemon could hand over a session's key. OpenBao could not tell an owner inviting somebody from
anyone at all, and any signed-in person could fill another's area. This replaces that one rule
of 949; the rest of it stands.

- **The plane vouches for the slot.** `session.invite_slot`, which already refuses whoever may
  not invite and whoever may not be invited, answers a one-minute assertion naming the invitee
  and the session. The owner's daemon spends it at the `jwt` mount's role `troupe-invite` for a
  five-minute token that may `create` under that invitee's `invited/<session>/` and nothing
  else. It reads its own key with its own sign-in, as before.
- **The plane still holds no key and no token.** It signs a statement, as it does for a person,
  with the right it already had. It writes no policy.
- **Its own audience, `troupe-kms-invite`,** so neither kind of assertion is good at the
  other's role.
- **One `sub` for each invitee and session.** The policy is templated on the login's metadata,
  which OpenBao keeps on the alias and not on the token: under the owner's name, two
  invitations at once would take each other's scope.
- **Either order of upgrade.** A daemon given no assertion, or told there is no such role, uses
  its own sign-in, which only an older person policy lets through. Setup writes the invite
  policy and role first, and leaves the person policy alone where it could not.

**Not chosen:** the plane writing the copy, which would show it the key; a policy per slot,
which needs a plane that can write policies; the person role with the slot's path as `sub`,
which later OpenBao releases refuse, as they allow no slash in a templated value.

**What it leaves.** An owner may put more than one copy in the slot they were vouched for while
the token lasts. OpenBao keeps one small identity entity for each invitee and session.

**Undone,** any signed-in person can write without limit into anybody's area.
