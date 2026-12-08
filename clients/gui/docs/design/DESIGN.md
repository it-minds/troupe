# Troupe GUI — design

The browser client for Troupe. This document is the reasoning behind the token files and `example.dc.html`, and the rules for anyone building a new screen. It is the desktop app's design and the system both web apps share; the console's screens apply it too.

Files:

- `themes/` — the system as data: four themes from one token contract, and [`themes/THEMES.md`](themes/THEMES.md) for what a theme may change. **Afterglow is the default**; §2's palette tables are Footlight's, where this document started.
- `afterglow.dc.html` — the Afterglow comp: the launcher, the session list, a new session and a session, dark only. The app is drawn to it (§0).
- `session-chat.dc.html` — the session screen as a chat (issue #919): the head, the column, the composer; the app's session screen is drawn to it (§4).
- `example.dc.html` — all six surfaces of the design before Afterglow, self-contained, keyboard-usable, works at 380px. Opens directly in a browser.

---

## 0. Afterglow

The app's design is **Afterglow** (`afterglow.dc.html`, issue #52). It keeps everything this document argues for — one reserved colour with one meaning, status as glyph then word then colour, structure from rules and alignment, the mask and its four rules — and changes the surface they are drawn on. Where a section below and Afterglow disagree, Afterglow wins, and `themes/afterglow.tokens.json` is the record of what it says. Sections 1 to 3 are the design this document started as, before Afterglow: their reasoning holds, and their numbers — radii, edge widths, the type scale and measure, Plex — are the token files' now (`themes/*.tokens.json`, and [THEMES.md](themes/THEMES.md) for contrast).

- **Type.** Figtree for the interface and for reading, at the black weights (800, 900) every title is set in; DM Mono for anything literal; VT323, the screen face, for the `// LABEL` that names a region of a screen. Labels, pills, counts and times are mono, upper case and tracked — the trope §3 bans, taken back on purpose, because the comp is built on it. `typography.role` in the token file is the scale, generated as one `--t-<role>` shorthand each.
- **Structure.** Square: every radius is zero. Spacing runs 4, 8, 12, 16, 22, 28, 38, 52. Depth is one flat block of `--bg-shadow` offset under a tile or a primary button, never a blur; the footlight under the approval is the one glow, with the connected dot in the rail's connection rows. A tile lifts two pixels under the pointer and nothing else moves.
- **Colour.** Void and pit under cream. Pink is the reserved colour and, through `--accent` and `--link`, the brand as well: the mask's lit half, links, the current nav item. Cyan is the machine working, and the one filled button on a screen, except on an approval, whose one filled button (Allow once) is the reserved colour. Amber is this machine (`--local-*`). Violet is asleep and private; clay is denied.
- **Themes.** Afterglow is the default and its structure is every theme's; Signal, Footlight and Limelight are palettes on it (`themes/THEMES.md`; Decisions 702 and 704, in `docs/decisions/`).
- **Drawn.** Every screen: the four in the comp — the launcher, the session list, a new session and a session with its transcript, tool calls, questions and approvals — and the ones the app has that the comp does not (sign-in, setup, the inbox, review, This computer, agents, appearance, the command palette), on the same tokens. The app opens on the launcher, as the comp does, and the lockup in the rail opens it again; a person who would rather start on the list ticks the box at its foot, and Appearance turns it back (Decision 709). A session doing nothing is `idle`, drawn in the chrome's grey with no token of its own, so `queued` keeps the comp's amber for a held message. The comp lends the reserved pink to the in-progress task; the app keeps that in the machine's cyan, because pink has one job.
- **The session head.** One line (`session-chat.dc.html`): back, the mask, the title, the setup as tags, who is here, the status, Invite, the reader's two switches (`≡` every turn's working open, kept per session; `▤` the scratchpad, while it has a document) and ⋯. The goal, set with `/goal`, is a line under it with the loop; "while you were away" is a line under that (Decision 986).
- **The rail.** Grouped by where things live (Decision 1100): Sessions, Waiting for you, Review where there is a plane, Artifacts and Memory with no heading; "On the platform" (Profiles) and "On this computer" (This computer, Agents, Tools and skills) only where the install has that side, dimmed with its state beside the heading while it is down; Appearance and Setup at the foot, then one connection row per side (a dot and a word), then who you are. A row opens its connection's details (Decision 1174): a dialog beside the rail's foot, the row's dot and word at its head, the facts label then value, the side's actions at its foot. Unfinished setup is a card at the top. The current item is lit along its left edge in the accent; Waiting for you's count is the reserved colour, filled.

---

## 1. Direction

**Drafting table, not chat app.**

Troupe is not a place you talk to a machine. It is a place where work is delegated, watched, and signed off. The reference document's technical-theatre palette — pale drafting blue-grey, ink navy, stage-light amber — is right about the mood and I have kept it. What I changed is what the colours are *for*.

In the document, amber was atmosphere. In the application, **the reserved colour is a job**: it marks work that has stopped and is waiting for a person. It was amber here first; in Afterglow it is pink (§0), and each theme names its own ([THEMES.md](themes/THEMES.md)). No other state, heading, highlight or warning is drawn in it; Afterglow's brand, the mask's lit half, links and the current nav item, is its only other use (§0). The result is that the one screen state that matters — *something needs you* — is unmistakable at a glance, on a phone, in a list of thirty sessions, without reading a word. That is the whole aesthetic argument. Everything else is quiet so that one thing can be loud.

Concretely, this is how the direction shows up:

- **Structure from hairlines and alignment, not from cards.** Every radius is zero (§0). There is no soft grey shadow anywhere. Lists are single-pixel-separated rows inside one bordered block, the way a schedule is ruled, not fifteen floating rectangles.
- **One shadow with a reason.** `shadow.footlight` is an upward glow tinted in the reserved colour, used on exactly one component: the approval panel. It reads as light thrown from the front edge of a stage. Ordinary elevation (menus, sheets) uses neutral shadows, a tile or a filled button stands on one flat block of `--bg-shadow` (§0), and decoration gets none.
- **The left marker rule.** A 3px left edge in a status colour is the product's one repeated ornament: it flags the waiting session in a list, the in-progress task, and added/removed diff lines. It is cheap to render, survives a server-side DOM swap, and reads at 380px.
- **Mono for anything literal.** File paths, commands, diff bodies, status pills, and timestamps are the mono face, DM Mono (§0). Sans is for everything a person wrote or the agent said. Labels, pills, counts and times are mono, upper case and tracked (§0).
- **No gradients.** Not one.

Two moods, held at once: long calm reading (canvas, the `body` role, a 78ch measure, low-contrast chrome) and the sharp moment (the reserved colour, solid fill, footlight, a headline that is a question, buttons at full touch size). The transition between them is not animated into significance — the approval simply *is* the loudest element present.

### Typeface

*Superseded by §0: Afterglow sets Figtree, DM Mono and VT323.* What follows is the reasoning the earlier design gave, kept because the argument for a sans and a mono that are siblings still holds.

**IBM Plex Sans** and **IBM Plex Mono**. Two families, one voice. Plex has the drafted, engineered quality the direction wants without being neutral to the point of anonymity, it carries Danish diacritics (æ ø å) at every weight, and the sans and mono are metrically siblings, which matters when a file path sits inline in a sentence.

---

## 2. Palette and contrast

Every colour token carries a dark and a light value under one semantic name. Components never choose between them; the theme does. Ratios below are measured against the surface the colour is actually used on.

The hexes in this section are **Footlight's**. Each of the four themes answers every token name below with its own values and clears the same contrast floor in both modes ([THEMES.md](themes/THEMES.md) has the audit, and which hue each reserves). Which token a component reads, what the reserved colour *means*, and status as glyph, then word, then colour do not change between them. Where the text below says "amber", read "the reserved colour": in every theme it means *stopped, a person must decide*.

### Ground and ink

| Token | Dark | Light | Use |
|---|---|---|---|
| `bg.stage` | `#080C12` | `#DDE3EA` | Shell behind everything |
| `bg.canvas` | `#0E141D` | `#EEF1F5` | Reading surface |
| `bg.panel` | `#141C27` | `#F8FAFC` | Regions, rows, sheets |
| `bg.raised` | `#1B2532` | `#FFFFFF` | Buttons, inputs |
| `bg.sunken` | `#0A0F16` | `#E5EAF0` | Code, diffs, tool output |
| `text.primary` | `#E9EEF4` | `#101821` | 15.8:1 / 16.1:1 on canvas |
| `text.secondary` | `#AEBCCA` | `#3E4C5B` | 8.6:1 / 9.2:1 |
| `text.muted` | `#7E8FA2` | `#5C6B7A` | 4.9:1 / 5.4:1 — passes AA, still never the sole carrier of meaning |
| `border.hairline` | `#23303F` | `#C9D2DC` | Structure |
| `border.focus` | `#8CC0F0` | `#0F4C81` | ≥3:1 against every surface it can land on |

### Status

Each status has `fg`, `bg`, `border`. Foreground on its own background clears 4.5:1 in both themes, in every theme; [THEMES.md](themes/THEMES.md) has the figures.

| Token | Meaning | Dark fg | Light fg |
|---|---|---|---|
| `status.running` | an agent is working | `#4FCFB0` | `#046B57` |
| `status.waiting` | **stopped, needs a person** | `#FFB43D` | `#7A4A00` |
| `status.queued` | accepted, not started | `#9BADC2` | `#4D5F75` |
| `status.allowed` | decision record: permitted | `#6BD08C` | `#116B33` |
| `status.denied` | decision record: refused | `#F0897A` | `#95331F` |
| `status.dormant` | session asleep | `#A79EDB` | `#4F4489` |
| `status.readonly` | access withdrawn | `#A3B1BF` | `#44525F` |
| `status.error` | something failed | `#FF7E6E` | `#A32213` |
| `status.private` | session belongs to one person | `#8FB3C9` | `#33586E` |
| `status.offline` | connection lost / platform down | `#C6B08A` | `#5F4A21` |

Two distinctions that are easy to get wrong and are load-bearing here:

- **Denied is not an error.** Denying is the user working correctly. It gets its own clay red, visually softer than `status.error`, and its copy is neutral: "Denied by you — nothing was changed."
- **Dormant is not disabled.** Sleeping is a healthy, cheap, normal state. It gets violet — a colour used nowhere else — so a sleeping session never reads as greyed-out or broken.

### Attribution

`color.person.1…6` are hues assigned to people by a stable hash of user id, used on the avatar ring, the name, and the left edge of their message (`border.edge`, 2px). The reserved colour is excluded from the set because it belongs to approvals. `person.self` is deliberately neutral grey: *you* are the boring one, so other people stand out in the stream. `person.agent` is a near-white — the troupe is not a person and does not get a person colour.

Colour is never the only signal. Every person's message also carries their initials and their full name.

---

## 3. Type system

The scale is `typography.role` in the token files, one `--t-<role>` shorthand each (§0): Figtree for the interface and for reading, DM Mono for anything literal and every label, VT323 for a region's `// LABEL`. The table of Plex sizes that stood here was the design before Afterglow.

Rules:

- Reading measure caps at `78ch` (`measure.reading`). Empty states and error copy cap at `46ch` (`measure.narrow`).
- `micro` is the smallest type in the product. Labels, pills, counts and times set in it are mono, upper case and tracked (`--tracking-micro`), the trope taken back on purpose (§0); what a person wrote or the agent said, and a button's words, are sentence case.
- In the apps only `display` scales with the viewport (the homepage's `poster`, `headline`, `lede` and `command` do too). Everything else is fixed, so a 380px screen loses layout, not legibility.
- **Danish runs ~15% longer than English.** Nothing is sized to its label. Buttons wrap rather than truncate; rows use `min-width: 0` with flex so long file names ellipsis instead of pushing the layout.

---

## 4. Layout

A single fluid column system with wrapping flex tracks — no fixed breakpoint jumps in the markup but one, the phone's (§10). Regions declare a flex basis and the browser decides when to stack. The client is a React app rendered in the browser, and a layout that depends on measured widths re-renders on every resize; the tracks make that the browser's job.

**Session screen (`session-chat.dc.html`, Decision 986).** A chat, not a dashboard: one column centred in the conversation track, 760px on a laptop and widening with the window to 1200px. A person's words are a block on the right; the troupe's reply stands on the page beside the mask, its working one strip above it, and Copy, Retry, Publish and what the turn cost in a row under it on hover or focus. The cards that wait on a person sit at the column's foot, sticky, their answers always on screen. The composer is one box under them: attachments as tags, the message, `+` and `/` on the left; the profile, the agent chip, the context ring and Send (Stop while it works) on the right. It grows with the text to 40% of the window, and files dropped on the window attach.

The backstage and the scratchpad are tracks beside the conversation; on a phone (<720px) each is a sheet over the whole screen, one at a time. With neither open the conversation is the whole screen, on a phone too: the transcript scrolls and the composer stays at the foot. The head's ⋯ is the backstage's own button, no menu: it opens and shuts it (`aria-pressed`), and beside the conversation it stays as the person last left it, in every session; on a phone it starts shut.

The backstage is two decks (Decisions 1129, 1194). On top, the session card: "This session" and its cost ("unpriced" where the gateway priced none of the calls, "$0.40 + 3 unpriced" where it priced some), and *Details and N actions*, which opens the card in place into the session's facts in five groups, each under a small heading: *Identity* (Name, Owner, You for somebody who does not own it, Created, Last active), *Runs on* (Agent, Profile, Model, Configuration), *Access and lifetime* (Opens, Lasts with a line saying what the lifespan means, In the list, Archived), *Cannot be undone* (Sensitive, Erase, each asked once more) and *For support* (the session's id); each fact a row with the actions that change it under its value, steering at the card's foot. Under the card, the panes as tabs: Tasks, Files, Tools, Instructions, Memory (a session on this computer), Configuration (a pod session) and Shared with (a session people are invited into); Tools is each tool the session called and each skill it read, by count, the whole session's (Decision 1158); Shared with is one table, Who · Can · Through, with Change and Remove for the owner, and under it what each level lets a person do. Then the company, this computer's controls and the repositories. Its left edge is dragged from 380px to half the stage, arrow keys 40px at a time, double-click back to 380px, and the width is kept. From 560px the two decks stand side by side, each scrolling on its own, and the card stays open.

**Files: the code editor** (troupe #1351, Decision 1163). The Files pane is the list and, beside it, the code editor: a page of its own (`apps/editor`, CodeMirror 6) in a frame granted nothing but its scripts, served by the artifacts host in a browser and from the app's own files in the window. It is drawn in the app's tokens, never a CodeMirror theme: the page carries the same `data-theme` and `data-mode` as the app, its grammar colours are the roles highlighted code takes in a frame (keyword the frame accent, string `--p3`, number `--p2`, type `--p5`, comment muted and italic), its chrome the panel, sunken and hairline tokens. Open files are tabs along its top, the one in front lit along its foot in the frame accent; a tab with unsaved changes carries a dot in the accent, one the session changed under the person's changes a *changed* mark and a line in the offline colours with its one action, *Reload it, dropping your changes*; a read-only one says why on that line. A foot line says Saved, Not saved or Read-only, the line and column, and the path. A save refused because the file changed is settled by the app, not the editor: under the frame, in the offline colours, the file as it is now in a sunken block that scrolls on its own, and three buttons, **Keep mine** (primary), **Take the file's** and **Copy mine**; there is no merge view. The keys the editor keeps are save, find and go to line; the app's own (Ctrl+K) are handed back to it. Where nothing can frame the editor, the file is shown as text and the pane says why it is read-only.

The three the backend first lacked are real where it has them (troupe #920, Decisions 988 to 990): the ring shows the share of the window the harness reports, and turns indeterminate for a model whose window nobody knows; Always allow is offered where the server writes the person's rule (a daemon), and not drawn on a pod, whose rules are its profile's (§8); Add from artifacts attaches the artifact, and the session's server fetches its files from the plane.
### What is primary, secondary, collapsed — and why

| | Element | Rationale |
|---|---|---|
| **Primary** | Conversation, approval, composer | The only three things a non-developer ever *has* to do: read what happened, decide, reply. They are the only elements guaranteed on screen at 380px. |
| **Secondary** | Task list, files | Answer "how far along is this" and "what came out of it". Useful, glanceable, but never blocking. They live in the backstage, under the session card or beside it once it is dragged wide, a sheet on a phone. |
| **Tertiary** | Agent tree, presence | The agent tree is the most *impressive* part of the product and the least *useful* to this audience — a project manager does not act on the existence of a proofreading subagent. It is a compact status list, not a diagram, and it is last. Presence collapses to three avatars plus a sentence in the header. |
| **Collapsed by default** | Tool activity | Every tool call is one mono line: verb, target, duration. Expandable to a payload. Collapsed by default because a session produces hundreds of these and none of them is the point. |

The approval is the one element that refuses to be secondary at any width. It is `position: sticky` at the foot of the conversation column, so scrolling up to read context never loses the decision. Its answers are one row: **Allow once**, the session-wide allowance, **Always allow** (once the server takes it) and **Deny** at the far end.

---

## 5. Components and states

Each entry lists the states that must be designed before the component ships.

**Session row (home)** — default, hover, focus-visible, waiting, working, asleep, read only, private, unread. A waiting row gets the reserved colour's background and left marker, and a pulsing dot; it is lifted into a "Waiting for you" group above everything else. Sorting never lets a working session outrank a waiting one.

**Status pill** — running, waiting, queued, allowed, denied, dormant, read only, error, offline. Always a dot plus a word. The dot animates only for live states (running, waiting, reconnecting).

**Message, own** — sending, sent, queued, failed. Queued messages render at the bottom of the stream in `status.queued` with a dashed left edge and a "Queued" pill, so it is obvious they have not been delivered yet.

**Message, other person** — attributed with initials, name in their person colour, and a left edge (`border.edge`) in the same colour.

**Agent output** — streaming, complete, interrupted. Streaming shows a `running` caret and a "Writing now" marker. Markdown is rendered by the design (headings, ordered and unordered lists, inline code, links) — never dumped as `<pre>`.

**Tool activity** — collapsed, expanded, running, failed. One line: verb in `running` colour, target, duration.

**Approval** — waiting, answered by you, answered by someone else, expired, withdrawn. See §6.

**Decision record** — allowed, denied, allowed for session. Persistent, inline, small. This is what an approval becomes after it is answered; it is never deleted from the stream.

**Task list** — done, in progress, not started, blocked. Exactly one item may be in progress, marked with a left marker in `running`.

**File row** — unchanged, new, changed, change waiting. "Change waiting" is the only file state allowed the reserved colour, and only while an approval on that file is open.

**Composer** — idle, agent busy (queues), disabled (read only), asleep (wakes on send), offline (holds and sends on reconnect).

**Tool switch** — on, off, locked by an administrator, focus-visible. 44×26px track, 18px knob, `role="switch"` with `aria-checked`. The supporting line changes with the state ("Reads public web pages" → "Off — the session cannot use this"), so the state is readable without seeing the knob.

**Output choice** — chosen, not chosen, unavailable. A stack of full-width options, each with a label and a sentence saying who ends up able to see the files.

**Ownership picker** — private, or one of the user's teams. Not a toggle: private is the first option in one list with the teams, because it is a choice of *who can open this*, not a setting on a team session.

**Banner** — dormant, read only, reconnecting, platform unreachable.

---

## 6. Approvals

The core loop. Three requirements, in order: get to it fast, understand it in seconds, answer it confidently.

**Unmissable without being obnoxious.** The approval never takes over the screen, never opens a modal, and never blocks reading. Instead it wins four ways at once:

1. **Position** — sticky at the bottom of the conversation, exactly where the thumb and the eye already are.
2. **Colour** — the only state on the screen in the reserved colour, and Allow once filled with it: on an approval the screen's one filled button is the reserved colour's, not the machine's cyan of §0.
3. **Light** — `shadow.footlight`, a top edge in the reserved colour (`border.heavy`, 4px) with an upward glow. Nothing else in the product has it.
4. **Language** — the headline is a question in four words: "Change a file?", "Run a command?"

What it deliberately does *not* do: no modal, no dimming, no sound, no red, no countdown, no bouncing. Nothing that punishes a user who is mid-sentence, and nothing that would make a session with forty approvals unbearable.

**Understood in seconds.** The order is always: what kind of action → one plain sentence about the consequence → the evidence → the buttons. The evidence is rendered, never raw:

- *File diff* — path, `+n`/`−n` counts, then hunks with a coloured left marker per line and a `+`/`−` glyph. Colour is never the only signal, which also means the diff survives red-green colour blindness. The body scrolls horizontally in its own container so long lines never widen the page.
- *Shell command* — the command in mono with a `$` prompt, wrapped rather than truncated, plus the working folder and a sentence saying what it does in ordinary words. Always states that it runs on the platform, not on the user's computer. This audience has no mental model of a remote worker, and telling them is cheaper than teaching them.

**Answered confidently.** A call's answers, always in the same order and always the same words, in one row: **Allow once**, **Allow … for this session**, **Always allow …** (where the server takes it, Decision 989, asking once under the row whether the rule is for **This workspace**, the default, or **Everywhere**, Decision 1003) and **Deny** at the far end. Allow once is the only filled button; the two that allow more are secondary, because they are the ones people regret. A delegation and a publication keep their own answers. Keyboard: `A` and `D` when focus is not in a text field; the buttons are also plain focusable buttons in DOM order. Hit areas are 44px, and at 380px the row wraps, Allow once first.

**Someone else answered first.** First answer wins, and this will happen while you are reading. The panel does not vanish — that would leave the user wondering whether they pressed something. It is replaced in place by a calm record: the reserved colour goes, the state pill becomes "✓ Allowed", and the text names the person, the action, and the fact that nothing is waiting for you now. It is `aria-live="assertive"` because the interactive thing under the user's finger has just changed. Offering "Follow the work" gives them somewhere to go.

**After you answer.** The approval becomes a decision record in the stream — same verb, past tense. Allow → "Allowed by you". Deny → "Denied by you — nothing was changed."

---

## 6a. Starting a session: ownership, tools, output

The new-session screen is prompt-first (Decision 975): the message box with the
pink-violet-cyan stripe, then one sentence of chips, "Runs [on the platform] with [dev] as
[build] · everyone on core can open it", each opening its picker beneath; a line under it
says why the profile was picked or what is blocked (a full profile in the queued amber,
"On this computer" off until the daemon answers); CALLED, the title from the first line;
*Start*, *Start empty* or *Queue it*; *Start like last time*; then the casting steps. Under
the sentence, beside the only-me tick, how long it lasts: **Throwaway**, **Normal** (chosen)
or **Persistent**, each a consequence ("Erased a day after it goes quiet", "Kept until you
erase it"), shown only where the server says it knows lifespans. One
quip per load is decoration beside the plain lines. What follows is the longer design of
ownership, tools and output, not all of which the screen asks yet.

Three decisions are made before a session exists, and each one is phrased as a consequence rather than a setting.

**Who it belongs to.** One list: **Private — only you**, then the user's teams. Private is first because it is the safest answer and the one people reach for when they are unsure. Underneath, one sentence states the consequence in plain words — "Everyone on Sales can open this session and answer its approvals", or "Only you can open this session. Nobody can be added later." Privacy in Troupe is not a padlock icon; it is a sentence saying who will be able to read this. A private session is not a lesser session: it streams, sleeps, and takes approvals exactly like a team one. It simply has no second person, so the presence row and the "anyone can answer" line are absent.

**Tools.** Picking an owner reveals the tools that owner already has, all on. The user's job is subtraction, not configuration — switch off anything this piece of work should not touch. Each row is the tool's name plus a plain sentence about what it can reach ("Reads and writes in Tilbud"), never a protocol name or an endpoint. Tools an administrator has pinned are shown at reduced opacity with a `disabled` switch and the reason in the same place the description would be — visible, so the user understands the boundary rather than wondering why it will not move. A private session shows only the tools the person has themselves.

**Where finished files go.** Sessions produce files, and the question people actually have is "who will be able to see this when it is done?" So the choice is a stack of destinations, each with that answer written out:

- **Nowhere — files stay in the session.** The default. You download what you need; nothing leaves Troupe on its own.
- **The team folder** (or, for a private session, **your own folder**).
- **A tool that accepts writes** — SharePoint — Tilbud, and so on. This option only appears when such a tool exists for that owner, and it is disabled with an explanation when the matching tool was switched off above: "Turn this tool on above to write results there." Two controls that depend on each other must say so; silently hiding the option teaches nothing.

All three are changeable later from the session's own settings, with the same words.

---

## 7. Several people in one session

- One ordered stream. Everyone sees the same events in the same order. There are no optimistic local inserts that can reorder on reconnect; a message the user sends renders as **Queued** until the server echoes it back.
- Others' messages are attributed with initials, name, and person colour on a left edge. Your own messages are neutral.
- Presence in the header: up to three avatar rings, then "+n", plus a plain sentence ("Mette, Jonas and you are here"). Your own ring is dashed.
- Role is stated in words in the session subheader ("you are a collaborator"), never inferred from which buttons are missing.
- Anyone with the right role can answer an approval. The panel says so: "Mette and Jonas can answer this too. The first answer counts." Saying it up front is what makes a decision landing under your hands feel like the system working rather than a glitch.

---

## 8. Sleeping and read-only sessions

**Dormant.** Opening a sleeping session must read like opening a document. The content is fully there — conversation, tasks, files, history — at full contrast, not greyed out. A violet banner at the top says the session is asleep and that reading does not wake it. In place of the composer sits a panel that explains, in the user's terms, what sleeping means: it stopped on its own, it costs nothing, everything is still here, sending wakes it, and waking takes about twenty seconds. The button is **Wake and send** — it names the consequence rather than hiding it. While waking, an honest indeterminate bar and the sentence "Waking the session. This usually takes twenty seconds." No fake percentage.

**Read only.** A grey banner says so: "You can read this session but not add to it." The composer is *removed*, not disabled — a disabled box invites clicking at it. (Who removed the access and when, and a way to ask for it again, are not built.) Approval buttons are absent for the same reason.

**Erased.** Not a session screen at all. The row is gone from home; a direct link returns a plain page: what was erased, by whom, when, and that it cannot be restored.

---

## 9. Empty, loading, error, disconnected

- **No sessions yet** — teaches what a session is in one sentence, then offers one action. It does not apologise.
- **History loading** — three pulsing bars at the widths real lines would have, plus a sentence about what is coming and in what order ("The newest part arrives first"). Container is `aria-busy="true"`.
- **Connection dropped** — an `offline` bar at the top of the session, saying the connection is lost and being tried again (a countdown and "Try now" are on the plane-offline banner only). Crucially it says what is true: the work carries on, nothing sent is lost, and anything typed now is sent on reconnect. The stream stays on screen — it is history, not a live view that has gone stale.
- **Platform unreachable** — an `error` banner. Running sessions keep streaming; starting a new one is impossible and the Start button is genuinely disabled with the reason in text beside it, not only in a tooltip.

`offline` and `error` are separate tokens because the situations differ in what the user can do: wait, versus tell someone.

---

## 10. Accessibility

Non-negotiable, because people use this all day.

- **Contrast** — body text ≥ 4.5:1 in both themes; `text.muted` is the floor at 4.9:1. Every status foreground clears 4.5:1 on its own background. Focus ring clears 3:1 on every surface it can appear on.
- **Focus** — a 2px `border.focus` ring with 2px offset on `:focus-visible`, never removed. The approval's Allow button is the first focusable element inside the panel; DOM order is reading order everywhere.
- **Keyboard** — everything reachable and operable. `A` / `D` answer an open approval when focus is not in a text field. No keyboard trap, no custom focus stealing — an arriving stream event must never move focus.
- **Status by more than colour** — every status has a word next to its dot; diffs carry `+`/`−`; the in-progress task has a glyph; queued messages are labelled "Queued".
- **Live regions** — streaming agent output is `aria-live="polite"`; an approval answered by someone else is `aria-live="assertive"` because what is under the user's finger changed. Nothing else announces; a busy session would otherwise be unusable with a screen reader.
- **Motion** — `prefers-reduced-motion: reduce` collapses all durations to ~0 and replaces pulsing dots with static ones. No animation carries information on its own.
- **Targets** — 44px minimum for anything tappable, approvals included.
- **380px** — the hard floor. No horizontal page scroll; only diff and command blocks scroll sideways, inside themselves.
- **A phone** (<720px) gives the conversation the screen. The rail is not drawn: a top bar one line high (at most 56px) holds the mark, the screen's name and a menu, which carries the "waiting for you" count in the reserved colour and opens the rail's list as a full-height sheet, who you are and Sign out at its foot. No bottom tab bar: one pattern. A session's head is one line (back, title, status, the scratchpad while it has a document, ⋯; the title takes the width left, to an ellipsis; the fold gives way to `/detail`, and Invite and Copy link, which have no room, are the first two actions under the session card's Name row in the backstage), the goal under it only while there is one, the composer at the foot growing to 40% of the visible height and kept above the keyboard (`100dvh`, `interactive-widget=resizes-content`); the transcript keeps at least 60% of the screen. The backstage and the scratchpad are sheets from ⋯, one at a time; the sessions list keeps the search, a Filter button (counting the filters set) and Start in its head, the filters in a sheet from it; the palette and dialogs fill the width inside 16px gutters; every control is 44px tall.
- **Language** — `lang` must be set correctly per document; Danish and English text may sit in the same stream, so mark message-level language when it is known.

---

## 11. Copy

Plain language, sentence case, active verbs. Name things the way the reader does. Never the words pod, namespace, worker, ordinal, container, cluster.

**One action, one word, everywhere.** The button says Allow; the record says Allowed; the audit line says "Allowed by Mette Sørensen". Deny → Denied. Wake → Waking → Awake. Queue → Queued. Never "approve" in one place and "allow" in another.

| Don't | Do |
|---|---|
| "Permission required: fs.write" | "Change a file?" |
| "Execute shell command on worker pod" | "Run a command? … It runs on the platform, not on your computer." |
| "Session hibernated (idle timeout)" | "This session is asleep. Reading it does not wake it." |
| "403 Forbidden" | "You can read this session but not add to it. Lars Vestergaard removed your access on 4 March." |
| "WebSocket disconnected" | "Connection lost. Trying again." |
| "No data" | "No sessions yet." + what a session is + one button |
| "Are you sure?" | Say the consequence: "Allow every file change for this session" |
| "Replay failed: corrupt event at seq 412" | "The agent could not start from this session's log: … Wake it anyway" (it skips what it cannot read), and in the transcript "An event from 14:02 could not be read and was skipped" |

**"Private" means a sealed session and nothing else.** A session on a team's profile that only its owner and the people they invite can open is started with the tick "Only me, until I invite people" and marked "only you" in the list and the head.

**How long a session lasts is Throwaway, Normal or Persistent.** A throwaway one is marked "throwaway · goes in 18 h" in the list, and under its head a line in the queued amber says when it goes and offers *Erase now* (asked once more) and *Keep it*, which makes it normal; a persistent one is marked "persistent"; a normal one is marked nothing. The backstage's session card says "Make it throwaway", "Make it normal", "Make it persistent". Never "Kept" for persistent: Kept is the pin's mark, and keeping a session at the top is the list's order and nothing else.

**A session that read what must not leave it is sensitive.** The word is *sensitive*, in the list beside its other marks and as a tag in the head, its title saying since when and by what ("Sensitive since 10:14: mcp.ehr.lookup read from it; nothing clears it"); under the head one line says it whole, in the read-only colours, never the reserved colour: nothing waits on it. The backstage's session card says "Make it sensitive" to its owner, and once it is, says since when and by what with nothing to press, asked once more because nothing clears it, and the new-session screen has a *Sensitive* switch. A call its rule refused is drawn as refused, not failed, the harness's sentence in its body. A share its profile holds for a team administrator says it waits; one it refuses says why, naming who reads the session now. Never "classified", "confidential" or a padlock.

**Who reads an artifact is its readers; changing them is its Access.** An artifact's audience is a set, and the screens say it as the people who read it: "Read by the Clinics and Billing teams, 3 people and a view link", "Read by nobody but its owner", one phrase from the client (`artifactAccessWords`), never "visibility", "audience" or "scope". The organisation is "The whole organisation", a switch beside the teams; a team is "The core team", a checkbox. The tab and the console's section are **Access** and **Who reads it**, the one button **Save who reads it**, and what it did says "Saved: added the billing team and Gil". A new version at the gate says "It keeps who reads the artifact" and asks nothing. Whose it is stays its own word, owner, and readers never imply it. Never "profile's people": sharing by profile is gone.

**A proposal is asked as its question.** What the harness offers a session's owner (troupe #1208) is a `proposal` in the protocol and never a noun on the screen: the card's headline is the question ("Rerun this report every week?"), its buttons Turn on, Not now and Never for this report, and the line after it says what was done ("You turned on a rerun of “Weekly numbers”, every Monday at 06:00 UTC."). It wears an offer's cyan edge, never the reserved colour: nothing waits on it.

Errors say what happened and what to do next. Empty screens invite. Waiting times are given as honest ranges ("about twenty seconds"), never as fake progress.

---

## 12. What a developer must not do

- Don't add a colour. If a state needs one, it needs a semantic token first.
- **Don't use the reserved colour for anything but "waiting for you."** Not for another state, a highlight or a warning. Afterglow's brand (the mask's lit half, links, the current nav item) is its only other use (§0).
- Don't put an approval in a modal, dim the page behind it, or block scrolling.
- Don't animate an approval's arrival with anything a re-render would restart badly. Every animation must be idempotent: a server-driven DOM replacement can restart it at any moment, and that has to look fine.
- Don't hold state the reconnect can't rebuild. The server is the source of truth for the stream, the task list, the file list, and approval status.
- Don't insert a message optimistically into the stream. Render it as Queued until the server echoes it.
- Don't grey out a dormant session's content, and don't leave a disabled composer on a read-only session — remove it and explain.
- Don't use `text.muted` as the only carrier of any meaning, and don't use colour alone for any status.
- Don't ship soft grey drop shadows or gradient decoration.
- Don't size a control to its English label. Danish is longer.
- Don't move focus when a stream event arrives.
- Don't render markdown as preformatted text, or a diff as a coloured blob — hunks are structured data and the design renders them.
- Don't invent another shadow. There is one raise, one sheet, one overlay, one footlight, and the flat block of `--bg-shadow` under a tile or a filled button (§0).

---

## Decisions

Things that were genuinely arguable, and the call made. Where a section above already gives the reason, the decision names the section.

1. **Kept the technical-theatre palette, and reserved one colour** (§1). Extending the existing document keeps the platform recognisable; reserving one hue, at token level (amber first, pink in Afterglow), for "stopped, waiting for a person" is the single change that makes approvals work in a list of thirty sessions on a phone. Everything else in the palette went quieter to pay for it.

2. **Dark is the default mode, and "follow my system" is the default answer.** Light and dark are both first-class and generated from the same tokens, but a tool people sit in all day watching output stream defaults dark when the system has no opinion. The header toggle this once was is now in **Appearance**, with the theme: four themes are two questions, not one switch ([THEMES.md](themes/THEMES.md)).

3. **The agent tree is demoted** (§4): the most technically interesting surface and, for consultants and project managers, the least actionable. If people turn out to decide anything from it, promote it; the brief's audience says otherwise.

4. **No modal for approvals** (§6). A modal guarantees you see it and guarantees you resent it by the fortieth time; you usually need to scroll up to decide.

5. **"Allow for this session" is the weakest of the three buttons** (§6), because it is the one people regret.

6. **Someone else answering first transforms the panel in place** (§6), so nobody wonders whether they pressed something.

7. **Queued, not optimistic** (§7). Slightly less magical, correct across a reconnect, and honest about the ordered stream that makes several people in one session work.

8. **Dormant is violet, not grey** (§2): grey means broken or disabled; sleeping is healthy and free.

9. **Denied is not red-as-error** (§2): denial is the product working.

10. **Wrapping flex tracks instead of breakpoint-switched layouts** (§4). A layout that depends on measured width goes wrong at the sizes nobody tried. The theme files' breakpoints describe intent, for what genuinely needs a media query; most things do not.

11. **Tool activity collapsed by default** (§4): expanded, hundreds of calls make the product look busy and the conversation unreadable.

12. **Both `status.error` and `status.offline` exist** (§9): the user's next action differs, so the token does too.

13. **One example file, six surfaces, a demo state switcher.** Rather than six disconnected mockups, `example.dc.html` carries an honest mock bar ("Mock — nothing here is live") and a demo-state row on the session screen, to move between streaming, both approval kinds, the answered-by-someone-else moment, asleep and read only without reloading.

14. **Private is an owner, not a flag** (§6a): one question with one answer, and private first makes the cautious choice the easy one. Its colour is a cool slate close to the chrome: private is ordinary, not alarming.

15. **Tools start on, and the user subtracts** (§6a). The admin has already decided what a team may reach, so a configuration screen becomes a ten-second review; a pinned tool is shown disabled with its reason, because an invisible boundary is one you learn about by being surprised.

16. **The output choice is phrased as an audience, not a path** (§6a), and a destination whose tool is off is disabled with a reason rather than gone.

17. **Delivered as `example.dc.html` rather than `example.html`.** This project builds designs as single self-contained Design Component files: one file, no build step, and no request to another host (the fonts are the app's own stack, drawn from what is installed), as the brief asked, under that extension. Tokens are CSS custom properties generated from a theme file at the top of the file; every value in the stylesheet references a token.
