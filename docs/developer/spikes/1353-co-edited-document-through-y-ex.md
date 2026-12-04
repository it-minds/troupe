# Spike: a co-edited document held in Elixir through y_ex

Issue #1353, a one-day spike for part 2 of #61 (live multi-user editing). The question:
can a BEAM process hold a co-edited document as a Yjs document through `y_ex`, sync it
with a browser editor, persist it and apply an agent's edit as a peer; and which is the
truth when a shell command rewrites the file the document stands for. This page is the
report. The experiment is on the branch `spike/1353-y-ex`, which is never merged; its code
is under `spike/yex/` there.

## Answer in short

**Recommendation: hold the document in Elixir through `y_ex`, in the worker, beside the
session; no Node sidecar.** Items 1, 2, 3 and 5 worked on the first attempt with
`y_ex`'s own `Yex.Sync.SharedDoc`, and the latency, restart and reload numbers are small
(below). Item 4 works too: Elixir can replace a block of a `Y.XmlFragment` and a
ProseMirror client accepts it. What is missing there is a schema layer, which is bounded
work and is only needed for a rich-text editor, not for #61's code editor.

**Worker file: option (a).** While a file is open in an editor, the document is the
truth and the file is its projection, written on save through the hash-checked write of
Decision 1160. Any change to the file that the projection did not make (`sed -i`, the
agent's `write_file`) is turned into a diff and applied to the document as an edit by a
named peer, so it merges with what people are typing instead of overwriting it or being
overwritten.

## What was built

A bare Phoenix endpoint (no plane, no worker) under `spike/yex/` on the spike branch:

- one `Yex.Sync.SharedDoc` per document name, started on the first channel join under a
  `DynamicSupervisor` and found through a `Registry`, `auto_exit` 30 s after the last
  observer leaves;
- a Phoenix channel `doc:<name>` that passes the Yjs sync and awareness messages
  (`yjs_sync`, `yjs`) through to the SharedDoc, monitors it, and when it dies starts a new
  one and tells the clients `yjs_resync`;
- a persistence module on the SharedDoc behaviour: every update appended to a table before
  it is broadcast, a snapshot every 500 updates and when the process stops, the updates
  it covers deleted in the same transaction; bind merges snapshot and tail into one update;
- a page with CodeMirror 6, `y-codemirror.next` and `y-phoenix-channel`
  (`disableBc: true`, or two tabs of one browser sync through `BroadcastChannel` and the
  server is not on the path measured);
- HTTP endpoints for an agent's edit, to kill a document's process, and to read the
  server's text and memory; scripts for memory per document (`scripts/memory.exs`), the
  block edit (`scripts/block_edit.exs`, checked by `assets/verify.mjs`) and the rebuild
  hazard (`scripts/rebuild.exs`).

Two tabs of the built-in browser drove it, each typing stamped tokens through the editor
at random places; the receiving tab parsed the stamp and recorded the delay.

### Versions

| Part | Version |
|---|---|
| y_ex | 0.14.0 (the issue named 0.13.0; 0.14.0 came out the day before the spike) |
| Erlang/OTP, Elixir | 28.5 (erts 16.4.0.5), 1.20.4 |
| phoenix, bandit, postgrex | 1.8.17, 1.15.0, 0.23.0 |
| PostgreSQL | 16.15, the dev stack's, on port 25432 |
| yjs, y-protocols | 13.6.33, 1.0.7 |
| y-codemirror.next, y-phoenix-channel | 0.3.6, 0.3.0 |
| codemirror, @codemirror/state, @codemirror/view | 6.0.2, 6.7.6, 6.44.2 |
| y-prosemirror, prosemirror-model | 1.3.7, 1.25.13 |

Every package declares MIT or Apache-2.0 (Hex metadata, npm `license`), all on the
allowed list in `scripts/licences.exs`. The spike's locks are outside the workspaces that
script reads, so it was checked by hand, not by the script. The NIF came precompiled for
`x86_64-unknown-linux-gnu`, NIF version 2.15.

## The five results

### 1. A Y.Text held by a process, synced with CodeMirror, two browsers typing at once

Worked. Two tabs typed 300 tokens each, one every 20 ms, at the same time (about 100 edits
a second into one document). All three copies (two tabs and the server) ended
byte-identical at 14,400 characters, and each editor's text matched its `Y.Text`.
Awareness (names and cursors) went through the same channel; the spike did not measure it.

The transport in the product would not be a Phoenix channel: a client talks to a pod over
the protocol's own socket (`/v1/socket`). The channel here is 60 lines; the same pass-through
over the session socket is a method for client messages and an event for server ones,
plus a client provider (`y-phoenix-channel` is 500 lines of JavaScript, most of it reusable).

### 2. Persisted to Postgres, restarted, reloaded, browsers reconnected

Worked. The VM was killed with `SIGKILL` while one tab typed 400 tokens. The tabs went to
`disconnected` and kept editing locally; when the VM was back the first tab rejoined,
sent its backlog as two updates, and all 400 tokens were there, the server and both tabs
identical at 34,825 characters. The document came back from a snapshot of 54,962 bytes and
182 logged updates. A page reload against a running server shows the text synced 185 ms
(24,425 characters) and 201 ms (34,825 characters) after navigation start.

The second, idle tab rejoined 18 s after the first: Phoenix's socket backs off up to 5 s,
and the browser pane throttles a tab nobody is driving. A product client should rejoin
on focus as well as on its timer.

### 3. A server-side edit with an origin naming the agent, shown attributed

Worked, but not through the origin. A transaction's origin never leaves the process that
made it: Yjs does not send it. The server-side observer saw `"agent:root"`; the browsers
saw their own provider as the origin of every remote change. What travels is the client
id of the items an edit creates. So the agent edits as a peer: a document with the agent's
own client id is built from the shared state, edited in a transaction whose origin names
the agent, and its diff applied to the shared document; the same transaction writes
`authors[<client id>] = "agent:root"` into a `Y.Map` (what Yjs's `PermanentUserData`
does). The page walks the `Y.Text`'s items and marks every live run whose client id is in
`authors`, with the name as its title. Both agents' edits showed marked in both tabs,
and the marks were still there after a reload, because they are part of the document.

Two constraints for the product. A client id must never be used by two writers at once:
here every agent edit runs inside the one SharedDoc process, which serialises them, and
the peer is rebuilt from the full current state each time. That rebuild encodes the whole
document per edit (0.7 to 0.8 ms at 14,000 characters); a long-lived peer per agent,
kept in step with the shared document, avoids it. And text the agent deleted has no
author on screen; showing deletions needs Yjs snapshots, which `y_ex` has.

### 4. A block edit against a Y.XmlFragment without Node

Got as far as it needs to. Elixir built a fragment in y-prosemirror's shape (a heading
with `level`, paragraphs, a bullet list; marks as text attributes such as `strong: {}`),
then replaced block 1 with three blocks parsed from new Markdown, in one transaction: 61
microseconds, a 293-byte diff. Node then applied the updates and converted them with
y-prosemirror's `yXmlFragmentToProseMirrorRootNode` against prosemirror-schema-basic plus
prosemirror-schema-list: both the initial document and the replaced one passed
ProseMirror's `check()`, with headings, levels and marks as written.

The hazard showed itself too: a block whose tag the schema does not know (`callout`) was
**deleted from the shared document** by the client reading it. y-prosemirror catches the
schema error and deletes the element in a transaction of its own, which a live editor
then syncs to everyone. An Elixir writer that gets one name wrong loses content without a
word. So a schema layer needs:

- the editor's schema as data on the server: node and mark names, attributes and their
  defaults, content expressions (`paragraph block*`), which marks exclude which; for
  Milkdown its commonmark preset's names, not prosemirror-schema-basic's;
- Markdown to that schema: a Markdown parser in Elixir (the spike's 60-line parser covers
  headings, bullets, paragraphs and three marks) and a mapping of its tree to node names;
  the reverse to give the agent Markdown back;
- a check before writing, since `schema.node` on the client throws only for unknown
  names, not for content in the wrong place;
- stable block addresses: "block n" is wrong as soon as someone inserts above it
  concurrently; `Yex.StickyIndex` (Yjs relative positions) or an id attribute per block;
- a test in CI that runs y-prosemirror over what the Elixir side writes, as `verify.mjs`
  does here.

### 5. The NIF's process killed mid-sync

The VM did nothing out of the ordinary. While both tabs typed 200 tokens each, the
SharedDoc process (the one holding the NIF resource) was killed with
`Process.exit(pid, :kill)`. Its `terminate/2` did not run, so no snapshot was written;
the channels got `:DOWN` with `:killed`, started a new SharedDoc in 5.5 ms (read 2.2 ms,
apply 0.8 ms: snapshot 27,178 bytes plus 234 logged updates) and sent `yjs_resync`; the
clients redid the sync handshake without disconnecting. All 400 tokens arrived and the
three copies were identical at 24,425 characters. The receive delay rose to p99 17 to
24 ms and max 38 ms around the kill. The resource was released with the process; the VM's
resident set stayed within 1 MB.

Malformed input from a client: a truncated update was refused with a logged
`encoding_exception` and the document carried on; an unknown message type and a junk sync
step were ignored. The channel stayed joined.

What was not tested: a fault inside the NIF itself. Rustler turns a Rust panic into an
Elixir error, but a crash in native code takes the whole VM, and with it every session on
the pod. That is the one risk a sidecar removes and this design does not.

## Measurements

All on one machine: the server in WSL, the browser on the host, loopback between them;
Postgres in a container. Treat them as orders of magnitude, not a benchmark.

| What | Result |
|---|---|
| Sync delay, tab to tab, two tabs typing 50 edits/s each | p50 2.4 to 2.7 ms, p90 3.4 to 3.8, p99 4.7 to 4.9, max 5.3 to 23.7 (n = 297 and 300) |
| The same while the SharedDoc is killed | p50 3.7 to 3.9 ms, p99 16.8 to 23.5, max 32 to 38 |
| Persisting one update (a synchronous `INSERT` before the broadcast) | 0.98 ms on average (1,003 updates) |
| Compaction: snapshot written, covered updates deleted | 3.5 to 4.3 ms for 27 to 55 KB |
| Server load of a document from Postgres | 3.0 ms (27 KB snapshot + 234 updates), 10.5 ms (55 KB + 182) |
| SharedDoc after a kill, to serving again | 5.5 ms |
| Page reload to synced | 185 ms (24,425 chars), 201 ms (34,825 chars) |
| VM killed, to the typing tab rejoined | 9.8 s, of which about 8 s was the VM starting through `mix run` |
| Agent edit as a peer, server side | 0.67 to 0.84 ms |
| SharedDoc process heap, one or two observers | 42 to 110 KB |

Memory per document, measured as the VM's resident set before and after 200 documents
alive at once (the NIF's memory is outside `:erlang.memory`; each document in its own
process holds 2.6 KB of BEAM heap on top):

| Document, 10,000 characters unless said | Encoded state | Resident per document |
|---|---|---|
| Pasted in one insert | 10 KB | 18 KB |
| Typed one key at a time, cursor moved every 50 keys | 18 KB | 104 to 109 KB |
| 2,000 five-character inserts at random places | 82 KB | 709 to 727 KB |
| 100,000 characters, 20,000 random inserts (50 documents) | 865 KB | 7.2 MB |
| 2,000 characters pasted (1,000 documents) | 2 KB | 6.8 KB |

Memory follows the number of items, not the length: a person typing costs about ten
times the text, and a document an agent edits in many small places far more. A document
rebuilt from its encoded state was not smaller. Freed memory stays with the allocator
and is reused: a second and third round of the same 200 documents added 3.2 MB and
0.3 MB; the random-insert rounds kept growing by 5 to 9 MB each, which the spike did not
settle as fragmentation or a leak. A pod must cap open documents and close idle ones
(`auto_exit`), and the cap is a memory budget, not a count.

## Recommendation

Hold the document in Elixir through `y_ex`, in the worker, beside the session. The pieces
#61 part 2 needs for a code editor exist and work: `SharedDoc` with persistence and
awareness, the sync protocol, `y-codemirror.next` on the client. Everything stays one
runtime, one process tree, one way in (the pod's socket) and one way to persist (the
session's), and an agent's edit is a function call in the process that already holds the
document.

Hocuspocus plus a headless Milkdown as a sidecar, in the A2A deployment shape, earns its
cost only for server-side rich-text edits through Milkdown's own Markdown parser and
serializer, the gap item 4 found. It costs a second runtime in or beside every worker
pod, a second process lifecycle to supervise, an auth path from the worker to it, its own
persistence, and a network hop for every agent edit. Keep it as the fallback if the
schema layer below proves larger than it looks.

Conditions on the choice:

- **Pin `y_ex` exactly and read its changelog on every bump.** It is pre-1.0 with one
  maintainer, and it moves: 0.12.1 changed the default client id from 0 to random, and
  0.14.0 (the day before this spike) changed when `SharedDoc` runs its handlers and how
  it stops. It is MIT; if it stalls it can be forked, as the repository already does for
  another NIF.
- **Code first, rich text later.** Part 2 starts with `Y.Text` and CodeMirror. A rich-text
  Markdown editor waits for the schema layer, and that layer ships with the y-prosemirror
  check in CI.
- **Budget memory per pod** and close idle documents; see the table.
- **Persist per update before broadcasting**, as here: what anyone has seen is on disk.

## The worker file: which is the truth

The document stands for a file on the worker's volume. The shell, the agent's tools and
an upload can all change that file, and the `Troupe.Session.Files` watcher turns every
change into `fs_changed` with the file's hash, within 100 ms. The question is what happens
to the document then.

### Where the process runs

In the worker pod, in the session's supervision tree, next to the watcher. The plane is
in the path of neither a session's events nor its storage
([architecture-remote.md](../architecture-remote.md), section 1), and the file, the
watcher, the agent's tools and the clients' socket are all on the pod already. A process on
the plane would need a new data path to the volume and would hold session content the
plane by design does not. A pod has no database: the Postgres persistence of the spike
becomes an update log and snapshot in the session's directory, carried through dormancy
and relocation as the workspace is, so a client that reconnects after the pod moved finds
the same document.

### (a) The document is the truth; the file is its projection, flushed on save

- **`sed -i` mid-edit.** The watcher reports a hash the projection did not write. The
  document's process reads the file, diffs it against the text it last flushed, and
  applies the diff to the document as an edit by a peer named for its cause
  (`shell`). People see the change arrive like a collaborator's, marked; their unsaved
  text is kept, and the next flush writes both. Tested in `scripts/rebuild.exs`: the
  person's offline edit and the shell's change both survive, once each.
- **The agent's `write_file` and `edit_file`.** For an open file they go into the
  document as the agent's peer (an `edit_file` is a replace; a `write_file` is a diff
  against the document's text), attributed, then flushed like any edit. The stale-write
  rule of Decision 1160 holds against the document's text instead of the disk's: an
  agent that read an older text is refused with the current one. A file nobody has open
  is written to disk as today.
- **Saving** goes through `Troupe.Paths.write_if/4` with the hash last flushed; a refusal
  means the disk moved since, so the process diffs that in first and writes again. One
  `fs_changed` per save, every author credited, as #61 asks.
- **Cost:** a text diff on every outside change, and the agent's file tools must ask
  whether a file is open before they write.

### (b) The file is the truth; the document is rebuilt on `fs_changed`

- **`sed -i` mid-edit.** The document is rebuilt from the file. A rebuilt document has
  new items, so every client still holding the old one either throws away its unsynced
  text or, worse, syncs its old items into the new document: tested, the text comes out
  **twice** (`line two` and `line 2` both, after one reconnect). Avoiding that means a
  new room on every rebuild, which drops every unsaved keystroke in every editor.
- **The agent's `write_file`** is the same event as `sed -i`, with the same loss.
- **To keep the file the truth** every keystroke must be written through, which is one
  `fs_changed` per keystroke and an agent reading half-typed lines.

### (c) A mode per file, chosen when the first editor opens it

- **`sed -i` and `write_file`** behave as in (a) or (b) depending on a choice nobody else
  can see: the agent cannot tell which rule a file is under, and a person who opens a file
  in "file" mode gets (b)'s loss.
- It doubles the code paths and the tests, and does not remove (b)'s failure; it only
  confines it to the files in that mode.

### Chosen: (a)

The document is the truth while a file is open, and every outside change is merged in as
a diff from a named peer. It is the only option where a human's unsaved text is never
silently overwritten (#61's rule) and a shell command is never silently undone. It keeps
one `fs_changed` per save, keeps Decision 1160's compare-and-set as the one way to the
disk, and treats the agent and the shell like collaborators, which is what the
attribution of item 3 already shows. (b) fails on the first `sed -i`, by losing or
duplicating text; (c) is (b)'s failure behind a switch.

Open for the slicing of #61 part 2: what the agent reads while a file is open (the
document's text, so it sees human edits at once, or the last save, so a turn sees a
stable file); binary and oversized files stay outside, view-only as today.

## What the day did not cover

- Real load: one document, two tabs, one machine. Many documents per pod, and memory
  under a realistic edit mix, need a run on a worker.
- A fault inside the NIF itself, as opposed to its process being killed.
- The transport over the protocol's socket, and the client provider for it.
- Milkdown's own schema; the check used prosemirror-schema-basic and schema-list.
- Whether the random-insert memory growth across rounds is fragmentation or a leak.
