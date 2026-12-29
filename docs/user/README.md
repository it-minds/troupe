# Troupe for users

Troupe runs a coding agent for you. You give it a task in a directory; it reads, edits,
runs commands and reports back. The work lives in a **session**: a process on one of your
team's worker pods, or in the daemon on your own machine, and the window you look at it
through is only a window. Close it and the session carries on; open it from another
machine and you see the same transcript; two people can open the same session at once.
What Troupe does unasked, and what it never does, is in
[security](../admin/security.md#2-what-it-does-unasked-and-what-it-never-does).

## First run

The [quick start](../quick-start.md) is the first run: install, a model, a first session,
what it cost and a cap on the next one. [Setting up](setup.md) says what `troupe setup`
and `troupe doctor` do when it goes wrong.

## Ways in

On your own machine every way in is a client of one daemon, `troupe-daemon`, which runs
your sessions and outlives the windows you look at them through. Whichever client needs it
first starts it (the terminal client runs one inside itself when none is running), and it
stops on its own a while after the last client leaves, or never once `troupe daemon login
on` has it start at login ([troupe-daemon](daemon.md#how-long-it-stays-up),
[start at login](daemon.md#start-at-login)):

```mermaid
flowchart LR
  subgraph machine["Your machine"]
    tui["troupe"]
    app["the desktop app"]
    own["your own program"]
    daemon["troupe-daemon<br/>one per user"]
    sessions["your sessions<br/>a process tree each"]
    dir["the directory<br/>you gave it"]
    state["the state directory<br/>each session's log"]
  end
  model["the model provider"]
  plane["your team's plane<br/>only when signed in"]
  store[("object storage")]

  tui -- "a Unix socket or loopback TCP,<br/>and a loopback WebSocket" --> daemon
  app -- "a loopback WebSocket" --> daemon
  own -- "any of the three" --> daemon
  daemon --> sessions
  sessions -- "reads, edits, commands" --> dir
  sessions -- "one events.jsonl each" --> state
  sessions -- "HTTPS, your key" --> model
  daemon -. "a private session's row,<br/>and URLs to store it" .-> plane
  daemon -. "its sealed copy" .-> store
```

| Way in | What it is | Its documentation |
|---|---|---|
| `troupe` | the terminal UI, on the daemon on your machine; `troupe --remote` for your team's plane | [clients/tui](../../clients/tui/README.md) |
| VS Code | **Troupe: Open** opens `troupe` in a terminal tab beside your files, at the folder you are working in; the Troupe side bar shows that folder's settings | [vscode.md](vscode.md) |
| The desktop app, or the GUI at your plane's `/app` | the graphical client: sessions on your machine and on the plane in one list, approvals from an inbox. **Use this computer only** on the sign-in screen skips signing in and never contacts a plane. In a browser, `troupe-daemon open` connects the GUI to your machine | [clients/gui](../../clients/gui/README.md); installing the unsigned desktop builds: [install.md](../../clients/gui/docs/install.md) |
| Your own program | anything that speaks [PROTOCOL.md](../../PROTOCOL.md) to a daemon or a pod | the protocol |
| Another agent | a profile called through the A2A facade | [a2a.md](../a2a.md) |

## The pages

The [glossary](../glossary.md) defines each of Troupe's words: a **plane**, a **team**, a
**profile**, a **bundle**, a **trigger** and the rest. Each page below explains one thing,
and the others link to it.

- [Setting up and checking a machine](setup.md): what `troupe setup` and `troupe config`
  ask, `troupe doctor`, and signing in to a plane. Read it when a first run goes wrong.
- [Sessions](sessions.md): starting one, private sessions, Local only, steering from
  another device, goals and loops, approvals, budgets, a repository. Read it before your
  first session on a plane.
- [Sharing a session by name](sessions-shared.md): inviting somebody to follow or steer,
  archiving, and `troupe://` links. Read it when somebody else should see a session.
- [Reading a transcript](transcript.md): what a turn shows in each client, and the
  scratchpad an agent keeps documents on. Read it when a turn's working is hidden.
- [The terminal client's screen](terminal-screen.md): the keys, colours, the observer, the
  palette, the settings page, watch mode and the new-session screen.
- [Command reference](cli-reference.md): every command line and every command inside a
  session.
- [What a profile gives a session](profiles.md): the agents, tools, model, reach and limits
  of a profile on your team's plane, before you start a session on it.
- [Agents, commands and workflows](agents.md): the built-in agents, your own, and the
  commands and workflows you write.
- [Instruction files and onboarding](instructions.md): `AGENTS.md`, rules, the project
  brief, and bringing other tools' files in.
- [Memory](memory.md): what every session of yours starts knowing, at each level, and
  what an agent may write there.
- [Reruns on a schedule](reruns.md): when Troupe asks to rerun a report built from live
  data, and what a yes makes.
- [Artifacts](artifacts.md): pages, documents and files published for other people, and
  where a file you ask for goes.
- [Pages that do more](artifact-pages.md): a web app as an artifact, a page that works with
  the session, and the state a page keeps.
- [MCP servers and skills](mcp.md): the tools a session is given, and signing in to one.
- [Saving an MCP answer to a file](mcp-saved-answers.md): data written to a file without the
  agent copying it out.
- [Models and providers](models.md): which models Troupe can address, what a call costs
  and how hard a model thinks.
- [What a task costs on your setup](bench.md): `troupe bench --live`.
- [Configuration](configuration.md): the files and every key;
  [which file wins](configuration-layers.md), [seeing and changing
  settings](configuration-settings.md) and the [cookbook](configuration/cookbook.md).
- [Notifications, news and what is new](notifications.md): what you are told of, who sends it,
  what became of each one your platform sent you, a message from your organisation in the
  desktop app, and each release's notes, said once after an update.
- [Updating Troupe](updating.md): `troupe update`, the desktop app's update, and what a
  plane recommends.
- [Troupe in VS Code](vscode.md): the extension.

