# How Troupe works

Troupe runs coding agents for an organisation, and it runs them under rules. A versioned
profile says what a workload may touch, how much it may spend and who has to approve what
it does, so a team can put agents on a shared cluster while the people responsible for
data, security and infrastructure keep their say.

These four pages show how the pieces fit. Each diagram maps one part of the system, and
the text under it covers the trade-off: why it was chosen, what it gets you, and which
operational problems it was built to avoid.

| Page | What it covers |
|---|---|
| This page | The abstractions: what the pieces are, and where the boundaries fall |
| [Sessions and profiles](sessions-and-profiles.md) | The data model: the nouns, and the three objects that govern a session |
| [A turn](a-turn.md) | Execution: what an agent does during a turn, what it runs as, and what it may touch |
| [On the cluster](on-the-cluster.md) | Infrastructure: how the above is hosted, secured, automated and scaled |

Four ideas carry the rest, and each is drawn below:

- **The log is the session.** A session is its append-only, hash-chained log, and every
  client view, restart and audit is a fold over it ([Sessions and profiles](sessions-and-profiles.md#actors-sessions-profiles)).
- **The plane is not in the data path, with one exception.** It routes and checks
  permissions; session content goes from the client to the pod. The exception: while the
  owner of a private session offers it for steering, what it says passes through the plane
  unsealed, and the plane keeps none of it ([the plane and the pods](#the-plane-and-the-pods),
  [security](../admin/security.md#what-it-never-does)).
- **A laptop and a pod run the same harness.** The daemon and the worker are one codebase
  ([where the work runs](#where-the-work-runs)).
- **There is one protocol.** The outer edge of the harness is one protocol, and
  Troupe's own clients use the same door as everyone else's ([four layers](#four-layers)).

The code behind these pages is mapped in [ARCHITECTURE.md](../../ARCHITECTURE.md), and the
protocol is [PROTOCOL.md](../../PROTOCOL.md).

## Four layers

**The model is the one part we didn't write, so it sits in the middle with everything we control wrapped around it.**

![Four nested squares: LLM, agent, harness, client, with the protocol at the harness's edge.](../diagrams/media/01-four-layers.svg)

That arrangement is what lets the model be swapped with a line of configuration. Which files an agent may touch, who said yes to a command, what a turn cost and what got logged are all decided in the harness, outside the model, so a different model changes the answers you get and nothing about the rules. The outer edge of the harness is one protocol, and our own clients use the same door as everyone else's. The console can't do anything a script couldn't, which also means an audit looks the same whichever client produced the events.

## Where the work runs

**The same harness runs on your laptop as the daemon and on the cluster as a worker. The difference is mostly about who gets to set the rules.**

![Three clients over one protocol; the daemon on a laptop and the worker in a pod as the same harness.](../diagrams/media/02-where-the-work-runs.svg)

You can try everything alone on a laptop first, then run the same kind of session on the cluster without learning a second product; the terminal, the desktop app and anything written against the protocol work in both places. At home, your own configuration decides which calls ask you first. On a pod the profile decides that, and a repository's files can tighten it but never loosen it. Either way the rules are consulted before a write or a shell command runs, which is probably the single property people care most about once they have watched an agent work for a while.

## The plane and the pods

**The plane handles routing and permissions, and it stays out of the data path, with one exception.**

![Ask the plane, the operator spawns pods per profile, then the client talks to the pod directly.](../diagrams/media/03-the-plane-and-the-pods.svg)

When a client needs a session, it asks the plane. The plane assigns a pod and issues a short-lived token, and from that point on the client talks directly to the pod. We built it this way so that session content bypasses the plane. The plane keeps the index, the budget and the admin audit, and it doesn't even hold a signing key, since OpenBao signs on its behalf. If the internet-facing plane gets compromised, an attacker still has to get past policy to do anything, and there are no session logs sitting there to find. A laptop's daemon starts a session on its own, without the plane. The exception is a private session on a laptop: while its owner offers it for steering, what it says passes through the plane unsealed, and the plane keeps none of it ([security](../admin/security.md#what-it-never-does)).

## Bring your own

**The harness has four sockets, and we have tried hard to have no favourite piece for any of them.**

![The harness as a puzzle piece with four sockets: client, model, tools, where it runs.](../diagrams/media/04-bring-your-own.svg)

Which client drives it, which model thinks, which tools it may use and where it runs are each a choice you make separately. The model socket takes Anthropic, OpenAI or a gateway you already run. The tools socket takes the team's MCP servers and your own. The client socket takes the terminal, the desktop app or something you wrote against the protocol, and the last one takes a laptop or your cluster with your sign-in. In practice this means adopting Troupe doesn't commit an organisation to a model vendor or a hosting answer it hasn't already made up its mind about.

Next: [sessions and profiles](sessions-and-profiles.md).
