# An organisation's skills

A skill everybody should have is published once, on one channel that lies under every
profile's own toolkit. It is named in the platform setting `organisation_channel`
(**Channel under every profile's own**, in the console's Settings, under how a change
reaches the cluster). Empty is off, which is how it ships. It works on a `direct` and on a
`gitops` plane: the channel is published by hand or held by a
[repository](bundles-from-a-repository.md), like any other.

Publish the channel first. The setting refuses a channel with nothing published on it, and a
name starting `profile:`, which is what the plane composes for one profile. Setting it,
changing it or emptying it composes every profile's toolkit again before the call answers,
and `profiles` in the answer says how each one took it.

## The order

The organisation's document comes first, then each profile's in its chain, from the one that
extends nothing down, each profile's own MCP servers after its channel. Agents, skills, MCP
servers and ACP agents are added by name. A name already there is replaced only where the
nearer entry says `override: true` (an agent may say it in its frontmatter); otherwise the
organisation's is kept and the clash is listed on the profile's page. A profile that names
the organisation's channel itself loads that channel as it is.

The organisation's [base instruction](bundles-and-triggers.md), `instructions.base`, lies
under every profile's the same way: a profile's channel replaces it only by saying
`"override": true` beside its own `base`, and otherwise the organisation's is kept and the
clash is listed on the profile's page. A laptop signed in to the plane is also given it, as a
default below the person's own `config.yaml`
([client config](client-config.md#defaults-and-limits-for-peoples-machines)).

`about`, the sentence that says what a profile is for, is never taken from the organisation's
document. A profile's own words are its own.

A skill's `agents` in the organisation's document may name the agents of that document,
Troupe's own, or be `all`: the channel is checked alone. An agent of a profile cannot list an
organisation's skill by name in its `skills:`, because the profile's channel is checked alone
too. Use `agents: all` on the skill, or `skills: all` on the agent.

A team granted a list of skills gets an organisation's skill only when its list names it.

## What a session sees, and when

Each profile with something under it loads one composed document, on a channel of its own
(`profile:<name>`), which a pod fetches as any other. A publish to the organisation's channel
composes every profile again and publishes those whose hash changed. A composed version is
numbered above every version of the channels it is made from, so an app offers the update.

A session keeps the version it started on. Its owner raises it, as after any publish
([bundles-and-triggers.md](bundles-and-triggers.md)); a retired version moves at the next
start.

The console's Toolkits page says **Every profile** for the channel, a profile's page lists
each entry the organisation gave as the organisation's, and a session's Instructions tab
says which layer each skill read came from. The MCP servers of the organisation's channel
are held to the cluster's egress policy, as a channel's are.
