defmodule Troupe.Plane.FrontPageAssetsTest do
  @moduledoc """
  The plane's own pages ask for files, draw in tokens, and copy the homepage; all of it is
  here.

  It exists because nothing else checks the contract between a document and the file
  system. `web_test.exs` fetches `/` over a socket, but it mounts the bare
  `Router`: the static plug lives on the `Endpoint`, so a stylesheet a page names and the
  endpoint does not serve would pass every test in that file and render as unstyled HTML
  in front of whoever was handed the plane's URL.

  The pages wear the public homepage's design (`homepage/` at the repository root): its
  generated `themes.css`, its fonts, its mask and its drawing of the plane and the pods.
  The plane's image is built without `homepage/`, so each is a copy, and the checks below
  fail when a copy parts from what it copies.

  ## The colour rules

  Each theme reserves one hue for a single meaning: *stopped, a person must decide*. A
  page that spends the hue on a heading or a link spends the meaning too. None of these
  pages draws an approval, so none may name the reserved tokens at all; links are drawn
  with `--home-link`, which is the text's colour where a theme's link is the reserved hue.
  """

  use ExUnit.Case, async: true

  alias Troupe.Plane.Web.{Diagrams, Endpoint, Index, Page}

  @static_root Application.app_dir(:troupe_plane, "priv/static")
  @source_static Path.join(__DIR__, "../../../priv/static")
  @endpoint_source Path.join(__DIR__, "../../../lib/troupe/plane/web/endpoint.ex")
  @repo Path.join(__DIR__, "../../../../..")
  @homepage Path.join(@repo, "homepage/index.html")

  @opts [
    name: "a plane",
    url: "https://plane.example.test",
    app_url: "/app",
    console_url: "/console",
    docs_url: "https://docs.example.test/troupe/",
    version: "0.57.0-beta"
  ]

  defp index, do: Index.render(@opts)

  # The public documents, each with the path it is served at, so a failure names the page.
  defp documents, do: [{"/", index()}]

  # `/static/brand/favicon.svg` is the reference; `brand/favicon.svg` is the path under
  # `priv/static`. The `og:image` names the same file absolutely, hence the dedup.
  defp referenced_assets(document) do
    ~r{/static/(?<file>[A-Za-z0-9._-]+(?:/[A-Za-z0-9._-]+)*)}
    |> Regex.scan(document, capture: ["file"])
    |> List.flatten()
    |> Enum.uniq()
  end

  defp all_referenced_assets do
    documents() |> Enum.flat_map(fn {_path, doc} -> referenced_assets(doc) end) |> Enum.uniq()
  end

  defp allowlist(at) do
    source = File.read!(@endpoint_source)
    [_all, allowed] = Regex.run(~r/at: "#{at}",.*?only: ~w\(([^)]+)\)/s, source)
    String.split(allowed, ~r/\s+/, trim: true)
  end

  describe "the assets each page names" do
    test "the page names the themes, the fonts, the script and every icon format" do
      for {path, document} <- documents() do
        assets = referenced_assets(document)

        assert "themes.css" in assets, path
        assert "theme.js" in assets, path
        assert "fonts/figtree-latin-900-normal.woff2" in assets, path
        assert "fonts/dm-mono-latin-400-normal.woff2" in assets, path
        assert "fonts/vt323-latin-400-normal.woff2" in assets, path
        assert "fonts/figtree-OFL.txt" in assets, "#{path} names the fonts' licence"
        assert "brand/favicon.svg" in assets, path
        assert "brand/favicon.ico" in assets, "an SVG favicon alone leaves older clients blank"
        assert "brand/apple-touch-icon.png" in assets, path
      end

      # The mask is drawn, not photographed; the photograph is what a link preview shows.
      refute index() =~ ~s(<img)
      assert "brand/mask.png" in referenced_assets(index())
    end

    test "every asset either page names exists on disk and is not empty" do
      for asset <- all_referenced_assets() do
        path = Path.join(@static_root, asset)

        assert File.exists?(path), """
        A public page references /static/#{asset} and there is no such file.

        `themes.css` is written by `pnpm tokens` in clients/gui; the fonts are the
        homepage's, copied with their licences; the files under `brand/` are committed.
        """

        assert File.stat!(path).size > 0, "#{asset} is empty"
      end
    end

    test "every asset either page names is in the static allowlist" do
      # Read from the source rather than the endpoint's compiled plug list: the compiled
      # list would be testing Plug, and the source is the thing that goes wrong.
      allowed = allowlist("/static")

      for asset <- all_referenced_assets() do
        root = asset |> Path.split() |> hd()

        assert root in allowed, """
        /static/#{asset} is referenced by a public page but `#{root}` is not in the static
        plug's `only:` list, so it is served as a 404 however present the file is.

        Allowed: #{inspect(allowed)}
        """
      end
    end

    test "the one static mount serves the pages' files and nothing else" do
      assert allowlist("/static") == ~w(themes.css theme.js fonts brand)
      refute File.exists?(Path.join(@static_root, "app.js"))
    end

    # The allowlist checks above read the source. This one runs the real pipeline, which is
    # the only way to find out that a mount answers: `web_test.exs` cannot, because it
    # starts the bare `Router` and the static plugs are on the `Endpoint`.
    test "the endpoint actually serves what the pages ask for" do
      for asset <- all_referenced_assets() do
        conn = Endpoint.call(Plug.Test.conn(:get, "/static/" <> asset), [])

        assert conn.status == 200, "GET /static/#{asset} answered #{conn.status}"
        assert conn.state in [:file, :sent]
      end
    end

    test "a file the allowlist does not name is not served from priv/static" do
      conn = Endpoint.call(Plug.Test.conn(:get, "/static/repo/migrations"), [])

      refute conn.status == 200
    end

    test "nothing on either page comes from another host" do
      for {path, document} <- documents() do
        refute document =~ "fonts.googleapis.com", path
        refute document =~ "fonts.gstatic.com", path

        for [src] <-
              Regex.scan(~r/\b(?:src|href)="(https?:[^"]+)"/, document, capture: :all_but_first),
            not String.starts_with?(src, "https://docs.example.test/") do
          flunk("#{path} loads or links #{src}")
        end
      end
    end
  end

  describe "the copies of the homepage" do
    test "themes.css is the homepage's, byte for byte" do
      assert File.read!(Path.join(@source_static, "themes.css")) ==
               File.read!(Path.join(@repo, "homepage/themes.css")),
             "run `pnpm tokens` in clients/gui: it writes both"
    end

    test "the fonts are the homepage's and the documentation's, byte for byte" do
      fonts = Path.join(@source_static, "fonts")

      for name <- File.ls!(fonts) do
        theirs =
          [
            Path.join(@repo, "homepage/fonts/" <> name),
            Path.join(@repo, "docs/assets/fonts/" <> name)
          ]
          |> Enum.find(&File.exists?/1)

        assert theirs, "fonts/#{name} is not one of the homepage's fonts"
        assert File.read!(Path.join(fonts, name)) == File.read!(theirs), "fonts/#{name} differs"
      end
    end

    test "the drawing of the plane and the pods is the homepage's" do
      homepage = File.read!(@homepage)

      [_before, after_heading] =
        String.split(homepage, "<h3>The plane and the pods</h3>", parts: 2)

      [svg] = Regex.run(~r{<svg class="dg".*?</svg>}s, after_heading)

      assert squeeze(Diagrams.plane_and_pods()) == squeeze(svg), """
      The plane's drawing (Troupe.Plane.Web.Diagrams) and the homepage's have parted.
      Copy the homepage's `<svg class="dg">` under "The plane and the pods" into it.
      """
    end

    test "the masks and the arrowheads are the homepage's symbols" do
      homepage = File.read!(@homepage)

      for id <- ~w(mask-lg mask-sm mask-hollow) do
        assert squeeze(symbol(Page.defs(), "symbol", id)) ==
                 squeeze(symbol(homepage, "symbol", id)),
               id
      end

      for id <- ~w(arrow arrow-run) do
        assert squeeze(symbol(Page.defs(), "marker", id)) ==
                 squeeze(symbol(homepage, "marker", id)),
               id
      end
    end
  end

  describe "the stylesheet against the tokens" do
    @themes File.read!(Path.join(@source_static, "themes.css"))

    test "every custom property either page uses is defined" do
      defined =
        ~r/(--[a-zA-Z0-9-]+)\s*:/
        |> Regex.scan(@themes <> Page.css(), capture: :all_but_first)
        |> List.flatten()
        |> MapSet.new()

      for {path, document} <- documents() do
        used =
          ~r/var\((--[a-zA-Z0-9-]+)/
          |> Regex.scan(document, capture: :all_but_first)
          |> List.flatten()
          |> MapSet.new()
          # Read with a fallback where they are unset: the mask's lit half and its cut eye.
          |> MapSet.difference(MapSet.new(~w(--mark-cut)))

        missing = MapSet.difference(used, defined)

        assert MapSet.size(missing) == 0, """
        #{path} uses custom properties nothing defines, so those rules silently do nothing:

        #{missing |> MapSet.to_list() |> Enum.sort() |> Enum.join("\n")}
        """
      end
    end

    test "neither page contains a colour of its own" do
      for {path, document} <- documents() do
        hexes = ~r/#[0-9a-fA-F]{3,8}\b/ |> Regex.scan(document) |> List.flatten()
        functions = ~r/\b(?:rgba?|hsla?|oklch)\(/ |> Regex.scan(document) |> List.flatten()

        assert hexes == [] and functions == [], """
        A literal colour on #{path}: #{inspect(Enum.uniq(hexes ++ functions))}

        Change `clients/gui/docs/design/themes/*.tokens.json` and run `pnpm tokens` instead.
        """
      end
    end

    test "the stylesheet names no font size and no length of its own" do
      # Breakpoints aside: a media query cannot read a custom property.
      css = Regex.replace(~r/@media \([^)]*\)/, Page.css(), "")

      assert Regex.scan(~r/(?<![\w-])\d*\.?\d+(?:px|rem|em|vw|vh|ch)\b/, css) == [],
             "a length in Page.css that is no token"
    end

    test "every breakpoint is a breakpoint token's value" do
      tokens =
        ~r/--bp-[\w-]+:\s*([^;]+);/
        |> Regex.scan(@themes, capture: :all_but_first)
        |> List.flatten()
        |> Enum.map(&String.trim/1)

      widths =
        ~r/\((?:min|max)-width:\s*([^)]+)\)/
        |> Regex.scan(Page.css(), capture: :all_but_first)
        |> List.flatten()

      assert widths != []

      for width <- widths do
        assert String.trim(width) in tokens, "the breakpoint #{width} is no --bp-* token"
      end
    end
  end

  describe "the reserved colour" do
    test "neither page names it" do
      for {path, document} <- documents(),
          token <- ~w(waiting-solid waiting-fg waiting-bg waiting-bd link accent) do
        refute document =~ "var(--#{token})", """
        #{path} uses --#{token}. No page here draws an approval, so none has a licensed
        use of the reserved hue; a link is drawn with --home-link.
        """
      end
    end

    test "the mask is lit in the text's colour, not the reserved one" do
      assert Page.css() =~ ~r/\.mask-big \{[^}]*--mark-lit: var\(--text-primary\)/s
    end
  end

  describe "the pages as one site" do
    test "the bar marks the front page as current and sends Sign in to its steps" do
      assert index() =~ ~s(<span aria-current="page">This plane</span>)
      assert index() =~ ~s(<a href="/#sign-in">Sign in</a>)
    end

    test "it carries the lighting board, Afterglow chosen and no mode, so the system decides" do
      for {path, document} <- documents() do
        for id <- ~w(afterglow signal footlight limelight) do
          assert document =~ ~s(id="theme-#{id}"), "#{path} lacks #{id}"
        end

        assert document =~ ~s(id="theme-afterglow" value="afterglow" checked)
        assert [_one] = Regex.scan(~r/ checked>/, document), "#{path}: one radio checked"
        assert document =~ ~s(id="mode-dark") and document =~ ~s(id="mode-light")
      end
    end

    test "no id is used twice in one document" do
      for {path, document} <- documents() do
        ids =
          ~r/\sid="([^"]+)"/
          |> Regex.scan(document, capture: :all_but_first)
          |> List.flatten()

        duplicates = ids -- Enum.uniq(ids)

        assert duplicates == [],
               "#{path} defines these ids more than once: #{inspect(Enum.uniq(duplicates))}"
      end
    end

    test "every drawing is labelled for a reader who cannot see it" do
      for {_path, document} <- documents(),
          svg <- Regex.scan(~r/<svg(?![^>]*aria-hidden)[^>]*>/, document) |> List.flatten() do
        assert svg =~ ~s(role="img") and svg =~ "aria-label=", "an unlabelled drawing: #{svg}"
      end
    end
  end

  defp symbol(document, tag, id) do
    [found] = Regex.run(~r{<#{tag} id="#{id}".*?</#{tag}>}s, document)
    found
  end

  defp squeeze(text), do: text |> String.replace(~r/\s+/, " ") |> String.trim()
end
