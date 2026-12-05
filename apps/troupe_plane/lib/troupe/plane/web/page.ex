defmodule Troupe.Plane.Web.Page do
  @moduledoc """
  The shell the plane's own pages are poured into, and the one stylesheet they share.

  `/` welcomes a person to this plane, gives them its doors and says how to sign in to it
  from a terminal, and on a plane deployed without the console `/admin` says how it is
  administered.
  They are the documents a person can read before they have an account, so they wear one
  bar, one footer and one look, and none is allowed a look of its own.

  ## The look

  The public homepage's (`homepage/` at the repository root): the dark void, cream type,
  square corners, hairlines, one hard flat shadow, and the mask lit from the right. Its
  rules are `clients/gui/docs/design/DESIGN.md` §0 and §12; no glow, no gradient, no
  cards in a grid.

  **Every value is a token.** `/static/themes.css` is the homepage's own file, which
  `pnpm tokens` in `clients/gui` writes into this app's static files too: the structure
  and all four themes in both modes. Nothing here names a colour, a font size or a length;
  the two breakpoints are the one exception, because a media query cannot read a custom
  property, and `front_page_assets_test.exs` fails when either stops matching its
  `--bp-*` token.

  **The theme is the reader's.** Afterglow is the default; the lighting board in the bar
  is plain radio inputs that `themes.css` reads with `:has()`, so switching needs no
  script and moves nothing on the page. `/static/theme.js`, the plane's one script,
  only remembers the choice from one page to the next.

  **The reserved colour is not spent here.** Each theme keeps one hue for *stopped, a
  person must decide*; none of these pages draws an approval, so none uses it, and links
  are drawn with `--home-link`, which is the text's colour wherever a theme's link colour
  is the reserved one.

  **Nothing from another host.** The fonts are the homepage's, served from
  `/static/fonts/` with their licences, so these pages render whole on a network that
  reaches the plane and nothing else.
  """

  alias Troupe.Plane.Build
  alias Troupe.Protocol

  # Where the endpoint mounts the generated stylesheet, the fonts, the script and the
  # brand's own files: `Plug.Static` paths off the root, because a person who cannot sign
  # in still has to be able to read these pages.
  @static "/static"
  @brand "/static/brand"

  @themes [
    {"afterglow", "Afterglow"},
    {"signal", "Signal"},
    {"footlight", "Footlight"},
    {"limelight", "Limelight"}
  ]

  @doc "The brand's static prefix, for a page that needs to name an asset itself."
  @spec brand() :: String.t()
  def brand, do: @brand

  @doc """
  A complete document.

  `:title` and `:description` are the page's own. `:url` is this plane's base URL, which
  makes the `og:image` absolute; without one there is no `og:image`. `:nav` is `:index` or
  `:none` and says whether the bar's "This plane" is the page you are on. `:docs_url` adds
  the documentation to the bar where the deployment has one.
  """
  @spec render(keyword()) :: String.t()
  def render(opts) do
    title = Keyword.fetch!(opts, :title)
    description = Keyword.fetch!(opts, :description)
    url = Keyword.get(opts, :url)
    nav = Keyword.get(opts, :nav, :none)
    docs_url = Keyword.get(opts, :docs_url)
    og_description = Keyword.get(opts, :og_description, description)
    body = Keyword.fetch!(opts, :body)

    """
    <!DOCTYPE html>
    <html lang="en">
    <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <meta name="color-scheme" content="dark light">
    <title>#{e(title)}</title>
    <meta name="description" content="#{e(description)}">
    <meta property="og:title" content="#{e(title)}">
    <meta property="og:description" content="#{e(og_description)}">
    #{og_image(url)}
    <link rel="icon" href="#{@brand}/favicon.svg" type="image/svg+xml">
    <link rel="icon" href="#{@brand}/favicon.ico" sizes="16x16 32x32 48x48">
    <link rel="apple-touch-icon" href="#{@brand}/apple-touch-icon.png">
    <link rel="preload" href="#{@static}/fonts/figtree-latin-900-normal.woff2" as="font" type="font/woff2" crossorigin>
    <link rel="stylesheet" href="#{@static}/themes.css">
    <style>#{css()}</style>
    </head>
    <body>

    #{defs()}

    #{bar(nav, docs_url)}
    <script src="#{@static}/theme.js"></script>

    <main>
    #{body}
    </main>

    #{footer()}
    </body>
    </html>
    """
  end

  defp og_image(nil), do: ""

  defp og_image(url),
    do: ~s(<meta property="og:image" content="#{e(url)}#{@brand}/mask.png">)

  # -- the masks ---------------------------------------------------------------

  # The homepage's symbols, as `homepage/index.html` defines them: the mask lit from the
  # right (large with its seam, small without), the hollow mask a pod is drawn with, and
  # the two arrowheads the drawing on `/` uses. `front_page_assets_test.exs` compares them
  # with the homepage's, so the brand is drawn one way on both.
  @doc false
  @spec defs() :: String.t()
  def defs do
    """
    <svg class="defs" aria-hidden="true" focusable="false">
      <defs>
        <clipPath id="lit-half"><rect x="24" y="0" width="24" height="48"/></clipPath>
        <symbol id="mask-lg" viewBox="0 0 48 48">
          <path d="M9 15 Q9 7 24 7 Q39 7 39 15 L39 25 Q39 35 24 43 Q9 35 9 25 Z" fill="var(--mark-lit, currentColor)" clip-path="url(#lit-half)"/>
          <path class="m-rim" d="M9 15 Q9 7 24 7 Q39 7 39 15 L39 25 Q39 35 24 43 Q9 35 9 25 Z" fill="none" stroke="currentColor" stroke-linejoin="round"/>
          <path class="m-seam" d="M24 8 L24 42" stroke="currentColor"/>
          <path d="M15.5 21 Q19 18.4 22.5 21 Q19 23.6 15.5 21 Z" fill="currentColor"/>
          <path d="M25.5 21 Q29 18.4 32.5 21 Q29 23.6 25.5 21 Z" fill="var(--mark-cut, var(--bg-canvas))"/>
        </symbol>
        <symbol id="mask-sm" viewBox="0 0 48 48">
          <path d="M9 15 Q9 7 24 7 Q39 7 39 15 L39 25 Q39 35 24 43 Q9 35 9 25 Z" fill="var(--mark-lit, currentColor)" clip-path="url(#lit-half)"/>
          <path class="m-rim" d="M9 15 Q9 7 24 7 Q39 7 39 15 L39 25 Q39 35 24 43 Q9 35 9 25 Z" fill="none" stroke="currentColor" stroke-linejoin="round"/>
          <path d="M15.5 21 Q19 18.4 22.5 21 Q19 23.6 15.5 21 Z" fill="currentColor"/>
          <path d="M25.5 21 Q29 18.4 32.5 21 Q29 23.6 25.5 21 Z" fill="var(--mark-cut, var(--bg-canvas))"/>
        </symbol>
        <symbol id="mask-hollow" viewBox="0 0 48 48">
          <path class="m-rim" d="M9 15 Q9 7 24 7 Q39 7 39 15 L39 25 Q39 35 24 43 Q9 35 9 25 Z" fill="none" stroke="currentColor" stroke-linejoin="round"/>
          <path d="M15.5 21 Q19 18.4 22.5 21 Q19 23.6 15.5 21 Z" fill="currentColor"/>
          <path d="M25.5 21 Q29 18.4 32.5 21 Q29 23.6 25.5 21 Z" fill="currentColor"/>
        </symbol>
        <marker id="arrow" viewBox="0 0 8 8" refX="7" refY="4" markerWidth="8" markerHeight="8" orient="auto-start-reverse"><path d="M0 0 L8 4 L0 8 Z" class="f-line"/></marker>
        <marker id="arrow-run" viewBox="0 0 8 8" refX="7" refY="4" markerWidth="10" markerHeight="10" orient="auto-start-reverse"><path d="M0 0 L8 4 L0 8 Z" class="f-run"/></marker>
      </defs>
    </svg>
    """
  end

  # -- the bar -------------------------------------------------------------------

  # The lockup, the plane's own pages, and the lighting board: four masks, each drawn in
  # its own theme (`data-theme` on the tile), and the mode. With no mode chosen the page
  # follows the system.
  defp bar(nav, docs_url) do
    """
    <header class="bar wrap">
      <div class="bar-left">
        <a class="lockup" href="/"><svg class="mark" aria-hidden="true"><use href="#mask-sm"/></svg><span class="wordmark">troupe</span></a>
        <nav class="doors-top" aria-label="This plane">
          #{nav_item(nav == :index, "/", "This plane")}
          <a href="/#sign-in">Sign in</a>
          #{docs_item(docs_url)}
        </nav>
      </div>
      <div class="board">
        <fieldset class="lights">
          <legend class="vh">Theme</legend>
          #{Enum.map_join(@themes, "\n      ", &light/1)}
        </fieldset>
        <fieldset class="mode">
          <legend class="vh">Mode</legend>
          <input class="vh" type="radio" name="mode" id="mode-dark" value="dark">
          <label for="mode-dark">Dark</label>
          <input class="vh" type="radio" name="mode" id="mode-light" value="light">
          <label for="mode-light">Light</label>
        </fieldset>
      </div>
    </header>
    """
  end

  defp light({id, name}) do
    checked = if id == "afterglow", do: " checked", else: ""

    ~s(<input class="vh" type="radio" name="theme" id="theme-#{id}" value="#{id}"#{checked}>) <>
      ~s(<label for="theme-#{id}"><span class="tile" data-theme="#{id}"><svg aria-hidden="true"><use href="#mask-sm"/></svg></span><span class="name">#{name}</span></label>)
  end

  defp nav_item(true, _href, label), do: ~s(<span aria-current="page">#{e(label)}</span>)
  defp nav_item(false, href, label), do: ~s(<a href="#{e(href)}">#{e(label)}</a>)

  defp docs_item(nil), do: ""
  defp docs_item(docs_url), do: ~s(<a href="#{e(docs_url)}">Documentation</a>)

  defp footer do
    """
    <footer class="foot wrap">
      <span>protocol #{e(Protocol.version())}</span>
      <span>plane #{e(Build.label())}</span>
      <span>Figtree, DM Mono and VT323, under the SIL Open Font License: <a href="#{@static}/fonts/figtree-OFL.txt">Figtree</a> <a href="#{@static}/fonts/dm-mono-OFL.txt">DM Mono</a> <a href="#{@static}/fonts/vt323-OFL.txt">VT323</a></span>
    </footer>
    """
  end

  # -- helpers shared by the pages -------------------------------------------------

  @doc "HTML-escape a value for interpolation into a document."
  @spec e(term()) :: String.t()
  def e(value), do: value |> to_string() |> Plug.HTML.html_escape()

  @doc "A command, escaped, in the homepage's command box."
  @spec pre(String.t()) :: String.t()
  def pre(text), do: ~s(<pre class="cmd"><code>#{e(text)}</code></pre>)

  @doc """
  One door.

  `:primary` is the door most people want: the page's one filled block, in the machine's
  colour, with the one hard shadow. Every other door is a hairline.
  """
  @spec door(String.t(), String.t(), String.t(), keyword()) :: String.t()
  def door(href, title, what, opts \\ []) do
    class = if Keyword.get(opts, :primary, false), do: "door door-primary", else: "door"

    """
    <a class="#{class}" href="#{e(href)}">
      <span class="door-title">#{e(title)}</span>
      <span class="door-path"><code>#{e(href)}</code></span>
      <span class="door-what">#{e(what)}</span>
    </a>
    """
  end

  @doc "One of the numbered steps. `body` is already-built HTML."
  @spec step(String.t(), String.t(), String.t()) :: String.t()
  def step(ordinal, heading, body) do
    """
    <li class="step">
      <p class="step-n">#{e(ordinal)}</p>
      <h3>#{e(heading)}</h3>
      #{body}
    </li>
    """
  end

  # -- the stylesheet ---------------------------------------------------------------

  @doc false
  @spec css() :: String.t()
  def css do
    """
    @font-face { font-family: 'Figtree'; font-weight: 400; font-display: swap; src: url(#{@static}/fonts/figtree-latin-400-normal.woff2) format('woff2'); }
    @font-face { font-family: 'Figtree'; font-weight: 600; font-display: swap; src: url(#{@static}/fonts/figtree-latin-600-normal.woff2) format('woff2'); }
    @font-face { font-family: 'Figtree'; font-weight: 800; font-display: swap; src: url(#{@static}/fonts/figtree-latin-800-normal.woff2) format('woff2'); }
    @font-face { font-family: 'Figtree'; font-weight: 900; font-display: swap; src: url(#{@static}/fonts/figtree-latin-900-normal.woff2) format('woff2'); }
    @font-face { font-family: 'DM Mono'; font-weight: 400; font-display: swap; src: url(#{@static}/fonts/dm-mono-latin-400-normal.woff2) format('woff2'); }
    @font-face { font-family: 'DM Mono'; font-weight: 500; font-display: swap; src: url(#{@static}/fonts/dm-mono-latin-500-normal.woff2) format('woff2'); }
    @font-face { font-family: 'VT323'; font-weight: 400; font-display: swap; src: url(#{@static}/fonts/vt323-latin-400-normal.woff2) format('woff2'); }

    * { box-sizing: border-box; }
    html, body { margin: 0; }
    body {
      background: var(--bg-canvas);
      color: var(--text-body);
      font: var(--t-body);
      overflow-x: hidden;
      -webkit-text-size-adjust: 100%;
    }
    code { font: var(--t-code); color: var(--text-primary); }
    h1, h2, h3, p, ol, ul, figure { margin: 0; padding: 0; }
    ol, ul { list-style: none; }

    a { color: var(--home-link); text-decoration: underline; text-decoration-thickness: var(--bw-hairline); text-underline-offset: var(--space-half); }
    a:hover { color: var(--home-link-hover); text-decoration-thickness: var(--bw-edge); }
    :focus-visible { outline: var(--bw-focus) solid var(--focus); outline-offset: var(--space-half); }

    .vh { position: absolute; width: var(--space-px); height: var(--space-px); margin: 0; padding: 0; overflow: hidden; clip: rect(0 0 0 0); white-space: nowrap; border: 0; }
    .defs { position: absolute; width: 0; height: 0; overflow: hidden; }
    .wrap { padding-left: var(--space-9); padding-right: var(--space-9); }

    .label {
      font: var(--t-screen);
      letter-spacing: var(--tracking-screen);
      text-transform: uppercase;
      color: var(--frame-accent);
    }
    .tag {
      display: inline-block;
      font: var(--t-micro);
      letter-spacing: var(--tracking-micro);
      text-transform: uppercase;
      color: var(--queued-fg);
      border: var(--bw-hairline) solid var(--queued-bd);
      padding: var(--space-half) var(--space-2);
    }

    /* The mask's strokes, at the weight the design gives each size. */
    #mask-lg .m-rim { stroke-width: var(--mark-stroke-lg); }
    #mask-lg .m-seam { stroke-width: var(--mark-stroke-seam); }
    #mask-sm .m-rim { stroke-width: var(--mark-stroke-sm); }
    #mask-hollow .m-rim { stroke-width: var(--mark-stroke-md); }

    /* -- the bar: the lockup, the plane's pages, the lighting board ------------------ */
    .bar {
      display: flex;
      flex-wrap: wrap;
      align-items: center;
      justify-content: space-between;
      gap: var(--space-2) var(--space-6);
      min-height: var(--composer-min-height);
      padding-top: var(--space-2);
      padding-bottom: var(--space-2);
      border-bottom: var(--bw-hairline) solid var(--border-hairline);
    }
    .bar-left { display: flex; flex-wrap: wrap; align-items: center; gap: var(--space-2) var(--space-6); }
    .lockup { display: inline-flex; align-items: center; gap: var(--space-2); text-decoration: none; color: var(--text-primary); }
    .lockup:hover { color: var(--text-primary); }
    .mark { display: block; width: var(--avatar-sm); height: var(--avatar-sm); }
    .wordmark { font: var(--t-wordmark); letter-spacing: var(--tracking-wordmark); }
    .doors-top { display: flex; flex-wrap: wrap; gap: var(--space-1) var(--space-6); font: var(--t-ui-small); }
    .doors-top [aria-current="page"] { color: var(--text-primary); }
    .board { display: flex; align-items: center; gap: var(--space-5); }
    fieldset { border: 0; margin: 0; padding: 0; min-width: 0; display: flex; align-items: center; }
    .lights { gap: var(--space-1); padding-right: var(--space-5); border-right: var(--bw-hairline) solid var(--border-hairline); }
    .lights label, .mode label {
      display: flex;
      align-items: center;
      gap: var(--space-2);
      padding: var(--space-1) var(--space-2);
      font: var(--t-micro);
      letter-spacing: var(--tracking-micro);
      text-transform: uppercase;
      color: var(--text-label);
      border-bottom: var(--bw-edge) solid transparent;
      cursor: pointer;
    }
    .tile {
      display: inline-flex;
      padding: var(--space-half);
      background: var(--bg-canvas);
      color: var(--text-primary);
      border: var(--bw-hairline) solid var(--border-strong);
    }
    .tile svg { width: var(--avatar-sm); height: var(--avatar-sm); display: block; }
    .lights input:checked + label,
    .mode input:checked + label { color: var(--text-primary); border-bottom-color: var(--text-primary); }
    .lights input:focus-visible + label,
    .mode input:focus-visible + label { outline: var(--bw-focus) solid var(--focus); outline-offset: var(--space-half); }
    .lights label:hover, .mode label:hover { color: var(--text-primary); }
    :root:not(:has(.mode input:checked)) label[for="mode-dark"] { border-bottom-color: var(--border-strong); }
    @media (prefers-color-scheme: light) {
      :root:not(:has(.mode input:checked)) label[for="mode-dark"] { border-bottom-color: transparent; }
      :root:not(:has(.mode input:checked)) label[for="mode-light"] { border-bottom-color: var(--border-strong); }
    }

    /* -- the house: which plane this is, and the welcome ------------------------------ */
    .house {
      display: grid;
      grid-template-columns: minmax(0, 1fr) auto;
      grid-template-areas: "label mask" "word mask" "rest mask";
      column-gap: var(--space-8);
      align-items: start;
      padding-top: var(--space-7);
      padding-bottom: var(--space-5);
    }
    .house > .label { grid-area: label; }
    .word {
      grid-area: word;
      margin-top: var(--space-3);
      font: var(--t-poster);
      letter-spacing: var(--tracking-poster);
      color: var(--text-primary);
      overflow-wrap: anywhere;
    }
    /* A long name in poster type would be a wall of letters: it takes the headline. */
    .word.long { font: var(--t-headline); letter-spacing: var(--tracking-headline); }
    .rest { grid-area: rest; }
    .url { margin-top: var(--space-4); }
    .url code { font: var(--t-command); color: var(--text-secondary); overflow-wrap: anywhere; }
    .lede { margin-top: var(--space-6); max-width: var(--measure-lede); font: var(--t-lede); color: var(--text-primary); }
    .sub { margin-top: var(--space-4); max-width: var(--measure-narrow); color: var(--text-body); }
    .caveats {
      display: flex;
      flex-wrap: wrap;
      align-items: center;
      gap: var(--space-2) var(--space-4);
      margin-top: var(--space-5);
      font: var(--t-ui-small);
      color: var(--text-secondary);
    }
    /* The mask at monument size, lit from the right, its lit half cream. */
    .mask-big {
      grid-area: mask;
      width: var(--mark-monument);
      height: auto;
      overflow: visible;
      color: var(--text-primary);
      --mark-lit: var(--text-primary);
    }

    /* -- acts: one idea each, then air ------------------------------------------------- */
    .act { padding-top: var(--space-10); }
    .act > .label { margin-bottom: var(--space-5); }
    .headline { font: var(--t-headline); letter-spacing: var(--tracking-headline); color: var(--text-primary); max-width: var(--measure-claim); }
    .act h2.title, .diagram h2 { font: var(--t-title); letter-spacing: var(--tracking-title); color: var(--text-primary); }
    .body-lede { margin-top: var(--space-5); font: var(--t-lede); max-width: var(--measure-narrow); }
    .more { margin-top: var(--space-6); font: var(--t-ui-small); color: var(--text-secondary); }
    .note { margin-top: var(--space-5); font: var(--t-ui-small); color: var(--text-secondary); max-width: var(--measure-narrow); }
    .plain p + p { margin-top: var(--space-4); }
    .plain p { max-width: var(--measure-narrow); }

    /* -- the doors: hairlines, and the one filled block -------------------------------- */
    .doors {
      display: grid;
      grid-auto-flow: column;
      grid-auto-columns: minmax(0, 1fr);
      gap: var(--space-5);
    }
    .door {
      display: flex;
      flex-direction: column;
      gap: var(--space-2);
      min-height: var(--touch-target);
      padding: var(--space-5);
      text-decoration: none;
      color: var(--text-body);
      border: var(--bw-hairline) solid var(--border-strong);
    }
    .door:hover { color: var(--text-body); border-color: var(--text-primary); text-decoration: none; }
    .door-title { font: var(--t-heading); letter-spacing: var(--tracking-heading); color: var(--text-primary); }
    .door-path code { font: var(--t-code-small); color: var(--text-muted); overflow-wrap: anywhere; }
    .door-what { font: var(--t-ui-small); color: var(--text-secondary); }
    /* The screen's one filled block, in the machine's cyan (DESIGN.md section 0). */
    .door-primary { background: var(--running-solid); border-color: var(--running-solid); box-shadow: var(--space-1) var(--space-1) 0 var(--bg-shadow); }
    .door-primary:hover { border-color: var(--running-solid); }
    .door-primary .door-title, .door-primary .door-path code, .door-primary .door-what { color: var(--text-inverse); }

    /* -- the drawing --------------------------------------------------------------------- */
    .diagram > p { margin-top: var(--space-2); font: var(--t-lede); max-width: var(--measure-narrow); }
    .diagram .scroll { margin-top: var(--space-6); overflow-x: auto; }
    .diagram .link { margin-top: var(--space-4); font: var(--t-ui); }
    .dg { display: block; width: 100%; height: auto; min-width: var(--diagram-min-width); }
    .dg text { white-space: pre; }
    .dg .d-micro { font: var(--t-micro); letter-spacing: var(--tracking-micro); fill: var(--text-label); }
    .dg .d-code { font: var(--t-code-small); fill: var(--text-body); }
    .dg .d-head { font: var(--t-heading); letter-spacing: var(--tracking-heading); fill: var(--text-primary); }
    .dg .d-note { font: var(--t-note); fill: var(--text-secondary); }
    .dg .f-pri { fill: var(--text-primary); }
    .dg .f-sec { fill: var(--text-secondary); }
    .dg .f-run, .defs .f-run { fill: var(--running-fg); }
    .dg .f-local { fill: var(--local-fg); }
    .defs .f-line { fill: var(--border-strong); }
    .dg .run { color: var(--running-fg); }
    .dg .dorm { color: var(--dormant-fg); }
    .dg [class^="s-"] { stroke-width: var(--bw-hairline); }
    .dg .s-panel { fill: var(--bg-panel); stroke: var(--border-strong); }
    .dg .s-line { fill: none; stroke: var(--border-strong); }
    .dg .s-dash-line { fill: none; stroke: var(--border-strong); stroke-dasharray: var(--stroke-dash); }
    .dg .s-frame { fill: none; stroke: var(--border-strong); stroke-dasharray: var(--stroke-dash); }
    .dg .s-session { fill: none; stroke: var(--running-solid); stroke-width: var(--bw-edge); }
    .dg .s-localmark { fill: var(--local-fg); }
    .dg .s-asleep { fill: none; stroke: var(--dormant-bd); stroke-dasharray: var(--stroke-dash); }
    .dg .s-ring { fill: none; stroke: var(--text-primary); stroke-width: var(--bw-hairline); }

    /* -- the sign-in steps: three columns ruled by hairlines ---------------------------- */
    .steps { display: grid; grid-template-columns: repeat(3, minmax(0, 1fr)); border-top: var(--bw-hairline) solid var(--border-hairline); }
    .step { min-width: 0; padding: var(--space-6) var(--space-6) 0 0; display: flex; flex-direction: column; gap: var(--space-3); }
    .step + .step { padding-left: var(--space-6); border-left: var(--bw-hairline) solid var(--border-hairline); }
    .step-n { font: var(--t-micro); letter-spacing: var(--tracking-micro); text-transform: uppercase; color: var(--text-label); }
    .step h3 { font: var(--t-title); letter-spacing: var(--tracking-title); color: var(--text-primary); }
    .step p { font: var(--t-ui-small); color: var(--text-secondary); max-width: var(--measure-narrow); }
    .cmd {
      margin: 0;
      padding: var(--space-3) var(--space-4);
      background: var(--bg-sunken);
      border: var(--bw-hairline) solid var(--border-hairline);
      overflow-x: auto;
    }
    .cmd code { font: var(--t-code); color: var(--text-primary); white-space: pre-wrap; overflow-wrap: anywhere; }

    /* -- the ghost light, and the foot -------------------------------------------------- */
    .coda { padding-bottom: var(--space-10); }
    .ghost { display: flex; align-items: center; gap: var(--space-4); font: var(--t-lede); color: var(--text-body); max-width: var(--measure-narrow); }
    .ghost svg { flex: none; width: var(--avatar-lg); height: var(--avatar-lg); color: var(--text-primary); --mark-lit: var(--text-primary); }
    .foot {
      display: flex;
      flex-wrap: wrap;
      gap: var(--space-2) var(--space-6);
      padding-top: var(--space-5);
      padding-bottom: var(--space-7);
      border-top: var(--bw-hairline) solid var(--border-hairline);
      font: var(--t-ui-small);
      color: var(--text-secondary);
    }
    .foot span { display: flex; flex-wrap: wrap; gap: var(--space-1) var(--space-3); }

    /* DM Mono joins fi and fl; a command or a path is read letter by letter. Last, because
       every `font` shorthand above resets it. */
    pre, code, .cmd code, .url code, .door-path code { font-variant-ligatures: none; }

    /* -- narrower: breakpoint.lg (--bp-lg), then breakpoint.md (--bp-md) ----------------- */
    @media (max-width: 1040px) {
      .wrap { padding-left: var(--space-6); padding-right: var(--space-6); }
      .doors { grid-auto-flow: row; grid-template-columns: repeat(2, minmax(0, 1fr)); }
      .steps { grid-template-columns: minmax(0, 1fr); }
      .step { padding-right: 0; }
      .step + .step { padding-left: 0; border-left: 0; border-top: var(--bw-hairline) solid var(--border-hairline); margin-top: var(--space-6); }
    }
    @media (max-width: 720px) {
      .wrap { padding-left: var(--space-4); padding-right: var(--space-4); }
      .house { grid-template-areas: "label mask" "word mask" "rest rest"; column-gap: var(--space-4); padding-top: var(--space-5); }
      .mask-big { width: var(--mark-narrow); }
      .lights { padding-right: var(--space-3); }
      .lights .name { position: absolute; width: var(--space-px); height: var(--space-px); overflow: hidden; clip: rect(0 0 0 0); white-space: nowrap; }
      .lights label { padding: var(--space-1); }
      .board { gap: var(--space-3); }
      .doors { grid-template-columns: minmax(0, 1fr); }
      .act { padding-top: var(--space-9); }
    }
    """
  end
end
