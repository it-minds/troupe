defmodule Troupe.Plane.Web.Index do
  @moduledoc """
  The page at `/`: a welcome to this plane, and its doors.

  The reader already knows what Troupe is: their organisation installed it and handed
  them this address. So the page does not explain the product again. It says which plane
  this is (its name and its address), welcomes them, and sends them through a door: the
  app, the documentation, the console. What only this plane can say is on the page
  itself, not behind another address: the sign-in from a terminal, written against this
  plane's URL, with the terminal client where the deployment publishes it, and the
  release notes of the version it runs. Below that is the one drawing of where the work
  runs, the homepage's, with the exception it has to carry; the rest is the
  documentation's, which the Documentation door names (`TROUPE_DOCS_URL`). `/docs` sends
  a reader there, or to the sign-in here on a plane with no documentation.

  Everything here is already public: the doors are links, and what a machine wants is at
  `/.well-known/troupe`, which the line for developers names.

  The look is the homepage's, in `Troupe.Plane.Web.Page`; the drawing is in
  `Troupe.Plane.Web.Diagrams`.
  """

  alias Troupe.Plane.Web.{Diagrams, Page}

  # A name longer than this would be a wall of letters in poster type, so it takes the
  # headline instead. Counted in characters, which is close enough for a name.
  @poster_chars 12

  @doc """
  The document, as a string.

  `:url` is this plane's own base URL, shown under its name and written into the sign-in
  command. `:app_url` is where the GUI is mounted, `:docs_url` where the documentation is
  and `:console_url` where the console is; each is `nil` on a plane that was not given
  one, and the page then offers no door that would be a 404. `:cli_url` is where the
  terminal client is published, or `nil`, and the first step then says to ask an
  administrator. `:version` is the running plane's, shown beside its beta tag with a link
  to its release notes.

  The plane serves none of the three. The chart serves the GUI and the console beside it
  and names them, and the documentation is a site of its own; any of them may equally be
  somebody else's, which is why each is a URL the deployment gives rather than something
  the plane discovers.
  """
  @spec render(keyword()) :: String.t()
  def render(opts) do
    name = Keyword.get(opts, :name, "troupe")
    url = Keyword.fetch!(opts, :url)
    app_url = Keyword.get(opts, :app_url)
    console_url = Keyword.get(opts, :console_url)
    docs_url = Keyword.get(opts, :docs_url)
    cli_url = Keyword.get(opts, :cli_url)
    version = Keyword.get(opts, :version)

    Page.render(
      title: "#{name} — Troupe plane",
      description:
        "A Troupe plane: it runs teams' coding agents on pods it schedules, and hands out the sessions, endpoints and tokens to reach them.",
      og_description: "Where your actors perform at your whim.",
      url: url,
      nav: :index,
      docs_url: docs_url,
      body:
        body(name, url, version, %{
          app: app_url,
          console: console_url,
          docs: docs_url,
          cli: cli_url
        })
    )
  end

  @doc """
  Where the administrative console is mounted on this host, or `nil` where there is none.

  The console is an app of its own, served beside the plane rather than by it, so the
  plane cannot tell whether one is there: the deployment says, with `TROUPE_CONSOLE_URL`,
  and an empty value is a plane without one. The index's console door and `/admin`, the
  address the plane's own console had, go to it; without one, both say the plane is
  administered over the admin API, with the break-glass door at `POST /auth/breakglass`
  for the day the identity provider cannot let anybody in.
  """
  @spec console_url() :: String.t() | nil
  def console_url do
    case Application.get_env(:troupe_plane, :console_url, "/console") do
      "" -> nil
      url -> url
    end
  end

  defp body(name, url, version, urls) do
    """
    #{house(name, url, version, urls.docs)}
    #{doors(urls.app, urls.console, urls.docs)}
    #{sign_in(url, urls.app, urls.cli)}
    #{where(urls.docs)}
    <section class="act wrap coda" aria-label="Curtain">
      <p class="ghost"><svg aria-hidden="true"><use href="#mask-sm"/></svg><span>All actors wear masks, which one are you putting on today?</span></p>
    </section>
    """
  end

  # -- the house ------------------------------------------------------------------

  defp house(name, url, version, docs_url) do
    """
    <div class="house wrap">
      <p class="label">// Troupe plane</p>
      <h1 class="#{word_class(name)}">#{Page.e(name)}</h1>
      <div class="rest">
        <p class="url"><code>#{Page.e(url)}</code></p>
        <p class="lede">Welcome to the troupe, where your actors perform at your whim.</p>
        <p class="sub">This host runs your team's coding agents on machines it looks after. Pick a door, or <a href="#sign-in">sign in from a terminal</a>.</p>
        <p class="caveats"><span class="tag">Beta</span>#{version_note(version, docs_url)}</p>
      </div>
      <svg class="mask-big" viewBox="0 4.8 48 39.36" role="img" aria-label="The Troupe mask"><use href="#mask-lg" width="48" height="48"/></svg>
    </div>
    """
  end

  defp word_class(name) do
    if String.length(name) > @poster_chars, do: "word long", else: "word"
  end

  defp version_note(nil, _docs_url), do: ""

  defp version_note(version, docs_url),
    do: " <span>plane #{Page.e(version)}</span>#{release_notes(docs_url, version)}"

  # A release's notes are a page named by its version, so only something shaped like one
  # gets a link; a build that does not know what it is has nothing to point at.
  defp release_notes(nil, _version), do: ""

  defp release_notes(docs_url, version) do
    if Regex.match?(~r/\A\d+\.\d+\.\d+(-[0-9A-Za-z.]+)?\z/, version) do
      href = docs_url(docs_url, "releases/" <> version <> "/")
      ~s( <a href="#{Page.e(href)}">What changed in it</a>)
    else
      ""
    end
  end

  # -- the doors --------------------------------------------------------------------

  # With a GUI mounted the app is the primary door, because it is the one thing here that
  # needs nothing installed. Without one, the documentation takes that weight where this
  # plane has any; with neither, the sign-in steps below are the way in, and no door is
  # filled rather than sending a newcomer to the console.
  defp doors(app_url, console_url, docs_url) do
    """
    <section class="act wrap" aria-labelledby="doors-h">
      <p class="label">// Ways in</p>
      <h2 class="vh" id="doors-h">Ways in</h2>
      <nav class="doors" aria-label="Ways in">
        #{app_door(app_url)}
        #{documentation_door(docs_url, primary: app_url == nil)}
        #{admin_door(console_url)}
      </nav>
      #{developers(docs_url)}
    </section>
    """
  end

  defp app_door(nil), do: ""

  defp app_door(app_url) do
    Page.door(
      app_url,
      "Open the app",
      "Start a session, watch it work and answer it, in a browser. Nothing to install. Sign in with your usual company account.",
      primary: true
    )
  end

  # Where this plane's deployment says the documentation is, which is the public site
  # unless it was pointed elsewhere; a plane told it has none offers no door to one.
  defp documentation_door(nil, _opts), do: ""

  defp documentation_door(docs_url, opts) do
    Page.door(
      docs_url,
      "Documentation",
      "What Troupe is, how to use it, and how to run it for a team: the guides, the reference and the release notes.",
      opts
    )
  end

  # The console door goes to the console, where there is one. On a plane without it the
  # door is the page at `/admin`, which says how such a plane is administered.
  defp admin_door(nil) do
    Page.door(
      "/admin",
      "Administering this plane",
      "This plane has no console: it is administered with troupe admin, over /rpc or with the admin MCP tools, and the break-glass door is there for the day the identity provider cannot let anybody in."
    )
  end

  defp admin_door(console_url) do
    Page.door(
      console_url,
      "Admin console",
      "Teams, profiles, identity, sign-in, policy, the fleet, spend and the audit, and every change previewed before it is made. Sign in with the identity provider; a platform or team admin gets in."
    )
  end

  # Building against the plane is the documentation's to explain; the page only says where.
  defp developers(docs_url) do
    """
    <p class="more">For developers: #{protocol_link(docs_url)}<a href="/.well-known/troupe">this plane's discovery document</a>.</p>
    """
  end

  defp protocol_link(nil), do: ""

  defp protocol_link(docs_url),
    do: ~s(<a href="#{Page.e(docs_url(docs_url, "PROTOCOL/"))}">the protocol</a> and )

  # -- the sign-in from a terminal -----------------------------------------------------

  # The three steps, written against this plane's address, so the command is one to copy
  # rather than one to adapt.
  defp sign_in(url, app_url, cli_url) do
    """
    <section class="act wrap" id="sign-in" aria-labelledby="sign-in-h">
      <p class="label">// From a terminal</p>
      <h2 class="headline" id="sign-in-h">Sign in from a terminal</h2>
      <ol class="steps">
        #{Page.step("Step one", "Get the client", binary_step(cli_url))}
        #{Page.step("Step two", "Log in, once", login_step(url))}
        #{Page.step("Step three", "Give it something to do", run_step(app_url))}
      </ol>
    </section>
    """
  end

  # The terminal client is built and published somewhere else: this host runs in a
  # cluster and has no binary of anybody's to hand out. With `TROUPE_CLI_URL` set the step
  # links to wherever that is; without it, it says the true thing rather than a broken link.
  defp binary_step(nil) do
    """
    <p>One executable, nothing alongside it. Ask your administrator where your organisation publishes it.</p>
    """
  end

  defp binary_step(cli_url) do
    """
    <p>One executable, nothing alongside it: <a href="#{Page.e(cli_url)}">get the terminal client</a>. It is a separate release with its own version, and it talks to this plane over the protocol like any other client.</p>
    """
  end

  defp login_step(url) do
    """
    #{Page.pre("troupe login " <> url)}
    <p>A code to type in your browser. A refresh token lands in your config directory; nothing else is stored.</p>
    """
  end

  defp run_step(app_url) do
    """
    #{Page.pre("troupe --remote")}
    <p>Your teams, their profiles and their sessions on this plane.</p>
    #{Page.pre(~s(troupe run "fix the flaky test" --profile NAME))}
    <p>One task on one of those profiles.#{run_step_app(app_url)}</p>
    """
  end

  defp run_step_app(nil), do: ""

  defp run_step_app(app_url),
    do: ~s( Or do the same in <a href="#{Page.e(app_url)}">the app</a>, in a browser.)

  # -- where the work runs ------------------------------------------------------------

  defp where(docs_url) do
    """
    <section class="act wrap" aria-labelledby="where-h">
      <p class="label">// Where the work runs</p>
      <figure class="diagram">
        <h2 id="where-h">The plane and the pods</h2>
        <p>This host is a switchboard. It knows who you are and which pod you may use, and hands your client an address and a short-lived token. After that your client talks to the pod directly, and this host never reads a session. One exception: while its owner offers a laptop session for steering, what it says passes through here unsealed, and none of it is kept.</p>
        <div class="scroll">#{Diagrams.plane_and_pods()}</div>
        #{how_it_works(docs_url)}
      </figure>
    </section>
    """
  end

  defp how_it_works(nil), do: ""

  defp how_it_works(docs_url) do
    href = docs_url(docs_url, "how-it-works/#the-plane-and-the-pods")
    ~s(<p class="link"><a href="#{Page.e(href)}">How it works: the plane and the pods</a></p>)
  end

  defp docs_url(docs_url, path), do: String.trim_trailing(docs_url, "/") <> "/" <> path
end
