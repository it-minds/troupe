defmodule Troupe.Plane.Web.Diagrams do
  @moduledoc """
  The picture on the plane's front page, as hand-authored SVG.

  ## Why they are written out rather than generated

  The documentation suite draws these in Mermaid, which is a JavaScript library that
  renders in the reader's browser. Neither of these pages may load one: the root of a
  plane should render on a network that can reach the plane and nothing else, and a
  diagram that needs a CDN is a blank rectangle on exactly the network where somebody is
  trying to work out what this host is. So each picture is laid out once, here, in
  co-ordinates — and in exchange it costs nothing to load, follows the theme, prints, and
  can be read by a screen reader.

  ## The rules a diagram here keeps

  * **No colour of its own.** Fills and strokes come from the `d-*` classes in
    `Troupe.Plane.Web.Page.css/0`, which are custom properties from `theme.css`. The only
    attribute-level colours are inside `<marker>` elements, where a class on the marker's
    path does not inherit into the referencing element's context in every engine.
  * **Text must fit the box it sits in.** There is no layout engine here; a label that
    outgrows its panel stays outgrown until somebody looks. `front_page_assets_test.exs`
    cannot measure text, so the widths below leave real margin, and any new label should
    be checked in a browser rather than estimated.
  * **Marker ids are prefixed per diagram.** Two SVGs in one document share an id space,
    and a duplicate `id` silently gives the second diagram the first one's arrowheads.
  * **Each carries a `<title>` naming what it shows**, referenced by `aria-labelledby`,
    because the caption explains the point and the title has to describe the drawing.

  The viewBox of each is 880 units wide, which with the `min-width` floor in
  `.fig-scroll` is the width its labels stop being words below.
  """

  alias Troupe.Plane.Web.Page

  @doc """
  Wrap a diagram in its panel and caption.

  The caption is already-built HTML because every one of them has emphasis and some have
  a link; it is also the only prose the picture gets, so it carries the sentence the
  drawing is making rather than describing the drawing again.
  """
  @spec figure(String.t(), String.t()) :: String.t()
  def figure(svg, caption) do
    """
    <figure class="fig">
      <div class="fig-scroll">#{svg}</div>
      <figcaption>#{caption}</figcaption>
    </figure>
    """
  end

  @doc """
  Where a session runs: you, this host, a pod, and the sealed store behind it.

  The one thing this picture exists to say is the arc over the top — the transcript goes
  from the pod to the client and *around* the plane. Everything else is scaffolding for
  that line, which is why it is the only live-coloured stroke in it.

  `:plane_label` is what the middle column is called: `/` says "this host", `/docs` says
  "the plane", because on one page it is the thing you are looking at and on the other it
  is a part being introduced.
  """
  @spec map(keyword()) :: String.t()
  def map(opts \\ []) do
    plane_label = Keyword.get(opts, :plane_label, "THE PLANE")

    """
    <svg viewBox="0 0 880 330" role="img" aria-labelledby="map-t">
      <title id="map-t">Your client signs in to the plane, the plane starts a session on a worker pod, and the transcript streams from that pod straight back to you without passing through the plane.</title>
      <defs>
        <marker id="map-a" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="7" markerHeight="7" orient="auto-start-reverse">
          <path d="M0 0 L10 5 L0 10 z" fill="var(--color-text-muted)"/>
        </marker>
        <marker id="map-live" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="6" markerHeight="6" orient="auto-start-reverse">
          <path d="M0 0 L10 5 L0 10 z" fill="var(--color-status-running-fg)"/>
        </marker>
      </defs>

      <path class="d-edge-live" marker-end="url(#map-live)" d="M112 128 V 62 Q112 46 128 46 H 746 Q762 46 762 62 V 120"/>
      <text class="d-m d-live" x="437" y="38" text-anchor="middle">your transcript — straight from the pod to you</text>

      <text class="d-m" x="20" y="118">YOU</text>
      <rect class="d-panel" x="20" y="128" width="185" height="120" rx="6"/>
      <text class="d-t" x="36" y="160">You</text>
      <text class="d-s" x="36" y="188">troupe --remote</text>
      <text class="d-s" x="36" y="210">the app, in a browser</text>

      <text class="d-m" x="350" y="118">#{Page.e(plane_label)}</text>
      <rect class="d-panel-key" x="350" y="128" width="215" height="120" rx="6"/>
      <text class="d-t" x="366" y="160">The plane</text>
      <text class="d-s" x="366" y="188">who you are, your teams</text>
      <text class="d-s" x="366" y="210">sessions and tokens</text>
      <text class="d-s" x="366" y="232">never your transcript</text>

      <text class="d-m" x="665" y="118">A WORKER POD</text>
      <rect class="d-panel" x="665" y="128" width="195" height="66" rx="6"/>
      <text class="d-t" x="681" y="156">A worker pod</text>
      <text class="d-s" x="681" y="178">your session runs here</text>

      <rect class="d-panel-sunken" x="665" y="222" width="195" height="58" rx="6"/>
      <path class="d-lock" d="M832 244 v-6 a6 6 0 0 1 12 0 v6"/>
      <rect class="d-lock" x="829" y="244" width="18" height="14" rx="2"/>
      <text class="d-t" x="681" y="248">Sealed storage</text>
      <text class="d-s" x="681" y="268">only pods hold the keys</text>

      <path class="d-edge" marker-end="url(#map-a)" d="M205 188 H 342"/>
      <text class="d-m" x="273" y="178" text-anchor="middle">sign in · where do I run?</text>

      <path class="d-edge-ctl" marker-end="url(#map-a)" d="M565 161 H 657"/>
      <text class="d-m" x="611" y="151" text-anchor="middle">run it here</text>

      <path class="d-edge" marker-end="url(#map-a)" d="M762 194 V 214"/>
    </svg>\
    """
  end
end
