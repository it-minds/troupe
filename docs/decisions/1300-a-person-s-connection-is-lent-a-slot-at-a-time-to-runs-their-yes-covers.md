---
number: 1300
title: "A person's connection is lent a slot at a time to runs of a trigger version its owner said yes to, and the person removes it through the plane"
date: 2027-01-02
status: accepted
issue: 1678
paths:
  - apps/troupe_plane/lib/troupe/plane/connections.ex
  - apps/troupe_plane/lib/troupe/plane/connections/*.ex
  - apps/troupe_plane/lib/troupe/plane/triggers/own.ex
  - apps/troupe_plane/lib/troupe/plane/tokens.ex
  - apps/troupe_protocol/lib/troupe/kms/policy.ex
  - apps/troupe_worker/lib/troupe/worker/connections.ex
  - apps/troupe_worker/lib/troupe/worker/person_tools.ex
symbols:
  - Troupe.Plane.Connections.Lease.issue/4
gist: "connection.lease vouches one slot per use; the yes is tied to the revision hash, slot and host; a value is never read by the plane"
---

A run of a person's own trigger, owned by a principal, could use no credential of theirs, and
nobody could remove a connection. A value still never reaches the plane (375): it mints
assertions and names slots.

- **One yes for each trigger.** The owner names its connections, and the yes is kept with the
  hash of the trigger's document and each server's slot and host. A change by anybody else has
  another hash, so it asks again with nothing having to clear the yes.
- **Lent at each use.** The pod asks `connection.lease` for each call and each listing. The
  plane checks the run, the yes, the owner and the server every time, audits it on the owner's
  behalf, and vouches for one slot for a minute. The pod keeps neither token nor value, so a
  withdrawal holds from the next call.
- **The person removes it.** `me.connections.delete` deletes every version with a token that may
  delete and nothing else. An administrator sees names, kinds and times.
- **A gitops plane's commit names, the owner says yes.** `spec.connections` lends nothing.
- **Tools are listed as the person** where a server lists to nobody else, for each session.

**Not chosen:** making the person the run's owner, which would give a run everything that is
theirs; a token for the whole run, which a withdrawal could not end.

**What it leaves.** A session its person started still holds a token for all their slots. A
run's agent may use a lent connection as far as the trigger's `allow` goes.

**Undone,** no unattended run can act for a person.
