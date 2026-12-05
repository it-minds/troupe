# On the cluster

How the above is hosted, secured, automated and scaled on a cluster.

## On the cluster

**Each profile gets a namespace of its own, with two kinds of door in and a short list of places it may reach out to.**

![The system namespace, one namespace per profile, two ingresses, the internal control channel, and outside services.](../diagrams/media/07-on-the-cluster.svg)

The plane, the operator and the console share the system namespace, usually with OpenBao beside them. A profile's pods get their Secrets injected and a network policy that admits the plane's internal control channel and the hosts the profile names, and that is the whole list: the model, its MCP servers, storage and OpenBao, and never the cloud's metadata service. People come in through the plane's HTTPS ingress to ask for a session, then through a worker ingress to their pod. For a security reviewer the useful consequence is that reading one profile file tells you what its pods can touch, and a compromised pod is contained to one namespace and those hosts.

## Keys, and erasure

**We rely on OpenBao to hold all the keys, which means the plane itself never touches them.**

![OpenBao's three jobs: signing the plane's tokens, one key slot per session, a person's own slots; erasure by destroying the key first.](../diagrams/media/08-openbao.svg)

The plane can still sign things, tokens, its version policy, the organisation's document, because OpenBao signs for it with a key that can't be exported. A pod opens only the key slots of the teams it serves, one slot per session, so a pod that names a session it doesn't hold gets nothing back. A person's private sessions and their own tool credentials sit in slots nobody else can open, administrators included. Erasure works by destroying the key first. After that the session's bytes are noise wherever they still happen to sit, in the object store, in a backup, on a pod that hasn't drained yet, and deleting the rows afterwards is just tidying up.

## Triggers

**A trigger is a request frozen in advance and run under terms, by a credential the team owns.**

![A schedule, a webhook or another agent fires a trigger frozen as a revision; the session runs as a service principal and is flagged for review.](../diagrams/media/09-triggers.svg)

What fires is a revision, hashed, so a run is exactly what was approved rather than whatever the file says today, and the session carries that hash in its origin. The terms cap money, turns and time, and approvals are set to wait or to deny; there is no auto. The session runs as a service principal with a subset of the team's grants and no admin role, so a trigger can do at most what the team could. Every run is flagged for review until someone looks at it, and firing the same key twice gives you the same run back rather than a second one. Taken together, this is what makes unattended work something you can let happen overnight and read about in the morning.

## It breathes

**Pods follow demand. The number of them is computed, and nobody commits it.**

![The plane recomputes replicas every fifteen seconds, the operator reconciles, pods heartbeat; one profile over one day, draining the highest ordinal first.](../diagrams/media/12-it-breathes.svg)

Every fifteen seconds the plane counts a profile's active and pending sessions, divides by the sessions a pod holds, adds the warm count, and writes the result into the profile's resource; the operator reconciles the StatefulSet to that number and the pods report back. Cost tracks use with no one in the loop, inside ceilings a cluster administrator set once. Scaling down is careful about it: placement stops first, running turns finish, sessions go dormant to storage, and only then does the pod go away. A profile with no warm workers sits at zero pods overnight and has one running about half a minute after the first session in the morning. GitOps, where it is used, carries the shape of a profile; the replica count never passes through a commit.
