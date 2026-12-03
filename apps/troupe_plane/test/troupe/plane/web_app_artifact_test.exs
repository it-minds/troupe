defmodule Troupe.Plane.WebAppArtifactTest do
  @moduledoc """
  A web app built where commands run and published as its files (#1352): the
  `web-app-artifact` skill's template, built with its own settings into
  `test/fixtures/web_app_artifact/` (two React components, a stylesheet and a font file;
  `node scripts/artifact-template-check.mjs` rebuilds it), publishes with nothing the
  artifacts host blocks. Beside it, what the host blocks of a bundler's default output,
  which is why the template's settings are what they are.

  Against the development MinIO, as `ArtifactBlockedReferencesTest` is.
  """

  use Troupe.Plane.DataCase, async: false

  alias Troupe.ObjectStore
  alias Troupe.Plane.{Admin, Harness}
  alias Troupe.Plane.Artifacts.Blocked

  @moduletag timeout: 60_000

  @built Path.expand("../../fixtures/web_app_artifact", __DIR__)

  setup do
    Application.put_env(:troupe_plane, :artifacts, url: "https://artifacts.example.test")

    on_exit(fn ->
      Application.delete_env(:troupe_plane, :artifacts)
      ObjectStore.delete_prefix(ObjectStore.from_env(), "artifacts/")
    end)

    _engineering = team_with_grant("engineering", "dev", name: "engineering")
    %{ada: person("ada@example.test", ["engineering"])}
  end

  # The built files as the publish tool sends them: each path below `dist/`, its type
  # from its name.
  defp built_files do
    @built
    |> File.ls!()
    |> Enum.sort()
    |> Enum.map(fn path ->
      %{
        "path" => path,
        "content_type" => MIME.from_path(path),
        "bytes" => Base.encode64(File.read!(Path.join(@built, path)))
      }
    end)
  end

  test "the template's build publishes with nothing the host blocks", %{ada: ada} do
    files = built_files()
    assert Enum.map(files, & &1["path"]) == ["app.css", "app.js", "index.html"]

    assert {:ok, artifact} =
             Harness.call(
               "artifact.publish",
               %{
                 "title" => "Web app",
                 "kind" => "html",
                 "teams" => ["engineering"],
                 "files" => files
               },
               %{user: ada, platform_admin?: Admin.actor_for(ada).role == :platform_admin}
             )

    assert artifact["blocked"] == []
    assert artifact["blocked_count"] == 0
  end

  test "the build loads its font as a data: address and its script as a classic one" do
    css = File.read!(Path.join(@built, "app.css"))
    html = File.read!(Path.join(@built, "index.html"))

    assert css =~ "@font-face"
    assert css =~ "url(data:font/woff2;base64,"
    assert html =~ ~s(<script src="app.js" defer></script>)
    refute html =~ "type=\"module\""
    refute html =~ "crossorigin"
  end

  describe "a bundler's default output" do
    test "Vite's page loads its script as a module and both files in CORS mode, which the sandbox refuses, from the site's root, which misses the artifact" do
      page = """
      <!doctype html>
      <html lang="en">
        <head>
          <script type="module" crossorigin src="/assets/index-BDaM5tbp.js"></script>
          <link rel="stylesheet" crossorigin href="/assets/index-BKyGvWyT.css">
        </head>
        <body><div id="root"></div></body>
      </html>
      """

      assert page |> scan("index.html", "text/html") |> Enum.sort() == [
               {"read", "/assets/index-BDaM5tbp.js"},
               {"read", "/assets/index-BKyGvWyT.css"},
               {"root_relative", "/assets/index-BDaM5tbp.js"},
               {"root_relative", "/assets/index-BKyGvWyT.css"}
             ]
    end

    test "a font written as a file of its own is a read the sandbox refuses, in Vite's and esbuild's" do
      vite =
        "@font-face{font-family:Figtree;src:url(/assets/figtree-g7Dtegnw.woff2)format(\"woff2\")}"

      esbuild =
        ~s|@font-face { font-family: "Figtree"; src: url("./figtree-PORFSHKN.woff2") format("woff2"); }|

      assert scan(vite, "index.css", "text/css") == [
               {"root_relative", "/assets/figtree-g7Dtegnw.woff2"},
               {"read", "/assets/figtree-g7Dtegnw.woff2"}
             ]

      assert scan(esbuild, "main.css", "text/css") == [{"read", "./figtree-PORFSHKN.woff2"}]
    end

    test "Vite's preload helper reads each file it preloads with fetch" do
      script = "function n(e){if(e.ep)return;e.ep=!0;let n=t(e);fetch(e.href,n)}"
      assert [{"read", "fetch(e.href,n)"}] = scan(script, "index.js", "text/javascript")
    end
  end

  defp scan(body, path, type),
    do: path |> Blocked.scan(type, body) |> Enum.map(&{&1["kind"], &1["reference"]})
end
