defmodule Troupe.Plane.ViewsTest do
  @moduledoc """
  A session's views (#1350): a server's `ui://` page and an artifact with the bridge's
  manifest, kept bound to the session and served on the artifacts host under its policy,
  `connect-src` adding what the view declared and nothing else.

  Over a real socket against the host's own listener, as `ArtifactsHostTest` holds the
  artifacts' policy: the header a browser enforces is what is checked here, and that a
  browser refuses the undeclared `fetch` under it is the policy's; the pull request walks it
  in a browser.
  """

  use Troupe.Plane.DataCase, async: false

  alias Troupe.ObjectStore
  alias Troupe.Plane.{Harness, Sessions, Views}
  alias Troupe.Plane.Web.Artifacts
  alias Troupe.Plane.Web.Artifacts.CSP

  @moduletag timeout: 60_000

  @page """
  <!doctype html><html><head><title>Notes</title>
  <script type="application/json" id="data">{"kept": true}</script>
  <script>window.first = 1</script></head>
  <body><button id="add">Add</button>
  <script type="module">fetch("https://api.example.test/notes"); fetch("https://elsewhere.example.test/x")</script>
  </body></html>
  """

  setup do
    Application.put_env(:troupe_plane, :base_url, "https://plane.example.test")
    Application.put_env(:troupe_plane, :artifacts, url: "https://artifacts.example.test")

    on_exit(fn ->
      Application.delete_env(:troupe_plane, :base_url)
      Application.delete_env(:troupe_plane, :artifacts)
      ObjectStore.delete_prefix(ObjectStore.from_env(), "artifacts/")
    end)

    team = team_with_grant("engineering", "dev", name: "engineering")
    ada = person("ada@example.test", ["engineering"])
    cy = person("cy@example.test", [])
    {:ok, session} = Sessions.create(%{id: "s-ada-v", owner_subject: ada.subject, profile: "dev", team_id: team.id})

    {:ok, pid} =
      start_supervised({Bandit, plug: Artifacts, scheme: :http, ip: {127, 0, 0, 1}, port: 0, startup_log: false})

    {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)
    %{host: "http://127.0.0.1:#{port}", ada: ada, cy: cy, session: session}
  end

  defp server_view(session, extra \\ %{}) do
    Views.publish(
      session,
      Map.merge(
        %{
          "server" => "notes",
          "tool" => "show_notes",
          "call_id" => "call-1",
          "uri" => "ui://notes/board",
          "html" => @page,
          "connect_domains" => ["https://api.example.test"]
        },
        extra
      )
    )
  end

  defp open(user, id), do: Harness.call("view.open", %{"id" => id}, %{user: user, platform_admin?: false})

  defp get(context, url) do
    "https://artifacts.example.test" <> path = url
    Req.get!(context.host <> path, redirect: false, retry: false)
  end

  defp header(response, name), do: response |> Req.Response.get_header(name) |> List.first()

  describe "a server's view" do
    test "takes each inline script that runs out into a file of its own, and leaves data where it is", %{session: session} do
      assert {:ok, %{"id" => "vw_" <> _ = id}} = server_view(session)
      [view] = Views.of_session(session.id)
      assert view.id == id

      [page, first, module] = view.files
      assert page["path"] == "index.html"
      assert page["text"] =~ ~s(<script type="application/json" id="data">{"kept": true}</script>)
      assert page["text"] =~ ~s(<script src="./script-1.js"></script>)
      assert page["text"] =~ ~s(<script src="./script-2.js" defer></script>)
      refute page["text"] =~ "window.first"
      assert first == %{"path" => "script-1.js", "content_type" => "text/javascript; charset=utf-8", "text" => "window.first = 1"}
      assert module["text"] =~ ~s[fetch("https://api.example.test/notes")]
    end

    test "says what its policy will still block: an undeclared connection, never a declared one", %{session: session} do
      assert {:ok, %{"blocked" => blocked}} = server_view(session)

      assert [%{"file" => "script-2.js", "kind" => "connect", "reference" => "https://elsewhere.example.test/x"}] =
               blocked
    end

    test "refuses a declaration that would widen the policy past one site", %{session: session} do
      for declared <- ["*", "https:", "https://api.example.test/path", "http://api.example.test", "'self'", "https://a b"] do
        assert {:error, %{data: %{field: "connect_domains"}}} = server_view(session, %{"connect_domains" => [declared]}),
               declared
      end

      assert {:error, %{data: %{field: "uri"}}} = server_view(session, %{"uri" => "https://notes.example.test/"})
      assert Views.of_session(session.id) == []
    end

    test "is served at the address view.open gives, connect-src naming what it declared", context do
      {:ok, %{"id" => id}} = server_view(context.session)
      assert {:ok, opened} = open(context.ada, id)
      assert %{"session_id" => "s-ada-v", "kind" => "server", "server" => "notes", "tool" => "show_notes", "call_id" => "call-1"} = opened
      assert opened["link"] == "https://plane.example.test/console#/views/#{id}"

      page = get(context, opened["url"])
      assert page.status == 200
      assert header(page, "content-type") =~ "text/html"
      policy = header(page, "content-security-policy")
      assert policy == CSP.policy("https://plane.example.test", ["https://api.example.test"])
      assert policy =~ "connect-src 'self' https://artifacts.example.test/_state https://api.example.test;"
      assert policy =~ "script-src 'self';"
      refute policy =~ "allow-same-origin"
      assert header(page, "cache-control") == "no-store"

      script = get(context, opened["url"] <> "script-1.js")
      assert script.status == 200
      assert script.body == "window.first = 1"
      assert get(context, opened["url"] <> "nothing.js").status == 404
    end

    test "a view that declares nothing has the artifacts' policy exactly", context do
      {:ok, %{"id" => id}} = server_view(context.session, %{"connect_domains" => []})
      {:ok, %{"url" => url}} = open(context.ada, id)
      assert header(get(context, url), "content-security-policy") == CSP.policy("https://plane.example.test")
    end

    test "opens for nobody who may not see the session, and its address only for whom it was signed", context do
      {:ok, %{"id" => id}} = server_view(context.session)
      assert {:error, %{message: "not_found"}} = open(context.cy, id)
      assert {:error, %{message: "not_found"}} = open(context.ada, "vw_nothing")

      {:ok, %{"url" => url}} = open(context.ada, id)
      forged = String.replace(url, ~r{/ui/[^/]+/}, "/ui/forged/")
      assert get(context, forged).status == 404
    end

    test "goes with its session", context do
      {:ok, %{"id" => id}} = server_view(context.session)
      {:ok, %{"url" => url}} = open(context.ada, id)
      Repo.delete!(context.session)
      assert Views.of_session("s-ada-v") == []
      assert get(context, url).status == 404
    end
  end

  describe "an artifact's view" do
    defp publish(user, files) do
      Troupe.Plane.Artifacts.publish(user, %{
        "title" => "Board",
        "kind" => "html",
        "files" =>
          for {path, body} <- files do
            %{"path" => path, "bytes" => Base.encode64(body), "content_type" => MIME.from_path(path)}
          end
      })
    end

    test "is made from a version holding the bridge's manifest, and serves the artifact's files", context do
      {:ok, published} =
        publish(context.ada, [
          {"index.html", ~s(<html><body><script src="app.js"></script></body></html>)},
          {"app.js", "window.app = 1"},
          {"mcp-app.json", ~s({"bridge": "mcp-apps", "server": "notes"})}
        ])

      assert %{"id" => id, "server" => "notes"} = Views.from_artifact(context.session, context.ada, published)
      assert {:ok, %{"kind" => "artifact", "url" => url}} = open(context.ada, id)

      page = get(context, url)
      assert page.status == 200
      assert page.body =~ ~s(<script src="app.js">)
      assert header(page, "content-security-policy") == CSP.policy("https://plane.example.test")
      assert get(context, url <> "app.js").body == "window.app = 1"
    end

    test "is none without the manifest, and says what is wrong with one that does not declare the bridge", context do
      {:ok, plain} = publish(context.ada, [{"index.html", "<p>Plain</p>"}])
      assert Views.from_artifact(context.session, context.ada, plain) == nil

      {:ok, wrong} = publish(context.ada, [{"index.html", "<p>Wrong</p>"}, {"mcp-app.json", ~s({"server": "notes"})}])
      assert %{"error" => sentence} = Views.from_artifact(context.session, context.ada, wrong)
      assert sentence =~ ~s("bridge": "mcp-apps")
      assert Views.of_session(context.session.id) == []
    end
  end

  describe "the code editor (#1351)" do
    test "editor.open names its page on the artifacts host, to anybody signed in, and nothing without a host", context do
      assert {:ok, %{"url" => "https://artifacts.example.test/editor/"}} =
               Harness.call("editor.open", %{}, %{user: context.cy, platform_admin?: false})

      assert Harness.methods()["editor.open"] == :observe

      Application.put_env(:troupe_plane, :artifacts, url: "")

      assert {:error, %{message: "unavailable", data: %{reason: reason}}} =
               Harness.call("editor.open", %{}, %{user: context.ada, platform_admin?: false})

      assert reason =~ "artifacts host"
    end

    test "is served there under the artifacts' policy, its script a classic one, and nothing else under /editor/", context do
      {:ok, %{"url" => url}} = Harness.call("editor.open", %{}, %{user: context.ada, platform_admin?: false})

      page = get(context, url)
      assert page.status == 200
      assert header(page, "content-type") =~ "text/html"
      assert header(page, "content-security-policy") == CSP.policy("https://plane.example.test")
      refute header(page, "content-security-policy") =~ "allow-same-origin"
      assert page.body =~ ~s(<script src="editor.js" defer></script>)
      refute page.body =~ ~s(type="module")

      script = get(context, url <> "editor.js")
      assert script.status == 200
      assert header(script, "content-type") =~ "javascript"
      assert header(script, "cache-control") == "no-cache"
      assert script.body =~ "troupe/fs.upload"

      assert get(context, url <> "editor.css").status == 200
      assert get(context, url <> "../ui/x/").status == 404
      assert get(context, url <> "secrets.json").status == 404
      assert get(context, url <> "editor.js/x").status == 404
      assert get(context, String.trim_trailing(url, "/")).status == 301
    end
  end

  describe "the policy's declared origins" do
    test "an origin is a scheme, a host and a port, and a subdomain pattern covers subdomains alone" do
      assert CSP.origin("https://API.example.test/") == {:ok, "https://api.example.test"}
      assert CSP.origin("wss://live.example.test:8443") == {:ok, "wss://live.example.test:8443"}
      assert CSP.origin("https://*.example.test") == {:ok, "https://*.example.test"}
      assert CSP.origin("http://localhost:4000") == {:ok, "http://localhost:4000"}

      assert CSP.connects?(["https://api.example.test"], "https://api.example.test/notes?x=1")
      refute CSP.connects?(["https://api.example.test"], "https://api.example.test:8443/notes")
      refute CSP.connects?(["https://api.example.test"], "http://api.example.test/notes")
      assert CSP.connects?(["https://*.example.test"], "https://a.example.test/")
      refute CSP.connects?(["https://*.example.test"], "https://example.test/")
    end
  end
end
