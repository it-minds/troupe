---
number: 1199
title: The homepage wears the default theme with a bar that stays at the top, and says first what Troupe enforces
date: 2026-12-06
status: accepted
paths:
  - homepage/index.html
  - homepage/home.css
  - homepage/home.js
  - homepage/SOURCES.md
  - scripts/homepage.py
  - mkdocs.yml
gist: "The homepage has no theme or mode switch: it wears the default theme (Afterglow) and follows the system's light or dark; its bar (mark, Evaluate it, Docs, GitHub) sticks to the top; the lede leads with profiles the harness enforces; an act sets an agent's tool list against a profile's rules; an act on Elixir, the state machine, event sourcing and supervision; Open Graph, Twitter and JSON-LD tags, and the plane's favicons on the homepage and the docs"
---

The maintainers read the live site on 2026-12-06 and asked for a plainer bar and copy that
says sooner what Troupe adds.

- **No lighting board on the homepage.** The four tiles and the Dark/Light switch are gone
  from the bar; the page wears the default theme of `themes.css` and follows the system's
  mode, which is what a reader who never touched the board saw anyway. `themes.css` is
  unchanged and still generated with every theme, so the plane's front page keeps its
  switcher (1182). This replaces 1181's "switched by plain radio inputs" for the homepage.
- **The bar stays at the top**, on the canvas colour with a hairline under it, and names the
  documentation **Docs**, as the last door does.
- **The lede says what a profile does**: which tools and MCP servers its agents can use,
  checked by the harness on every call. The refusal reads "Refused by the harness itself",
  with the profile's name beside the rule.
- **The IT act sets the two layers side by side.** An agent's `tools:` list is enforced, but
  inside one session another agent can make the call (delegation, or a repository's own
  agent), so it routes work; a profile's `permissions` hold for every session on its pods,
  so it keeps a tool out. Sentences still trace to a source in `SOURCES.md`; the claim that
  most harnesses stop at the agent's list is the maintainers'.
- **An act on what Troupe is built on**: Elixir and the Erlang VM, the agent as a
  `gen_statem`, the log as the source of state, supervision. Each sentence comes from the
  harness's moduledoc or `architecture.md`.
- **Shared links show a card.** The homepage carries Open Graph and Twitter tags with the
  documentation's `social-card.png`, and a JSON-LD description; `scripts/homepage.py` copies
  the plane's favicons to the site root and `mkdocs.yml` points the docs at them, so no icon
  is committed twice.

Not chosen: keeping the switcher behind a menu, since nobody asked to change theme on a page
they read once. Undoing this brings back a control at the top of the page that changes
nothing a reader came for.
