defmodule Troupe.Plane.Web.Docs do
  @moduledoc """
  The page at `/docs`: how to sign in to this plane, and the way to the documentation.

  Everything written about Troupe lives on one documentation site. What that site cannot
  know is this plane: the address a person logs in to, whether a browser app is mounted
  here, and which release is running. Those are all this page carries:

  * the three steps of a first sign-in, written against this plane's own URL, so the
    command is one a reader can copy rather than one to adapt;
  * one link to the documentation, wherever this plane's deployment says it is
    (`TROUPE_DOCS_URL`, published as `plane.docs`), and the running version with a link
    to that version's release notes under it.

  With no documentation URL — a deployment that set it empty — the page is the sign-in
  steps and nothing else; it does not offer a link to nowhere.

  The page has no authentication in front of it, so what it says is a disclosure
  boundary as well as an editorial one: nothing from the configuration reference, no
  roles detail, and nothing that is not already in `/` or `/.well-known/troupe`.
  """

  alias Troupe.Plane.Web.Page

  @doc """
  The document, as a string.

  `:url` is this plane's base URL, which the sign-in steps are written against.
  `:app_url` is where the GUI is mounted, or `nil`; the last step offers the browser only
  when there is a browser to offer. `:docs_url` is the documentation's address, or `nil`
  for none, and `:version` the running plane's version, which names the release notes.
  """
  @spec render(keyword()) :: String.t()
  def render(opts) do
    name = Keyword.get(opts, :name, "troupe")
    url = Keyword.fetch!(opts, :url)
    app_url = Keyword.get(opts, :app_url)
    docs_url = Keyword.get(opts, :docs_url)
    version = Keyword.get(opts, :version)

    Page.render(
      title: "Sign in — #{name}",
      description: "How to sign in to this Troupe plane from a terminal or a browser.",
      og_description: "Sign in to this Troupe plane.",
      url: url,
      name: name,
      nav: :docs,
      body: body(url, app_url, docs_url, version)
    )
  end

  defp body(url, app_url, docs_url, version) do
    """
      <p class="eyebrow">Sign in</p>
      <h1>Sign in to this plane</h1>
      <p class="lede stack-lede">
        Three steps, written against this plane's address. Everything else about Troupe is
        in the documentation.
      </p>

      <div class="steps">
        #{Page.step("Step one", "Get the binary", binary_step())}
        #{Page.step("Step two", "Log in, once", login_step(url))}
        #{Page.step("Step three", "Give it something to do", run_step(app_url))}
      </div>

      #{documentation(docs_url, version)}
    """
  end

  defp documentation(nil, _version), do: ""

  defp documentation(docs_url, version) do
    """
    <h2>Documentation</h2>
      <p class="lede">
        <a href="#{Page.e(docs_url)}">Read the Troupe documentation</a>: what it is, how to
        use it, how to run it for a team.
      </p>
      #{release_notes(docs_url, version)}
    """
  end

  # A release's notes are a page named by its version, so only something shaped like one
  # gets a link; a build that does not know what it is has nothing to point at.
  defp release_notes(docs_url, version) when is_binary(version) do
    if Regex.match?(~r/\A\d+\.\d+\.\d+(-[0-9A-Za-z.]+)?\z/, version),
      do: release_notes_link(docs_url, version),
      else: ""
  end

  defp release_notes(_docs_url, _version), do: ""

  defp release_notes_link(docs_url, version) do
    href = String.trim_trailing(docs_url, "/") <> "/releases/" <> version <> "/"

    """
    <p class="note stack-note">
        This plane runs version #{Page.e(version)}:
        <a href="#{Page.e(href)}">what changed in it</a>.
      </p>
    """
  end

  # -- the three steps --------------------------------------------------------

  defp binary_step do
    """
    <p>
        One executable, nothing alongside it. Ask your administrator where your
        organisation publishes it.
      </p>
    """
  end

  defp login_step(url) do
    """
    #{Page.pre("troupe login " <> url)}
      <p>
        A code to type in your browser. A refresh token lands in your config directory;
        nothing else is stored.
      </p>
    """
  end

  defp run_step(app_url) do
    """
    #{Page.pre(~s(troupe --remote run "fix the flaky test"))}
      #{run_step_tail(app_url)}
    """
  end

  defp run_step_tail(nil),
    do: ~s(<p>Or <code>troupe --remote</code> for the full terminal UI.</p>)

  defp run_step_tail(app_url) do
    ~s(<p>Or open <a href="#{Page.e(app_url)}">the app</a> and do the same thing in a browser.</p>)
  end
end
