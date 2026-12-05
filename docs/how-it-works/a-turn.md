# A turn

What an agent does during a turn, what it runs as, and what it may touch.

## One turn

**A turn is one input and everything the agent does with it, and the approval gates sit inside that loop rather than around it.**

![One turn of an agent: the think, act, repeat loop with streaming deltas, tool calls and approval gates.](../diagrams/media/06-one-turn.svg)

A yes is therefore specific: one call, one turn, recorded with who gave it. The agent will run several tool calls at once when it can, but a call that needs a person waits for that person, and nothing runs on their behalf in the meantime. Each streamed delta, each call and each answer lands in the log as it happens, so a client that attaches late sees exactly what one that was there saw. When a budget runs out the turn ends and the agent asks; it doesn't disappear.

## Habits of the harness

**Six things the harness does without being asked. They look small until you have run an agent for a week without them.
- **Worktrees.** A second live session in the same repository gets its own git worktree, so two agents never see each other's half-done edits as yours, and a dirty tree is never removed unasked.
- **The project brief.** What the troupe has learned about a repository lives in a file in that repository, written by the agents themselves and read into every prompt. It travels with the code, and you can read it too.
- **Watch mode.** An `AI!` comment in a file you save gets picked up from whatever editor you use. The harness recognises its own writes by content hash and leaves them alone.
- **Bounded results.** A big output is cut where it is made, head and tail with a handle for the rest, and nothing already in the conversation is rewritten, so the model's cache stays warm and the bill stays down.
- **Replay.** An agent that dies is rebuilt from its own log and finishes what it started, and a finished call never runs twice. The same trick wakes a dormant session.
- **Goal and loop.** A goal is seen on every turn and survives a restart. A loop runs turns on its own and stops when the goal is met, at the limit, after three failed turns, or when the budget asks you.**

![Six habits of the harness: worktrees, the project brief, watch mode, bounded results, replay from the log, goal and loop.](../diagrams/media/10-harness-habits.svg)



## Who brings the tools

**A tool is code that runs in the harness or on your client. The model only ever names one.**

![Five stages: a tool implemented as a function that never moves, described as a name and a schema, permitted by the agent file, chosen by name by the model, then checked against the rules where the code is and run.](../diagrams/media/17-who-brings-the-tools.svg)

Tools come from four places. The built-ins are coded into the harness: reading and editing files, running a shell command, fetching a page, delegating, remembering. A team's MCP servers come with the profile's bundle and are called as the profile; a workspace can bring its own servers, which run once you have trusted it; and you can bring the servers you signed in to on your laptop, which run there. MCP itself is a small protocol: a server lists what it can do, the harness asks it to do one of those things, and the answer comes back as text. The model never sees the code behind any of this, only names and schemas, and it cannot run anything itself. It asks for a tool by name, with arguments, and waits.

Two things decide what happens next. The agent's file decides what the model is shown: a tool outside its `tools:` list or set to `deny` in its frontmatter is simply absent. Then, when the model names one, the harness checks the call before any code runs: the tool exists and was offered to this session, the agent allows it, and the rules from the profile, the organisation, your own config and the repository agree, where deny beats ask beats allow whichever file each is in. If a yes is still needed, a person gives it. Only then does code run, in the harness or back on your client. So a profile that denies a tool makes the call fail on every pod of that profile, whatever the agent file, the repository or the model would prefer. The list the model is sent is a convenience for the model; the check in the harness is the boundary.

## An agent is a file

**An agent is a markdown file: a frontmatter block the harness enforces, and a prose role the model reads.**

![An agent as a markdown file: the frontmatter contract and the prose role; the four layers; one root per session with delegation and branches.](../diagrams/media/15-agents.svg)

That makes a role something you review, version and ship like code. The frontmatter says which model role, which tools, which permissions and what share of the budget; the prose says who the agent is. Four layers can hold one, lowest to highest: the harness's built-ins, the profile's bundle, your own configuration and the workspace's `.troupe/agents/`, with the highest file of a given name winning. A session has one root agent, which may delegate and branch, and the same `session.create` starts it whether a person asked or a trigger fired. On a pod the file is read from the pinned bundle, so what runs is what was published, and a role that only ever existed on one engineer's disk can't turn up there.

## MCP tools

**The pod doesn't need to have your tools installed. They follow you.**

![MCP in one breath; one pod session whose tool list holds built-ins, the bundle's servers and your laptop's tools; attach, offer with consent, discover, and a call sent back over your own socket.](../diagrams/media/16-mcp-tools.svg)

A team's servers arrive with the bundle and are called under the profile's identity, so everyone granted the profile sees the same thing. Your own servers arrive with you: you attach, you are asked once whether to offer them and which, the model finds them in the same list as everything else, and a call to one of yours goes back over your own connection to run on your machine with your sign-in. The token stays on the laptop, the tools leave when you do, and everyone in the session can see that a laptop is involved. A profile may also forbid personal tools on its pods, which some teams will want for pods that should take only what the profile names.

## Whose name a call carries

**A profile's servers are called as the profile. A person's own servers are called as the person, from the person's machine. We settled on nothing in between.**

![Two lanes: the bundle's servers called as the profile, a person's own servers called as the person from their machine; the on-behalf-of option crossed out; the four rules around it.](../diagrams/media/13-whose-identity.svg)

The question got sharp in shared sessions, where anyone with control can steer the agent toward whatever tools are offered. The answer came in two halves. A server a team put in a bundle is called under the profile's own identity, so it answers organisation-wide and the grant decides who gets that view. A server you signed in to yourself is called back on your laptop, over your socket, and never from the pod; the plane never sees your token. We rejected the middle option, where the plane would exchange your token on your behalf, because it would have made the plane a holder of personal credentials, with all the refresh and revocation that implies. Around that rule sit a few smaller ones: a profile may forbid personal tools on its pods, everyone in a session is shown when one is in play, and a call whose owner left mid-turn waits a minute for them and then fails once, with a note to the model that it may already have run.

Next: [on the cluster](on-the-cluster.md).
