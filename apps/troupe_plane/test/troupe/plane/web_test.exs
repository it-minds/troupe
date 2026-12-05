defmodule Troupe.Plane.WebTest do
  @moduledoc """
  The plane's HTTP surface.

  Everything a person's client does goes through `/rpc`, and everything `/rpc` does goes
  through `Troupe.Plane.Harness` — which is the "any client, including our own, uses
  nothing but public APIs" rule made structural rather than remembered. These tests are
  against a real server over a real socket, because the parts that matter are the ones
  a unit test of the router would skip: the bearer header, the status code, the shape of
  a JSON-RPC error.
  """

  use Troupe.Plane.DataCase, async: false

  alias Troupe.Plane.Build

  alias Troupe.Plane.{
    Bundles,
    ClientVersions,
    Fleet,
    Identity,
    OIDC,
    Principals,
    Sessions,
    Settings,
    Tokens
  }

  alias Troupe.Plane.Web.Router
  alias Troupe.Protocol.Token

  @moduletag timeout: 60_000

  setup do
    {:ok, listener} =
      start_supervised({Bandit, plug: Router, scheme: :http, port: 0, startup_log: false})

    {:ok, {_address, port}} = ThousandIsland.listener_info(listener)

    Application.put_env(:troupe_plane, :oidc,
      issuer: "https://issuer.example.test",
      client_id: "troupe-cli",
      device_authorization_endpoint: "https://issuer.example.test/device",
      token_endpoint: "https://issuer.example.test/token"
    )

    Application.put_env(:troupe_plane, :oidc_verifier, &fake_verify/1)
    Application.put_env(:troupe_plane, :scim_token, "scim-secret")

    on_exit(fn ->
      Application.delete_env(:troupe_plane, :oidc)
      Application.delete_env(:troupe_plane, :oidc_verifier)
      Application.delete_env(:troupe_plane, :scim_token)
    end)

    %{url: "http://127.0.0.1:#{port}"}
  end

  # The root used to answer `404 not found`, which is right for an API and useless to the
  # person who was handed the URL. What matters here is that the page is written against
  # *this* plane rather than a placeholder, and that it does not offer a door to something
  # that is not mounted.
  describe "the index" do
    setup do
      on_exit(fn ->
        Application.delete_env(:troupe_plane, :base_url)
        Application.delete_env(:troupe_plane, :app_url)
        Application.delete_env(:troupe_plane, :cli_url)
      end)
    end

    test "welcomes a person to this plane and offers its doors", context do
      assert {:ok, %{status: 200, body: body}} = get(context, "/")

      assert body =~ "<!DOCTYPE html>"
      assert body =~ "Welcome to the troupe, where your actors perform at your whim."
      assert body =~ ~s(<h1 class="word">troupe</h1>)
      assert body =~ ~s(<span class="tag">Beta</span>)
      assert body =~ "plane " <> Build.version()
      assert body =~ ~s(href="/console")
      assert body =~ ~s(href="/app")
      assert body =~ ~s(<section class="act wrap" id="sign-in")
      assert body =~ ~s(<a href="/.well-known/troupe">this plane's discovery document</a>)
    end

    # Building against the plane is the documentation's; the front page links to it and
    # does not repeat it.
    test "does not repeat the protocol", context do
      assert {:ok, %{body: body}} = get(context, "/")

      refute body =~ "/auth/exchange"
      refute body =~ "Build against it"
      refute body =~ "<table"
      refute body =~ "troupe mcp"
    end

    # The page is the first most people see of their plane, so it carries the identity.
    # `front_page_assets_test.exs` checks these files exist and are served; what is
    # checked here is that the document still asks for them.
    test "wears the homepage's look: its themes, its mask and the wordmark", context do
      assert {:ok, %{body: body}} = get(context, "/")

      assert body =~ ~s(href="/static/themes.css")
      assert body =~ ~s(<use href="#mask-lg")
      assert body =~ ~s(href="/static/brand/favicon.svg")
      assert body =~ ~s(<svg class="mark")
      assert body =~ ">troupe</span>"
    end

    # The relay is the one time anything a session says passes through the plane, and the
    # drawing of where the work runs says so in its own words.
    test "says where the work runs, and the one exception", context do
      assert {:ok, %{body: body}} = get(context, "/")

      assert body =~ "this host never reads a session"

      assert body =~
               "while its owner offers a laptop session for steering, what it says passes through here unsealed, and none of it is kept"
    end

    test "is html, so a browser renders it rather than downloading it", context do
      assert {:ok, %{headers: headers}} = get(context, "/")
      assert ["text/html" <> _] = headers["content-type"]
    end

    test "shows the plane's own URL", context do
      Application.put_env(:troupe_plane, :base_url, "https://troupe.example.test/")

      assert {:ok, %{body: body}} = get(context, "/")

      # Trailing slash trimmed: the address a reader copies is the one a plane answers.
      assert body =~ ~s(<p class="url"><code>https://troupe.example.test</code></p>)
      refute body =~ "troupe.example.test//"
    end

    # A plane started without `TROUPE_BASE_URL` still has to show a URL that works, and
    # the request's own host is the one the reader just used.
    test "falls back to the host the request arrived on", context do
      assert {:ok, %{body: body}} = get(context, "/")

      assert body =~ ~s(<code>#{context.url}</code>)
    end

    # The GUI is a separate release and the plane cannot tell whether one is mounted.
    test "offers no app door where no app is mounted", context do
      Application.put_env(:troupe_plane, :app_url, "")

      assert {:ok, %{status: 200, body: body}} = get(context, "/")

      refute body =~ ~s(href="/app")
      refute body =~ "Open the app"
      assert body =~ ~s(href="/console")

      # Without the app the documentation is the door most people want.
      assert body =~
               ~r{<a class="door door-primary" href="https://it-minds.github.io/troupe/docs/">\s*<span class="door-title">Documentation</span>}
    end

    # The console is an app of its own beside the plane, and the one administrative
    # surface: the console door goes to it, and nothing on the page links the address the
    # plane's own console had.
    test "points the console door at the console, and nowhere else", context do
      assert {:ok, %{status: 200, body: body}} = get(context, "/")

      assert body =~
               ~r{<a class="door" href="/console">\s*<span class="door-title">Admin console</span>}

      refute body =~ ~s(href="/admin")
    end

    # The documentation lives on its own site, so the door that used to explain the
    # product goes there; what is this plane's own is on the page, behind no door.
    test "has a Documentation door to the documentation, and no door to a page of steps",
         context do
      assert {:ok, %{status: 200, body: body}} = get(context, "/")

      assert body =~
               ~r{<a class="door" href="https://it-minds.github.io/troupe/docs/">\s*<span class="door-title">Documentation</span>}

      refute body =~ ~s(href="/docs")
      refute body =~ ~s(<span class="door-title">Sign in from a terminal</span>)
      refute body =~ ~s(<span class="door-title">What Troupe is</span>)
    end

    test "points the Documentation door wherever the deployment says", context do
      Application.put_env(:troupe_plane, :docs_url, "https://docs.example.test/troupe")
      on_exit(fn -> Application.delete_env(:troupe_plane, :docs_url) end)

      assert {:ok, %{body: body}} = get(context, "/")

      assert body =~
               ~r{<a class="door" href="https://docs.example.test/troupe">\s*<span class="door-title">Documentation</span>}

      refute body =~ "it-minds.github.io"
    end

    test "offers no Documentation door where the deployment has none", context do
      Application.put_env(:troupe_plane, :docs_url, "")
      Application.put_env(:troupe_plane, :app_url, "")
      on_exit(fn -> Application.delete_env(:troupe_plane, :docs_url) end)

      assert {:ok, %{body: body}} = get(context, "/")

      refute body =~ ~s(<span class="door-title">Documentation</span>)
      refute body =~ "it-minds.github.io"

      # With no app and no documentation, the sign-in steps on the page are the way in, and
      # no door is filled rather than the console's.
      refute body =~ ~s(class="door door-primary")
      assert body =~ "troupe login " <> context.url
    end

    test "follows the console to wherever the deployment mounts it", context do
      Application.put_env(:troupe_plane, :console_url, "/admin-console")
      on_exit(fn -> Application.delete_env(:troupe_plane, :console_url) end)

      assert {:ok, %{body: body}} = get(context, "/")

      assert body =~ ~s(href="/admin-console")
      refute body =~ ~s(href="/console")
    end

    test "sends the console door to the read-only page on a plane without the console", context do
      Application.put_env(:troupe_plane, :console_url, "")
      on_exit(fn -> Application.delete_env(:troupe_plane, :console_url) end)

      assert {:ok, %{body: body}} = get(context, "/")

      assert body =~
               ~r{<a class="door" href="/admin">\s*<span class="door-title">Administering this plane</span>}

      refute body =~ ~s(href="/console")
      assert body =~ "administered with troupe admin"
    end

    test "links the protocol and how it works in the documentation, and neither without it",
         context do
      assert {:ok, %{body: body}} = get(context, "/")

      assert body =~ ~s(href="https://it-minds.github.io/troupe/docs/PROTOCOL/")

      assert body =~
               ~s(href="https://it-minds.github.io/troupe/docs/how-it-works/#the-plane-and-the-pods")

      Application.put_env(:troupe_plane, :docs_url, "")
      on_exit(fn -> Application.delete_env(:troupe_plane, :docs_url) end)

      assert {:ok, %{body: body}} = get(context, "/")

      refute body =~ "PROTOCOL/"
      refute body =~ "how-it-works"
      assert body =~ ~s(href="/.well-known/troupe")
    end

    test "still 404s everything that is not a route", context do
      assert {:ok, %{status: 404}} = get(context, "/nope")
    end
  end

  # The plane served its own console at `/admin` once, and the addresses it had are in
  # runbooks and bookmarks. Each goes to the same place in the console, which is the one
  # administrative surface now; on a plane without one, `/admin` says how it is
  # administered instead, so nobody is sent to a 404 or to a console that is not there.
  describe "the addresses the plane's own console had" do
    setup do
      on_exit(fn -> Application.delete_env(:troupe_plane, :console_url) end)
    end

    test "/admin is the console's overview", context do
      assert {:ok, %{status: 302} = response} = get(context, "/admin")
      assert location(response) == "/console#/overview"
    end

    test "/admin/breakglass is the console's sign-in screen, where the door is offered",
         context do
      assert {:ok, %{status: 302} = response} = get(context, "/admin/breakglass")
      assert location(response) == "/console"
    end

    test "each page goes to the area that does its work, and a profile to its page", context do
      assert {:ok, %{status: 302} = response} = get(context, "/admin/workers")
      assert location(response) == "/console#/pods"

      assert {:ok, %{status: 302} = response} = get(context, "/admin/workers/dev")
      assert location(response) == "/console#/profiles/dev"

      assert {:ok, %{status: 302} = response} = get(context, "/admin/triggers/core")
      assert location(response) == "/console#/triggers/core"

      assert {:ok, %{status: 404}} = get(context, "/admin/nothing-of-the-sort")
    end

    test "follows the console to wherever the deployment mounts it", context do
      Application.put_env(:troupe_plane, :console_url, "https://console.example.test/troupe")

      assert {:ok, %{status: 302} = response} = get(context, "/admin")
      assert location(response) == "https://console.example.test/troupe#/overview"

      assert {:ok, %{status: 302} = response} = get(context, "/admin/breakglass")
      assert location(response) == "https://console.example.test/troupe"
    end

    test "on a plane without the console, /admin says how it is administered", context do
      Application.put_env(:troupe_plane, :console_url, "")

      assert {:ok, %{status: 200, body: body, headers: headers}} = get(context, "/admin")
      assert ["text/html" <> _] = headers["content-type"]
      assert body =~ "This plane has no console"
      assert body =~ "troupe admin"
      assert body =~ "POST /auth/breakglass"
      refute body =~ "/console"

      assert {:ok, %{status: 200, body: body}} = get(context, "/admin/breakglass")
      assert body =~ "POST /auth/breakglass"

      assert {:ok, %{status: 302} = response} = get(context, "/admin/workers")
      assert location(response) == "/admin"
    end
  end

  # What only this plane can say is on `/`, behind no other address: the sign-in steps
  # written against this plane, the terminal client where the deployment says where it is,
  # and this release's notes. `/docs`, the address a plane's documentation once had, goes
  # to the documentation's one site.
  describe "the sign-in steps on the front page" do
    setup do
      on_exit(fn ->
        Application.delete_env(:troupe_plane, :app_url)
        Application.delete_env(:troupe_plane, :docs_url)
        Application.delete_env(:troupe_plane, :cli_url)
      end)
    end

    test "are written against this plane", context do
      assert {:ok, %{status: 200, body: body}} = get(context, "/")

      assert body =~ ~s(<h2 class="headline" id="sign-in-h">Sign in from a terminal</h2>)
      assert body =~ "troupe login " <> context.url
      assert body =~ "Step one"
      assert body =~ "Step two"
      assert body =~ "Step three"
      assert body =~ "troupe --remote"
      assert body =~ "Ask your administrator where your organisation publishes it"
    end

    test "say this release's version and link its notes", context do
      assert {:ok, %{body: body}} = get(context, "/")
      version = Build.version()

      assert body =~
               ~s(<a href="https://it-minds.github.io/troupe/docs/releases/#{version}/">What changed in it</a>)
    end

    test "follow the documentation to wherever the deployment points it", context do
      Application.put_env(:troupe_plane, :docs_url, "https://docs.example.test/troupe")

      assert {:ok, %{body: body}} = get(context, "/")

      assert body =~ ~s(href="https://docs.example.test/troupe/releases/#{Build.version()}/")
      refute body =~ "it-minds.github.io"
    end

    test "link no release notes where there is no documentation", context do
      Application.put_env(:troupe_plane, :docs_url, "")

      assert {:ok, %{body: body}} = get(context, "/")

      refute body =~ "What changed in it"
      refute body =~ "/releases/"
    end

    # The terminal client is not built here, so it cannot be discovered: it is published
    # wherever the organisation publishes it, and the page links there only if somebody
    # said where.
    test "link to the terminal client when the plane has been told where it is", context do
      Application.put_env(:troupe_plane, :cli_url, "https://downloads.example.test/troupe")

      assert {:ok, %{body: body}} = get(context, "/")

      assert body =~ ~s(href="https://downloads.example.test/troupe")
      assert body =~ "get the terminal client"
      refute body =~ "Ask your administrator"
    end

    test "offer the browser only where an app is mounted", context do
      assert {:ok, %{body: body}} = get(context, "/")
      assert body =~ ~s(Or do the same in <a href="/app">the app</a>)

      Application.put_env(:troupe_plane, :app_url, "")

      assert {:ok, %{body: body}} = get(context, "/")
      refute body =~ ~s(href="/app")
      refute body =~ "Or do the same in"
    end

    test "the bar's Sign in goes to them", context do
      assert {:ok, %{body: body}} = get(context, "/")
      assert body =~ ~s(<a href="/#sign-in">Sign in</a>)
    end

    test "carry only the one script, the plane's own file that remembers the theme",
         context do
      assert {:ok, %{body: body}} = get(context, "/")

      assert List.flatten(Regex.scan(~r/<script[^>]*>/, body)) ==
               [~s(<script src="/static/theme.js">)]
    end

    test "carry nothing from the audit or the configuration reference", context do
      assert {:ok, %{body: body}} = get(context, "/")

      # The page has no authentication in front of it, so its content boundary is a
      # disclosure boundary.
      refute body =~ "Audited against"
      refute body =~ "TROUPE_", "no environment variable belongs on an unauthenticated page"
      refute body =~ "Open questions"
      refute body =~ "Sources:"
    end

    test "/docs goes to the documentation", context do
      assert {:ok, %{status: 302} = response} = get(context, "/docs")
      assert location(response) == "https://it-minds.github.io/troupe/docs/"

      Application.put_env(:troupe_plane, :docs_url, "https://docs.example.test/troupe")
      assert {:ok, response} = get(context, "/docs")
      assert location(response) == "https://docs.example.test/troupe"
    end

    test "/docs goes to the sign-in steps on a plane with no documentation", context do
      Application.put_env(:troupe_plane, :docs_url, "")

      assert {:ok, %{status: 302} = response} = get(context, "/docs")
      assert location(response) == "/#sign-in"
    end
  end

  describe "discovery" do
    test "says where to log in and what to call this plane", context do
      assert {:ok, %{status: 200, body: body}} = get(context, "/.well-known/troupe")

      assert body["issuer"] == "https://issuer.example.test"
      assert body["client_id"] == "troupe-cli"
      assert body["device_authorization_endpoint"] =~ "/device"
      assert body["plane"]["rpc"] == "/rpc"
      assert body["plane"]["protocol_version"] == Troupe.Protocol.version()
    end

    # `troupe-daemon open` takes the web app from here rather than assuming the chart's
    # mount (Decision 802): an address it can open, wherever the app is, and null where
    # none is mounted.
    test "says where the web app is", context do
      on_exit(fn ->
        Application.delete_env(:troupe_plane, :base_url)
        Application.delete_env(:troupe_plane, :app_url)
      end)

      assert {:ok, %{body: body}} = get(context, "/.well-known/troupe")
      assert body["plane"]["app"] == context.url <> "/app"

      Application.put_env(:troupe_plane, :base_url, "https://plane.example.test/")
      assert {:ok, %{body: body}} = get(context, "/.well-known/troupe")
      assert body["plane"]["app"] == "https://plane.example.test/app"

      Application.put_env(:troupe_plane, :app_url, "https://gui.example.test/troupe/")
      assert {:ok, %{body: body}} = get(context, "/.well-known/troupe")
      assert body["plane"]["app"] == "https://gui.example.test/troupe/"

      Application.put_env(:troupe_plane, :app_url, "")
      assert {:ok, %{body: %{"plane" => plane}}} = get(context, "/.well-known/troupe")
      assert Map.fetch(plane, "app") == {:ok, nil}
    end

    # Where the documentation is is the deployment's to say (`TROUPE_DOCS_URL`), so a
    # client takes it from the plane it is signed in to; null where there is none.
    test "says where the documentation is", context do
      on_exit(fn ->
        Application.delete_env(:troupe_plane, :base_url)
        Application.delete_env(:troupe_plane, :docs_url)
      end)

      assert {:ok, %{body: body}} = get(context, "/.well-known/troupe")
      assert body["plane"]["docs"] == "https://it-minds.github.io/troupe/docs/"

      Application.put_env(:troupe_plane, :docs_url, "https://docs.example.test/troupe/")
      assert {:ok, %{body: body}} = get(context, "/.well-known/troupe")
      assert body["plane"]["docs"] == "https://docs.example.test/troupe/"

      Application.put_env(:troupe_plane, :base_url, "https://plane.example.test/")
      Application.put_env(:troupe_plane, :docs_url, "/handbook/")
      assert {:ok, %{body: body}} = get(context, "/.well-known/troupe")
      assert body["plane"]["docs"] == "https://plane.example.test/handbook/"

      Application.put_env(:troupe_plane, :docs_url, "")
      assert {:ok, %{body: %{"plane" => plane}}} = get(context, "/.well-known/troupe")
      assert Map.fetch(plane, "docs") == {:ok, nil}
    end

    # A web page's banner offers the desktop app from here (#959): the version this plane
    # recommends and its three installers, from GitHub's release or where this plane says
    # releases are; with none recommended, the latest release's page and no files.
    test "says where the desktop app the plane recommends is downloaded from", context do
      on_exit(fn -> Application.delete_env(:troupe_plane, :console_url) end)

      assert {:ok, %{body: %{"plane" => plane}}} = get(context, "/.well-known/troupe")

      assert plane["downloads"] == %{
               "version" => nil,
               "page" => "https://github.com/it-minds/troupe/releases/latest",
               "windows" => nil,
               "macos" => nil,
               "linux" => nil
             }

      assert plane["console"] == context.url <> "/console"

      {:ok, _} =
        ClientVersions.put(
          "desktop",
          %{"recommended" => "0.39.0-beta"},
          "root@example.test"
        )

      assert {:ok, %{body: %{"plane" => %{"downloads" => downloads}}}} =
               get(context, "/.well-known/troupe")

      github = "https://github.com/it-minds/troupe/releases"
      assert downloads["version"] == "0.39.0-beta"
      assert downloads["page"] == github <> "/tag/v0.39.0-beta"

      assert downloads["windows"] ==
               github <> "/download/v0.39.0-beta/Troupe_0.39.0_x64-setup.exe"

      assert downloads["macos"] == github <> "/download/v0.39.0-beta/Troupe_0.39.0_universal.dmg"

      assert downloads["linux"] ==
               github <> "/download/v0.39.0-beta/Troupe_0.39.0_amd64.AppImage"

      {:ok, _} =
        Settings.put("client_release_url", context.url <> "/downloads/", "root@example.test")

      assert {:ok, %{body: %{"plane" => %{"downloads" => mirrored}}}} =
               get(context, "/.well-known/troupe")

      assert mirrored["page"] == context.url <> "/downloads/v0.39.0-beta/"

      assert mirrored["windows"] ==
               context.url <> "/downloads/v0.39.0-beta/Troupe_0.39.0_x64-setup.exe"

      Application.put_env(:troupe_plane, :console_url, "")
      assert {:ok, %{body: %{"plane" => plane}}} = get(context, "/.well-known/troupe")
      assert Map.fetch(plane, "console") == {:ok, nil}
    end

    test "says which build is answering, so a deploy can be checked without a browser",
         context do
      assert {:ok, %{status: 200, body: body}} = get(context, "/.well-known/troupe")

      # The same three facts the footer shows. One source, because a deploy check that
      # disagreed with the page would be worse than either on its own.
      assert body["plane"]["build"]["version"] == Build.version()
      assert body["plane"]["build"]["commit"] == Build.commit()
      assert Map.has_key?(body["plane"]["build"], "built_at")
    end

    # `groups` is not a scope anywhere. Group membership is a claim the provider is
    # configured to put in the token — `TROUPE_GROUPS_CLAIM` names it — and asking for it
    # as a scope is refused outright by Microsoft Entra with AADSTS650053, which fails
    # every sign-in, the CLI's device grant included, before a password is typed.
    test "asks only for scopes a provider actually has", context do
      assert {:ok, %{status: 200, body: body}} = get(context, "/.well-known/troupe")

      assert body["scopes"] == ["openid", "profile", "email", "offline_access"]
      refute "groups" in body["scopes"]
    end

    test "lets a deployment name its own scopes", context do
      oidc = Application.get_env(:troupe_plane, :oidc)

      Application.put_env(
        :troupe_plane,
        :oidc,
        Keyword.put(oidc, :scopes, ["openid", "api://troupe/.default"])
      )

      on_exit(fn -> Application.put_env(:troupe_plane, :oidc, oidc) end)

      assert {:ok, %{status: 200, body: body}} = get(context, "/.well-known/troupe")
      assert body["scopes"] == ["openid", "api://troupe/.default"]
    end

    test "publishes the keys workers verify session tokens against", context do
      assert {:ok, %{status: 200, body: body}} = get(context, "/.well-known/jwks.json")
      assert [key | _] = body["keys"]
      assert key["kty"] == "EC"
      refute Map.has_key?(key, "d")
    end

    test "is alive", context do
      assert {:ok, %{status: 200, body: %{"ok" => true}}} = get(context, "/healthz")
    end
  end

  describe "logging in" do
    test "a provider token becomes a plane token, and the identity it implies", context do
      _team = team_with_grant("engineering", "dev", name: "engineering")

      assert {:ok, %{status: 200, body: body}} =
               post(context, "/auth/exchange", %{
                 "id_token" => "good:ada@example.test:engineering"
               })

      assert body["subject"] == "ada@example.test"
      assert body["teams"] == ["engineering"]
      assert body["profiles"] == ["dev"]
      assert is_binary(body["token"])
      assert body["expires_at"] > System.system_time(:second)

      # The token is for the plane, not for a pod: presenting it to a worker fails on
      # audience, which is the point of the audience being there.
      {:ok, jwks} = Tokens.jwks()
      assert {:ok, _} = Token.verify(body["token"], jwks, audience: OIDC.audience())

      assert {:error, :wrong_audience} =
               Token.verify(body["token"], jwks, audience: "worker-dev-0")
    end

    test "a token the provider does not vouch for is refused", context do
      assert {:ok, %{status: 401, body: body}} =
               post(context, "/auth/exchange", %{"id_token" => "forged"})

      assert body["error"] == "unauthenticated"
    end
  end

  describe "a service principal" do
    test "exchanges its secret for a plane token, and is a user with no role", context do
      team = team_with_grant("engineering", "dev", name: "engineering")

      {:ok, principal, secret} =
        principal!(team, %{name: "nightly", profiles: ["dev"]})

      assert {:ok, %{status: 200, body: body}} =
               post(context, "/auth/exchange", %{
                 "client_id" => principal.subject,
                 "client_secret" => secret
               })

      assert body["subject"] == "svc:engineering/nightly"
      assert body["kind"] == "service"
      assert body["teams"] == ["engineering"]
      assert body["profiles"] == ["dev"]
      token = body["token"]

      {:ok, jwks} = Tokens.jwks()
      assert {:ok, claims} = Token.verify(token, jwks, audience: OIDC.audience())
      assert claims["kind"] == "service"
      assert claims["team"] == "engineering"

      assert {:ok, %{status: 200, body: me}} = rpc(context, token, "me", %{})
      assert me["result"]["kind"] == "service"
      assert me["result"]["profiles"] == ["dev"]
      refute me["result"]["platform_admin"]

      # It administers nothing, not even its own team.
      assert {:ok, %{status: 200, body: refused}} = rpc(context, token, "admin.overview", %{})
      assert refused["error"]["message"] == "forbidden"

      # The wrong secret, and a secret for a subject that does not exist, are the same
      # refusal.
      assert {:ok, %{status: 401}} =
               post(context, "/auth/exchange", %{
                 "client_id" => principal.subject,
                 "client_secret" => "nope"
               })

      assert {:ok, %{status: 401}} =
               post(context, "/auth/exchange", %{
                 "client_id" => "svc:engineering/ghost",
                 "client_secret" => secret
               })
    end

    test "disabled, it is unauthenticated at its next call and its next exchange", context do
      team = team_with_grant("engineering", "dev", name: "engineering")

      {:ok, principal, secret} =
        principal!(team, %{name: "nightly", profiles: ["dev"]})

      {:ok, %{status: 200, body: %{"token" => token}}} =
        post(context, "/auth/exchange", %{
          "client_id" => principal.subject,
          "client_secret" => secret
        })

      assert {:ok, %{status: 200, body: %{"result" => _}}} = rpc(context, token, "me", %{})

      {:ok, _} = Principals.disable(principal)

      # The token is still perfectly signed and well inside its lifetime, and it is the
      # subject that is refused.
      assert {:ok, %{status: 401, body: body}} = rpc(context, token, "me", %{})
      assert body["error"]["message"] == "unauthenticated"

      assert {:ok, %{status: 401}} =
               post(context, "/auth/exchange", %{
                 "client_id" => principal.subject,
                 "client_secret" => secret
               })
    end

    test "a rotated secret replaces the old one at once", context do
      team = team_with_grant("engineering", "dev", name: "engineering")

      {:ok, principal, old} =
        principal!(team, %{name: "nightly", profiles: ["dev"]})

      {:ok, _, new} = Principals.rotate(principal)

      assert {:ok, %{status: 401}} =
               post(context, "/auth/exchange", %{
                 "client_id" => principal.subject,
                 "client_secret" => old
               })

      assert {:ok, %{status: 200}} =
               post(context, "/auth/exchange", %{
                 "client_id" => principal.subject,
                 "client_secret" => new
               })
    end
  end

  describe "the harness API" do
    test "answers what the user may see, and nothing else", context do
      team = team_with_grant("engineering", "dev", name: "engineering")
      ada = person("ada@example.test", ["engineering"])
      grace = person("grace@example.test", ["engineering"])

      mine = session!("s-mine", ada, team)
      hidden = session!("s-hidden", grace, team)

      token = plane_token(context, "ada@example.test", "engineering")

      assert {:ok, %{status: 200, body: body}} = rpc(context, token, "sessions.list", %{})
      ids = body["result"]["sessions"] |> Enum.map(& &1["id"])

      assert mine.id in ids
      refute hidden.id in ids

      assert {:ok, %{status: 200, body: me}} = rpc(context, token, "me", %{})
      assert me["result"]["subject"] == "ada@example.test"
      assert me["result"]["profiles"] == ["dev"]
    end

    test "without a token, nothing", context do
      assert {:ok, %{status: 401, body: body}} =
               post(context, "/rpc", %{"id" => 1, "method" => "me"})

      assert body["error"]["message"] == "unauthenticated"
    end

    test "an unknown method is a JSON-RPC error, not a 404", context do
      _team = team_with_grant("engineering", "dev", name: "engineering")
      _ada = person("ada@example.test", ["engineering"])
      token = plane_token(context, "ada@example.test", "engineering")

      assert {:ok, %{status: 200, body: body}} = rpc(context, token, "nonsense.list", %{})
      assert body["error"]["message"] == "method_not_found"
      assert body["id"] == 1
    end

    test "a profile listing shows the pods behind it", context do
      _team = team_with_grant("engineering", "dev", name: "engineering")
      _ada = person("ada@example.test", ["engineering"])
      {:ok, _} = Fleet.put_profile(%{name: "dev", config_bundle_channel: "stable"})
      {:ok, _} = Bundles.publish("stable", %{"agents" => ["build"]}, announce: false)

      {:ok, _} =
        Fleet.enrol(%{
          profile: "dev",
          namespace: "troupe-w-dev",
          pod_name: "troupe-w-dev-0",
          ordinal: 0,
          capacity: 4,
          disk_total_bytes: 1_000
        })

      token = plane_token(context, "ada@example.test", "engineering")

      assert {:ok, %{status: 200, body: body}} = rpc(context, token, "profiles.list", %{})
      assert [profile] = body["result"]["profiles"]
      assert profile["name"] == "dev"
      assert profile["capacity"] == 4
    end
  end

  describe "SCIM" do
    test "the provider's own credential is what gets in", context do
      user = %{
        "schemas" => ["urn:ietf:params:scim:schemas:core:2.0:User"],
        "userName" => "ada@example.test",
        "displayName" => "Ada",
        "emails" => [%{"value" => "ada@example.test", "primary" => true}]
      }

      assert {:ok, %{status: 401}} = post(context, "/scim/v2/Users", user)

      assert {:ok, %{status: 201, body: body}} =
               post(context, "/scim/v2/Users", user, [{"authorization", "Bearer scim-secret"}])

      assert body["userName"] == "ada@example.test"
      assert Identity.get_user("ada@example.test")
    end

    test "a user's own token does not open the SCIM door", context do
      _team = team_with_grant("engineering", "dev", name: "engineering")
      _ada = person("ada@example.test", ["engineering"])
      token = plane_token(context, "ada@example.test", "engineering")

      # A perfectly good plane token, and the wrong credential for this endpoint. SCIM is
      # pushed by the identity provider with its own.
      assert {:ok, %{status: 401}} =
               post(context, "/scim/v2/Users", %{"userName" => "x"}, [
                 {"authorization", "Bearer " <> token}
               ])
    end
  end

  # -- helpers ----------------------------------------------------------------

  defp fake_verify("good:" <> rest) do
    [subject, groups] = String.split(rest, ":", parts: 2)

    {:ok,
     %{
       "sub" => subject,
       "email" => subject,
       "name" => subject,
       "groups" => String.split(groups, ",", trim: true)
     }}
  end

  defp fake_verify(_token), do: {:error, :bad_signature}

  defp plane_token(context, subject, groups) do
    {:ok, %{status: 200, body: body}} =
      post(context, "/auth/exchange", %{"id_token" => "good:#{subject}:#{groups}"})

    body["token"]
  end

  defp session!(id, owner, team) do
    {:ok, session} =
      Sessions.create(%{
        id: id <> "-#{System.unique_integer([:positive])}",
        owner_id: owner.id,
        owner_subject: owner.subject,
        team_id: team.id,
        profile: "dev",
        state: "active",
        epoch: 1
      })

    session
  end

  defp get(context, path) do
    Req.request(
      method: :get,
      url: context.url <> path,
      decode_body: true,
      retry: false,
      redirect: false
    )
  end

  defp location(response) do
    [location] = Req.Response.get_header(response, "location")
    location
  end

  defp post(context, path, body, headers \\ []) do
    Req.request(
      method: :post,
      url: context.url <> path,
      json: body,
      headers: headers,
      decode_body: true,
      retry: false
    )
  end

  defp rpc(context, token, method, params) do
    post(
      context,
      "/rpc",
      %{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params},
      [
        {"authorization", "Bearer " <> token}
      ]
    )
  end
end
