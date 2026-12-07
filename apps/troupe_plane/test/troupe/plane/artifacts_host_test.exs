defmodule Troupe.Plane.ArtifactsHostTest do
  @moduledoc """
  The artifacts host (#62): a published page served from an origin of its own, where it can
  touch nothing of the plane's.

  The isolation is held here by the headers and the cookie scope, over a real socket against
  the host's own listener, precisely:

    * every answer's policy runs the page sandboxed without `allow-same-origin` (so a
      script's `document.cookie` throws and an answer from any host, this one included, is
      another origin's it cannot read), lets it connect to this host alone (no `connect-src`
      to the plane), runs only its own script files (no inline script, no `eval`), and lets
      only the plane's own origin frame it;
    * the cookie that signs a viewer in here is this host's alone (no `Domain`), `HttpOnly`,
      and set only from a ticket the plane signed; the plane's own cookie is its host's alone,
      so it is never sent here;
    * nothing of the plane's answers here (`/rpc`, the console, the API), and the plane's
      listener serves no artifact.

  That a browser holds a published page to it, `fetch` of the plane's `/rpc` and
  `document.cookie` both refused, is shown in Chromium against the development plane (the
  pull request says how); this test is what CI holds.
  """

  use Troupe.Plane.DataCase, async: false

  alias Troupe.ObjectStore
  alias Troupe.Plane.Artifacts, as: Published
  alias Troupe.Plane.{Harness, Identity, Settings}
  alias Troupe.Plane.Web.{Artifacts, Endpoint}
  alias Troupe.Plane.Web.Artifacts.CSP

  @moduletag timeout: 60_000

  @probe """
  <!doctype html><html><head><title>Probe</title><script src="probe.js"></script></head>
  <body><h1>Probe</h1><script>document.title = "inline ran"</script></body></html>
  """

  setup do
    Application.put_env(:troupe_plane, :base_url, "https://plane.example.test")
    Application.put_env(:troupe_plane, :artifacts, url: "https://artifacts.example.test")

    on_exit(fn ->
      Application.delete_env(:troupe_plane, :base_url)
      Application.delete_env(:troupe_plane, :artifacts)
      ObjectStore.delete_prefix(ObjectStore.from_env(), "artifacts/")
    end)

    _dev = team_with_grant("engineering", "dev", name: "engineering")
    _lab = team_with_grant("research", "lab", name: "research")

    {:ok, pid} =
      start_supervised(
        {Bandit, plug: Artifacts, scheme: :http, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)

    ada = person("ada@example.test", ["engineering"])

    {:ok, artifact} =
      Harness.call(
        "artifact.publish",
        %{
          "title" => "Probe",
          "kind" => "html",
          "teams" => ["engineering"],
          "files" => [
            file("index.html", @probe, "text/html"),
            file(
              "probe.js",
              "fetch('https://plane.example.test/rpc'); document.cookie",
              "text/javascript"
            )
          ]
        },
        %{user: ada, platform_admin?: false}
      )

    %{
      host: "http://127.0.0.1:#{port}",
      ada: ada,
      cy: person("cy@example.test", ["research"]),
      artifact: artifact
    }
  end

  defp file(path, body, type),
    do: %{"path" => path, "bytes" => Base.encode64(body), "content_type" => type}

  defp get(context, path, cookie \\ nil) do
    headers = if cookie, do: [{"cookie", "troupe_artifact_viewer=#{cookie}"}], else: []
    Req.get!(context.host <> path, headers: headers, redirect: false, retry: false)
  end

  defp header(response, name), do: response |> Req.Response.get_header(name) |> List.first()

  # A page opened as a browser opens it: at its plain address with the cookie, sent on to its
  # version's keyed address, and read there with no cookie at all.
  defp read(context, path, cookie) do
    response = get(context, path, cookie)
    assert response.status == 303, "#{path} answered #{response.status}"
    get(context, header(response, "location"))
  end

  defp navigate(context, path, cookie \\ nil) do
    headers = [{"sec-fetch-mode", "navigate"}, {"sec-fetch-dest", "document"}]
    headers = if cookie, do: [{"cookie", "troupe_artifact_viewer=#{cookie}"} | headers], else: headers
    Req.get!(context.host <> path, headers: headers, redirect: false, retry: false)
  end

  # The keyed address the artifact's page is sent on to, for the viewer the cookie names.
  defp key_path(context, cookie, path \\ nil) do
    response = get(context, path || "/a/#{context.artifact["id"]}/", cookie)
    assert response.status == 303
    header(response, "location")
  end

  # A version's key as the host would have signed it at `signed_at`.
  defp key(subject, id, n, signed_at \\ System.system_time(:second)) do
    claims = %{"s" => subject, "a" => id, "v" => n}
    Plug.Crypto.sign(secret(), "troupe artifact files", claims, signed_at: signed_at)
  end

  # In through the door a viewer has: a ticket from the plane, redeemed for the cookie.
  defp signed_in(context, user, params \\ %{}) do
    {:ok, %{"url" => url}} =
      Harness.call("artifact.open", Map.put(params, "id", context.artifact["id"]), %{
        user: user,
        platform_admin?: false
      })

    "https://artifacts.example.test" <> path = url
    response = get(context, path)
    assert response.status == 303
    [set_cookie] = Req.Response.get_header(response, "set-cookie")
    [_, cookie] = Regex.run(~r/troupe_artifact_viewer=([^;]+)/, set_cookie)
    {cookie, set_cookie, header(response, "location")}
  end

  # The host's cookie as `/enter` would have signed it at `signed_at`.
  defp aged_cookie(subject, signed_at),
    do: Plug.Crypto.sign(secret(), "troupe artifact viewer", %{"s" => subject}, signed_at: signed_at)

  defp verify_within(cookie, seconds) do
    case Plug.Crypto.verify(secret(), "troupe artifact viewer", cookie, max_age: seconds) do
      {:ok, claims} -> {:ok, claims}
      {:error, _why} -> :error
    end
  end

  defp secret, do: Application.get_env(:troupe_plane, Endpoint)[:secret_key_base]

  describe "the policy on every answer" do
    test "sandboxes the page, keeps it to its own files, connects nowhere else, framed by the plane alone",
         context do
      {cookie, _set, _to} = signed_in(context, context.ada)
      id = context.artifact["id"]

      for path <- [
            "/a/#{id}/",
            "/a/#{id}/probe.js",
            "/a/#{id}/v1/",
            "/a/#{id}/nothing",
            "/_/document.css",
            "/enter",
            "/rpc"
          ] do
        response = get(context, path, cookie)
        policy = header(response, "content-security-policy")
        assert policy, "#{path} has no policy"

        directives =
          Map.new(String.split(policy, "; "), fn d ->
            d |> String.split(" ") |> then(&{hd(&1), tl(&1)})
          end)

        assert directives["sandbox"] == [
                 "allow-scripts",
                 "allow-popups",
                 "allow-popups-to-escape-sandbox",
                 "allow-downloads"
               ]

        refute "allow-same-origin" in directives["sandbox"]
        refute "allow-top-navigation" in directives["sandbox"]
        assert directives["default-src"] == ["'self'"]
        assert directives["script-src"] == ["'self'"]
        assert directives["connect-src"] == ["'self'", "https://artifacts.example.test/_state"]
        refute policy =~ "plane.example.test/rpc"
        assert directives["frame-ancestors"] == ["https://plane.example.test"]
        assert directives["object-src"] == ["'none'"]
        assert directives["form-action"] == ["'none'"]
        assert header(response, "x-content-type-options") == "nosniff"
        assert header(response, "referrer-policy") == "no-referrer"
      end
    end

    # A page's `fetch` of its own file comes from origin `null` without the viewer's cookie
    # (measured in Chromium): it is refused, and nothing here ever answers a `null` origin
    # readably, with or without the cookie or under the version's key, so no sandboxed page
    # anywhere reads a viewer's artifact with their cookie.
    test "answers no read from a page's origin, its own files included", context do
      {cookie, _set, _to} = signed_in(context, context.ada)
      own = context.host <> "/a/#{context.artifact["id"]}/probe.js"

      as_the_page = Req.get!(own, headers: [{"origin", "null"}], redirect: false, retry: false)
      assert as_the_page.status == 401
      assert header(as_the_page, "access-control-allow-origin") == nil

      keyed =
        Req.get!(context.host <> key_path(context, cookie) <> "probe.js",
          headers: [{"origin", "null"}],
          redirect: false,
          retry: false
        )

      assert keyed.status == 200
      assert header(keyed, "access-control-allow-origin") == nil
      assert header(keyed, "access-control-allow-credentials") == nil

      for origin <- ["null", "https://plane.example.test", "https://elsewhere.example.test"] do
        response =
          Req.get!(own,
            headers: [{"origin", origin}, {"cookie", "troupe_artifact_viewer=#{cookie}"}],
            redirect: false,
            retry: false
          )

        assert response.status == 200
        assert header(response, "access-control-allow-origin") == nil
        assert header(response, "access-control-allow-credentials") == nil
      end

      preflight =
        Req.request!(
          method: :options,
          url: own,
          headers: [{"origin", "null"}, {"access-control-request-method", "GET"}],
          redirect: false,
          retry: false
        )

      assert header(preflight, "access-control-allow-origin") == nil
    end

    test "with no plane address, nothing may frame it" do
      Application.delete_env(:troupe_plane, :base_url)

      assert CSP.policy(CSP.plane_origin()) =~
               "frame-ancestors 'none'"
    end
  end

  describe "the viewer's sign-in" do
    test "is this host's own cookie, from a ticket, out of a script's reach, sent nowhere else",
         context do
      {cookie, set_cookie, to} = signed_in(context, context.ada)
      assert to == "/a/#{context.artifact["id"]}/"

      attributes =
        set_cookie |> String.split(";") |> Enum.map(&(&1 |> String.trim() |> String.downcase()))

      assert "httponly" in attributes
      assert "secure" in attributes
      assert "samesite=none" in attributes
      assert "path=/" in attributes
      refute Enum.any?(attributes, &String.starts_with?(&1, "domain="))
      assert Enum.any?(attributes, &String.starts_with?(&1, "max-age=3600"))

      response = read(context, "/a/#{context.artifact["id"]}/", cookie)
      assert response.status == 200
      assert response.body =~ "<h1>Probe</h1>"
    end

    test "a signed-out viewer is sent to the console's door for the artifact, and a forged cookie is signed out",
         context do
      id = context.artifact["id"]

      for cookie <- [
            nil,
            "forged",
            Published.viewer_cookie("ada@example.test") <> "x"
          ] do
        response = get(context, "/a/#{id}/", cookie)
        assert response.status == 302

        # The door that signs them in and comes back here, not the page about it.
        assert header(response, "location") ==
                 "https://plane.example.test/console#/artifacts/open/#{id}"
      end

      # A version's address comes back to that version; a file's, opened, to its version's entry.
      assert header(get(context, "/a/#{id}/v1/", nil), "location") ==
               "https://plane.example.test/console#/artifacts/open/#{id}/v1"

      assert header(navigate(context, "/a/#{id}/v1/style.css"), "location") ==
               "https://plane.example.test/console#/artifacts/open/#{id}/v1"

      assert header(navigate(context, "/a/#{id}/style.css"), "location") ==
               "https://plane.example.test/console#/artifacts/open/#{id}"
    end

    test "a file a page loads with no viewer named is refused with a type and a sentence, never sent to sign in",
         context do
      id = context.artifact["id"]

      for path <- ["/a/#{id}/probe.js", "/a/#{id}/v1/probe.js", "/a/#{id}/v1/style.css"],
          headers <- [[], [{"sec-fetch-mode", "no-cors"}, {"sec-fetch-dest", "script"}]] do
        response = Req.get!(context.host <> path, headers: headers, redirect: false, retry: false)
        assert response.status == 401, path
        assert header(response, "content-type") =~ "text/plain"
        assert header(response, "location") == nil
        assert response.body =~ "served to a signed-in viewer only"
        assert Req.Response.get_header(response, "set-cookie") == []
      end
    end

    test "slides: each answer to a viewer it names renews it for another hour, and one unused for the hour lapses",
         context do
      id = context.artifact["id"]
      now = System.system_time(:second)
      # Signed fifty minutes ago, at `/enter`, and in use since.
      reading = aged_cookie(context.ada.subject, now - 3000)

      for path <- ["/a/#{id}/", "/a/#{id}/probe.js", "/a/#{id}/v1/", "/a/#{id}/missing.txt"] do
        response = get(context, path, reading)
        assert response.status in [200, 303, 404], path
        [set_cookie] = Req.Response.get_header(response, "set-cookie")

        attributes =
          set_cookie
          |> String.split(";")
          |> Enum.map(&(&1 |> String.trim() |> String.downcase()))

        assert "httponly" in attributes
        assert "secure" in attributes
        assert "samesite=none" in attributes
        assert "path=/" in attributes
        refute Enum.any?(attributes, &String.starts_with?(&1, "domain="))
        assert Enum.any?(attributes, &String.starts_with?(&1, "max-age=3600"))

        # The renewed cookie is signed now, not fifty minutes ago: it holds for another hour.
        [_, renewed] = Regex.run(~r/troupe_artifact_viewer=([^;]+)/, set_cookie)
        assert {:ok, %{"s" => "ada@example.test"}} = verify_within(renewed, 600)
        assert :error = verify_within(reading, 600)
      end

      # Unused for more than the hour: sent to sign in, with no cookie renewed.
      lapsed = aged_cookie(context.ada.subject, now - 3601)
      response = get(context, "/a/#{id}/", lapsed)
      assert response.status == 302
      assert header(response, "location") == "https://plane.example.test/console#/artifacts/open/#{id}"
      assert Req.Response.get_header(response, "set-cookie") == []

      # Nobody signed in is given none either.
      assert Req.Response.get_header(get(context, "/a/#{id}/"), "set-cookie") == []
    end

    test "a ticket opens once", context do
      {:ok, %{"url" => "https://artifacts.example.test" <> path}} =
        Harness.call("artifact.open", %{"id" => context.artifact["id"]}, %{
          user: context.ada,
          platform_admin?: false
        })

      assert get(context, path).status == 303
      assert get(context, path).status == 403
      assert get(context, "/enter?ticket=forged").status == 403
      assert get(context, "/enter").status == 403
    end
  end

  # A browser that keeps this host's cookie from a sandboxed page's own requests (state
  # partitioning, blocked third-party cookies) sends the page's stylesheet and script with
  # no cookie at all, which is what these requests do.
  describe "a version's keyed address" do
    test "a page opened with the cookie is sent to its version's keyed address, whose files load with no cookie",
         context do
      {cookie, _set, to} = signed_in(context, context.ada)
      id = context.artifact["id"]

      for plain <- [to, "/a/#{id}/v1/"] do
        location = key_path(context, cookie, plain)
        assert location =~ ~r{\A/a/#{id}/v1/~[A-Za-z0-9_.-]+/\z}

        page = get(context, location)
        assert page.status == 200
        assert page.body =~ "<h1>Probe</h1>"

        script = get(context, location <> "probe.js")
        assert script.status == 200
        assert header(script, "content-type") =~ "text/javascript"
        assert script.body =~ "fetch("
        assert header(script, "cache-control") == "private, no-cache"
        assert header(script, "content-security-policy") =~ "sandbox allow-scripts"
        assert get(context, location <> "missing.css").status == 404
      end

      # A file opened as a page is sent to the same version's keyed address for that file.
      opened = navigate(context, "/a/#{id}/probe.js", cookie)
      assert opened.status == 303
      assert header(opened, "location") =~ ~r{\A/a/#{id}/v1/~[^/]+/probe\.js\z}

      # The keyed version's own address without its slash is sent to the one with.
      location = key_path(context, cookie)
      bare = get(context, String.trim_trailing(location, "/"))
      assert bare.status == 301
      assert header(bare, "location") == location
    end

    test "the key names one viewer, one artifact and one version, and who may see it is read at every request",
         context do
      id = context.artifact["id"]

      {:ok, _} =
        Harness.call(
          "artifact.publish",
          %{
            "id" => id,
            "title" => "Probe",
            "kind" => "html",
            "files" => [file("index.html", "<p>two</p>", "text/html")]
          },
          %{user: context.ada, platform_admin?: false}
        )

      {:ok, other} =
        Harness.call(
          "artifact.publish",
          %{
            "title" => "Other",
            "kind" => "html",
            "teams" => ["engineering"],
            "files" => [file("index.html", "<p>other</p>", "text/html")]
          },
          %{user: context.ada, platform_admin?: false}
        )

      ada = context.ada.subject
      assert get(context, "/a/#{id}/v1/~#{key(ada, id, 1)}/probe.js").status == 200

      # Another version, another artifact, a forged key, another salt's token, nobody's key.
      for path <- [
            "/a/#{id}/v2/~#{key(ada, id, 1)}/",
            "/a/#{other["id"]}/v1/~#{key(ada, id, 1)}/",
            "/a/#{id}/v1/~#{key(ada, id, 1)}x/probe.js",
            "/a/#{id}/v1/~#{Published.viewer_cookie(ada)}/probe.js",
            "/a/#{id}/v1/~#{key("nobody@example.test", id, 1)}/probe.js"
          ] do
        response = get(context, path)
        assert response.status == 404, path
        refute response.body =~ "Probe"
      end

      # Another viewer, who may not see it, holding a key genuinely made for them.
      assert get(context, "/a/#{id}/v1/~#{key(context.cy.subject, id, 1)}/probe.js").status == 404

      # One who leaves the team is refused at the next request under a key they still hold.
      bo = person("bo@example.test", ["engineering"])
      bo_key = "/a/#{id}/v1/~#{key(bo.subject, id, 1)}/probe.js"
      assert get(context, bo_key).status == 200
      {:ok, _} = Identity.set_memberships(bo, [])
      assert get(context, bo_key).status == 404

      # The current version's key is pinned to its number: v2 here, and v1 is not it.
      {cookie, _set, _to} = signed_in(context, context.ada)
      assert key_path(context, cookie) =~ ~r{\A/a/#{id}/v2/~}
    end

    test "past its hour, a file the open page loads is refused with the reason, and the page reopened gets a fresh key",
         context do
      id = context.artifact["id"]
      {cookie, _set, _to} = signed_in(context, context.ada)
      old = key(context.ada.subject, id, 1, System.system_time(:second) - 3601)

      # Not slid: the open page's next file is refused, with a type and a sentence.
      script = get(context, "/a/#{id}/v1/~#{old}/probe.js", cookie)
      assert script.status == 401
      assert header(script, "content-type") =~ "text/plain"
      assert script.body =~ "reload the page"
      assert Req.Response.get_header(script, "set-cookie") == []

      # Reloaded, with the cookie naming the viewer: a fresh key for the same version.
      reloaded = get(context, "/a/#{id}/v1/~#{old}/", cookie)
      assert reloaded.status == 303
      fresh = header(reloaded, "location")
      assert fresh =~ ~r{\A/a/#{id}/v1/~[^/]+/\z}
      refute fresh =~ old
      assert get(context, fresh <> "probe.js").status == 200

      # A file of it opened as a page goes round the same way.
      assert navigate(context, "/a/#{id}/v1/~#{old}/probe.js", cookie).status == 303

      # Reloaded with no cookie: to sign in, as the plain address is.
      assert header(get(context, "/a/#{id}/v1/~#{old}/"), "location") ==
               "https://plane.example.test/console#/artifacts/open/#{id}/v1"
    end
  end

  describe "what it serves" do
    test "the current version at its address, and each version at its own", context do
      id = context.artifact["id"]

      {:ok, _} =
        Harness.call(
          "artifact.publish",
          %{
            "id" => id,
            "title" => "Probe",
            "kind" => "html",
            "files" => [file("index.html", "<p>two</p>", "text/html")]
          },
          %{user: context.ada, platform_admin?: false}
        )

      {cookie, _set, _to} = signed_in(context, context.ada)
      assert read(context, "/a/#{id}/", cookie).body == "<p>two</p>"
      assert read(context, "/a/#{id}/v1/", cookie).body =~ "<h1>Probe</h1>"
      assert get(context, "/a/#{id}/v1/probe.js", cookie).body =~ "fetch("

      assert header(get(context, "/a/#{id}/v1/probe.js", cookie), "content-type") =~
               "text/javascript"

      assert get(context, "/a/#{id}/probe.js", cookie).status == 404
      assert get(context, "/a/#{id}/v9/", cookie).status == 404
      assert get(context, "/a/#{id}", cookie).status == 301
    end

    test "a viewer who may not see it is told there is none, as for one that is not there",
         context do
      cookie = Published.viewer_cookie(context.cy.subject)
      assert get(context, "/a/#{context.artifact["id"]}/", cookie).status == 404
      assert get(context, "/a/art-nonexistent/", cookie).status == 404

      # And one who leaves the profile's team, at their next request.
      bo = person("bo@example.test", ["engineering"])
      {bo_cookie, _set, _to} = signed_in(context, bo)
      assert read(context, "/a/#{context.artifact["id"]}/", bo_cookie).status == 200
      {:ok, _} = Identity.set_memberships(bo, [])
      assert get(context, "/a/#{context.artifact["id"]}/", bo_cookie).status == 404
    end

    test "nothing of the plane's answers here", context do
      {cookie, _set, _to} = signed_in(context, context.ada)

      for path <- ["/rpc", "/admin", "/console/", "/.well-known/troupe", "/v1/relay/watch", "/"] do
        assert get(context, path, cookie).status == 404, path
      end

      response =
        Req.post!(context.host <> "/rpc",
          json: %{"method" => "me"},
          redirect: false,
          retry: false
        )

      assert response.status == 404
    end

    test "the plane's own listener serves no artifact", context do
      {:ok, {_address, port}} = Endpoint.server_info(:http)

      response =
        Req.get!("http://127.0.0.1:#{port}/a/#{context.artifact["id"]}/",
          redirect: false,
          retry: false
        )

      assert response.status == 404
      refute inspect(response.body) =~ "Probe"
    end

    test "a Markdown document is rendered here, highlighted, its diagram drawn, its HTML only text",
         context do
      markdown = """
      # Findings

      Some **bold** text and a [link](https://example.test/x) and [a trap](javascript:alert(1)).

      ![Logo](https://cdn.example.test/logo.png)

      <script>alert(1)</script>

      ```elixir
      def hello, do: "world" # greets
      ```

      ```mermaid
      graph LR
        A[Start] --> B{Ok?}
        B -->|yes| C(Done)
      ```
      """

      {:ok, doc} =
        Harness.call(
          "artifact.publish",
          %{
            "title" => "Notes",
            "kind" => "markdown",
            "teams" => ["engineering"],
            "files" => [file("index.md", markdown, "text/markdown")]
          },
          %{user: context.ada, platform_admin?: false}
        )

      cookie = Published.viewer_cookie("ada@example.test")
      response = read(context, "/a/#{doc["id"]}/", cookie)
      assert response.status == 200
      assert header(response, "content-type") =~ "text/html"
      body = response.body

      assert body =~ ~s(<h1 id="findings">Findings</h1>)
      assert body =~ "<strong>bold</strong>"
      assert body =~ ~s(<a href="https://example.test/x">link</a>)
      refute body =~ ~s(href="javascript:)
      assert body =~ "An image from cdn.example.test is not shown: this page shows only its own files"
      refute body =~ "logo.png"
      refute body =~ "<script>"
      assert body =~ "&lt;script&gt;alert(1)&lt;/script&gt;"
      assert body =~ ~s(<span class="k">def</span>)
      assert body =~ ~s(<span class="s">&quot;world&quot;</span>)
      assert body =~ ~s(<span class="c"># greets</span>)
      assert body =~ ~s(<svg class="mermaid")
      assert body =~ ">Start</text>"
      assert body =~ ">yes</text>"
      assert body =~ ~s(href="/_/document.css")

      assert get(context, "/_/document.css").status == 200
    end

    test "switched off, nothing is served", context do
      {cookie, _set, _to} = signed_in(context, context.ada)
      {:ok, _} = Settings.put("artifacts_enabled", "false", "root")
      assert get(context, "/a/#{context.artifact["id"]}/", cookie).status == 404
    end
  end
end
