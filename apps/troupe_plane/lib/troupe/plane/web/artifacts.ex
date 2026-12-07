defmodule Troupe.Plane.Web.Artifacts do
  @moduledoc """
  The artifacts host (#62): where a published artifact is read, on an origin of its own and
  a port of its own, and nothing else.

      GET /enter?ticket=<t>           a ticket from `artifact.open`, for the cookie, then the artifact
      GET /a/<id>/                    the current version
      GET /a/<id>/<path>              a file of the current version
      GET /a/<id>/v<n>/[<path>]       a version, and its files
      GET /a/<id>/v<n>/~<key>/[<path>]  the same under the viewer's key, where a page is read
      GET /s/<token>                  a link: its role for the viewer signed in here, then the artifact
      GET /s/<token>/[<path>]         a public link's artifact, where public links are on
      GET /p/<nonce>/[<path>]         an edit's preview, which the console frames
      GET /t/<token>                  a version's picture for a gallery card (`thumbnail_url`)
      GET /ui/<address>/[<path>]      a session's view, framed by a client (`Troupe.Plane.Views`)
      GET /editor/[<file>]            the code editor a client frames over a session's files
      GET /_/document.css             the stylesheet a Markdown artifact's page uses
      GET|PUT /_state?a=&v=&k=        a page's shared state, under its version's key (or `?ui=`, a view's address)
      GET /_bridge.js                 the script a page reads and saves its shared state with
      GET /healthz                    liveness

  **A page's shared state** (`Troupe.Plane.Artifacts.States`) is the one thing a page may
  read and write here in CORS mode: `/_state`, named in `connect-src`, answered to any origin
  (`*`, never with credentials) since the page's own key, in the query, is what admits it,
  checked as its files' key is and again whether its viewer may open the artifact. The
  script at `/_bridge.js` reads that key off the page's address, so a page loads it with one
  `<script src="/_bridge.js">` and does not build the request itself.

  **What an artifact can touch: nothing.** Every answer carries `CSP.policy/0`: the page runs
  sandboxed, in an origin of no site at all, so it cannot read a cookie (this host's or
  anybody's), cannot read an answer from this host or any other, and cannot connect
  anywhere but here; scripts are only its own files, never inline; and only the plane's own
  pages may frame it. And this host is not the plane's: it is another listener on another
  port, behind an Ingress for another hostname, with no route to `/rpc`, the console or the
  plane's cookie. The plane's token never reaches it (the console keeps that to itself) and
  the plane's cookie is never sent to it (it is the plane's host's, host-only).

  **Who reads it.** The viewer this host's own cookie names, and only while they may see
  the artifact now, as `Artifacts.visible/3` reads it at every request. The cookie comes from
  `/enter`, which takes a ticket the plane signed for a signed-in person a minute ago and
  nobody has redeemed, so the only way onto this host is through the plane. The cookie lasts
  an hour from the viewer's last request here, each answer renewing it. A viewer with no
  cookie, or an expired one, is sent to the console's door for that artifact (and that
  version), which signs them in and comes straight back here with a fresh ticket, rather
  than to the artifact's page in the console, which is a page about it and not it.

  **A page's files need no cookie.** A sandboxed page is a document of no site, and a browser
  that keeps cookies to the site a page is opened from (or blocks those of another) does not
  send this host's cookie with the page's own stylesheet and script. So a page opened at its
  plain address, the cookie naming the viewer, is sent on to its version's keyed address,
  `/a/<id>/v<n>/~<key>/`: the key, signed for that viewer, that artifact and that version, is
  in the path, so every relative reference carries it. It opens that version's files to that
  viewer for an hour from the page's load and nothing else, is never renewed, and is checked
  as the cookie is, at every request. A file asked for with no viewer named is a 401 with a
  sentence, never the sign-in redirect, which a browser would report as a file of no type.

  **A link** (`/s/<token>`) is the same door: a viewer signed in here is given its role and
  opens the artifact; anybody else is sent to the console with the link, which signs them in
  at the plane and spends it for them there. Only a public link, which exists while an
  administrator allows them, opens without a sign-in, and then under its own address, so
  nothing it serves carries a cookie. An edit's preview (`/p/<nonce>/`) is served under the
  same policy and checked against who may put, at every request.

  **A card's picture** (`/t/<token>`) is the one thing here a gallery draws: an image its
  publisher sent, served with its own type, under the same policy, never a page. A gallery's
  `<img>` carries no cookie of this host's, so the signed address is its key; it names the
  person it was made for, lasts two hours at most, and whether they may still see the
  artifact is read at every request.
  """

  use Plug.Router

  alias Troupe.Plane.Artifacts
  alias Troupe.Plane.Artifacts.Markdown
  alias Troupe.Plane.Views
  alias Troupe.Plane.Web.Artifacts.CSP

  @cookie "troupe_artifact_viewer"
  @editor_files ~w(index.html editor.js editor.css)

  plug(CSP)
  plug(Plug.Head)
  plug(:match)
  plug(:dispatch)

  get("/healthz", do: send_resp(conn, 200, "ok"))

  get "/_/document.css" do
    conn
    |> put_resp_content_type("text/css")
    |> put_resp_header("cache-control", "public, max-age=3600")
    |> send_resp(200, stylesheet())
  end

  # A ticket in, this host's cookie out, and on to what it opens. A ticket that is forged,
  # old or spent is a 403 with a sentence, never a cookie.
  get "/enter" do
    conn = Plug.Conn.fetch_query_params(conn)

    case Artifacts.redeem(conn.query_params["ticket"]) do
      {:ok, %{subject: subject, id: id, version: version}} ->
        to = if version, do: "/a/#{id}/v#{version}/", else: "/a/#{id}/"

        conn
        |> put_resp_cookie(@cookie, Artifacts.viewer_cookie(subject), cookie_options())
        |> put_resp_header("location", to)
        |> send_resp(303, "")

      :error ->
        text(
          conn,
          403,
          "This link has been used, or is more than a minute old. Open the artifact again from the console."
        )
    end
  end

  # A version's address ends in a slash, as a directory's does, so the page's own relative
  # links resolve within it; one without is sent to the one with.
  get "/a/:id/*rest" do
    cond do
      not Artifacts.enabled?() ->
        not_found(conn)

      directory?(rest) and not String.ends_with?(conn.request_path, "/") ->
        conn |> put_resp_header("location", conn.request_path <> "/") |> send_resp(301, "")

      true ->
        case keyed_address(rest) do
          {:ok, n, key, path} -> keyed(conn, id, n, key, path)
          :plain -> serve(conn, id, rest)
        end
    end
  end

  # A link's own address. Signed in here, the viewer takes its role and goes to the
  # artifact; not, to the console, which signs them in at the plane and spends it there.
  # A public one is the artifact itself, under the link's address.
  get "/s/:token/*rest" do
    case Artifacts.link?(token) do
      {:ok, :public} when rest == [] ->
        if String.ends_with?(conn.request_path, "/"),
          do: public(conn, token, nil),
          else: conn |> put_resp_header("location", "/s/#{token}/") |> send_resp(301, "")

      {:ok, :public} ->
        public(conn, token, join(rest))

      {:ok, :signed_in} ->
        enter_by_link(conn, token)

      :error ->
        not_found(conn)
    end
  end

  # An edit's preview: the edited file over the version it was made on. Its address is its
  # key for an hour, and whether its person may still put is read at every request.
  get "/p/:nonce/*rest" do
    if rest == [] and not String.ends_with?(conn.request_path, "/") do
      conn |> put_resp_header("location", conn.request_path <> "/") |> send_resp(301, "")
    else
      case Artifacts.preview_file(nonce, join(rest)) do
        {:ok, found} -> answer(conn, found)
        :error -> not_found(conn)
      end
    end
  end

  # A card's picture, at the address a row of `artifact.list` gave its person.
  get "/t/:token" do
    case Artifacts.enabled?() && Artifacts.thumbnail(token) do
      {:ok, %{content_type: type, body: body}} ->
        conn
        |> put_resp_header("content-type", type)
        |> put_resp_header("cache-control", "private, max-age=3600")
        |> send_resp(200, body)

      _none ->
        not_found(conn)
    end
  end

  # A session's view, at the address `view.open` gave a person who may see the session: the
  # key, since a client frames it and a browser may withhold this host's cookie from a frame.
  # Under this host's policy, `connect-src` adding the origins the view declared.
  get "/ui/:address/*rest" do
    if rest == [] and not String.ends_with?(conn.request_path, "/") do
      conn |> put_resp_header("location", conn.request_path <> "/") |> send_resp(301, "")
    else
      case Views.file(address, join(rest)) do
        {:ok, %{found: found, connect: connect}} ->
          conn
          |> put_resp_header("content-security-policy", CSP.policy(CSP.plane_origin(), connect))
          |> register_before_send(&put_resp_header(&1, "cache-control", "no-store"))
          |> view(found)

        :error ->
          not_found(conn)
      end
    end
  end

  # The code editor (#1351): the same three files for everybody, built from the GUI's
  # `apps/editor` and committed under `priv/static/editor`, served under this host's policy
  # like any page here. It holds nothing of anybody's: a client frames it and hands it a
  # session's file over the bridge, so no cookie or address is asked for. Its file names
  # change with no release, so a browser asks again each time.
  get "/editor/*rest" do
    case rest do
      [] ->
        if String.ends_with?(conn.request_path, "/"),
          do: editor(conn, "index.html"),
          else:
            conn |> put_resp_header("location", conn.request_path <> "/") |> send_resp(301, "")

      [file] when file in @editor_files ->
        editor(conn, file)

      _other ->
        not_found(conn)
    end
  end

  # A page's shared state, read and saved by the page's own key. The page is of no site, so
  # its requests here are another origin's: answered to any origin, never with credentials,
  # the key in the query being what admits it; a save's preflight is answered first.
  options "/_state" do
    conn |> state_cors() |> put_resp_header("access-control-max-age", "600") |> send_resp(204, "")
  end

  get "/_state" do
    conn = conn |> Plug.Conn.fetch_query_params() |> state_cors()

    with {:ok, id, viewer} <- state_viewer(conn.query_params),
         {:ok, row} <- Artifacts.state(id, viewer) do
      state_json(conn, 200, row)
    else
      refused -> state_refused(conn, refused)
    end
  end

  put "/_state" do
    conn = conn |> Plug.Conn.fetch_query_params() |> state_cors()

    with {:ok, id, viewer} <- state_viewer(conn.query_params),
         {:ok, %{"version" => version} = sent} <- state_sent(conn),
         {:ok, row} <- Artifacts.put_state(id, viewer, sent["document"], version) do
      state_json(conn, 200, row)
    else
      refused -> state_refused(conn, refused)
    end
  end

  # The one script a page loads from the host's root rather than its own files: it carries
  # nothing of anybody's, so it is cached a while.
  get "/_bridge.js" do
    conn
    |> put_resp_header("content-type", "text/javascript; charset=utf-8")
    |> put_resp_header("cache-control", "public, max-age=300")
    |> send_resp(200, bridge())
  end

  match(_, do: not_found(conn))

  # -- a page's shared state ------------------------------------------------------------

  # Who the state request is from, and for which artifact: a version's key, `a` its artifact,
  # `v` its version and `k` the key, as the page's own address carries them; or a view's
  # address, `ui`. A key past its hour is said so, to reload; anything forged is a 404.
  defp state_viewer(%{"a" => id, "v" => n, "k" => key})
       when is_binary(id) and is_binary(n) and is_binary(key) do
    with {number, ""} <- Integer.parse(n),
         {:ok, viewer} <- Artifacts.files_viewer(key, id, number) do
      {:ok, id, viewer}
    else
      :expired -> :expired
      _no -> :not_found
    end
  end

  defp state_viewer(%{"ui" => address}) do
    case Views.artifact_viewer(address) do
      {:ok, id, viewer} -> {:ok, id, viewer}
      :error -> :not_found
    end
  end

  defp state_viewer(_params), do: :not_found

  defp state_sent(conn) do
    case Plug.Conn.read_body(conn, length: Artifacts.States.max_bytes() + 64 * 1024) do
      {:ok, body, _conn} ->
        case Jason.decode(body) do
          {:ok, %{"version" => _} = sent} -> {:ok, sent}
          _other -> :bad_body
        end

      {:more, _partial, _conn} ->
        :too_large

      {:error, _reason} ->
        :bad_body
    end
  end

  defp state_cors(conn) do
    conn
    |> put_resp_header("access-control-allow-origin", "*")
    |> put_resp_header("access-control-allow-methods", "GET, PUT")
    |> put_resp_header("access-control-allow-headers", "content-type")
  end

  defp state_json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> put_resp_header("cache-control", "no-store")
    |> send_resp(status, Jason.encode!(body))
  end

  defp state_refused(conn, :expired),
    do:
      state_error(
        conn,
        401,
        "expired",
        "This page's key has expired: reload the page to read its state again."
      )

  defp state_refused(conn, :bad_body),
    do: state_error(conn, 400, "invalid", "A save is JSON: {\"document\": ..., \"version\": n}.")

  defp state_refused(conn, :too_large),
    do:
      state_error(
        conn,
        413,
        "too_large",
        "An artifact's state is at most #{div(Artifacts.States.max_bytes(), 1024)} KiB of JSON."
      )

  defp state_refused(
         conn,
         {:error,
          %Troupe.Protocol.Error{
            message: "conflict",
            data: %{"reason" => "version_mismatch"} = now
          }}
       ),
       do: state_json(conn, 409, Map.put(now, "error", "version_mismatch"))

  defp state_refused(
         conn,
         {:error, %Troupe.Protocol.Error{message: "invalid_params", data: data}}
       ),
       do:
         state_error(
           conn,
           400,
           "invalid",
           data[:reason] || "That is not a save this route takes."
         )

  defp state_refused(conn, {:error, %Troupe.Protocol.Error{message: "forbidden", data: data}}),
    do: state_error(conn, 403, "forbidden", data[:reason] || "Saving is not yours to do here.")

  defp state_refused(conn, _not_found),
    do:
      state_error(
        conn,
        404,
        "not_found",
        "There is no such artifact here, or it is not yours to see."
      )

  defp state_error(conn, status, error, sentence),
    do: state_json(conn, status, %{"error" => error, "reason" => sentence})

  @bridge_file Path.expand("../../../../priv/static/bridge.js", __DIR__)
  @external_resource @bridge_file
  @bridge File.read!(@bridge_file)

  defp bridge, do: @bridge

  # A server's view's file is kept as text with its type; an artifact's is the artifact's.
  defp view(conn, %{raw: true, content_type: type, body: body}),
    do: conn |> put_resp_header("content-type", type) |> send_resp(200, body)

  defp view(conn, found), do: answer(conn, found)

  defp editor(conn, file) do
    conn
    |> put_resp_header("content-type", MIME.from_path(file) <> "; charset=utf-8")
    |> put_resp_header("cache-control", "no-cache")
    |> send_file(200, Path.join([:code.priv_dir(:troupe_plane), "static", "editor", file]))
  end

  defp public(conn, token, path) do
    case Artifacts.public(token, path) do
      {:ok, found} -> answer(conn, found)
      :error -> not_found(conn)
    end
  end

  defp enter_by_link(conn, token) do
    conn = Plug.Conn.fetch_cookies(conn)

    with {:ok, viewer} <- Artifacts.viewer(conn.cookies[@cookie]),
         {:ok, id} <- Artifacts.use_link(token, viewer) do
      conn |> renew(viewer) |> put_resp_header("location", "/a/#{id}/") |> send_resp(303, "")
    else
      _not_here ->
        case Artifacts.console_url() do
          nil ->
            text(
              conn,
              401,
              "Sign in to your Troupe plane's console, and open this link again from there."
            )

          console ->
            conn
            |> put_resp_header("location", "#{console}#/artifacts/link/#{token}")
            |> send_resp(302, "")
        end
    end
  end

  # -- serving ------------------------------------------------------------------------

  # A plain address, which the cookie names the viewer at. A page opened there (the entry, or
  # any file navigated to) is sent on to its version's keyed address, so what it loads by a
  # relative reference carries the key and needs no cookie: a browser that keeps this host's
  # cookie from a sandboxed page's own requests still loads its stylesheet and script. A file
  # asked for with the cookie, by a page opened before there were keys, is served as it was.
  # Signed out, a page is sent to sign in, and a file is refused with a sentence: a redirect
  # to the console answering a stylesheet is reported by the browser as a wrong type.
  defp serve(conn, id, rest) do
    conn = Plug.Conn.fetch_cookies(conn)
    {version, path} = address(rest)
    page? = is_nil(path) or navigation?(conn)

    case Artifacts.viewer(conn.cookies[@cookie]) do
      {:ok, viewer} when page? ->
        conn |> renew(viewer) |> to_key(id, version, path, viewer)

      {:ok, viewer} ->
        conn = renew(conn, viewer)

        case Artifacts.fetch(id, version, path, viewer) do
          {:ok, found} -> answer(conn, found)
          {:error, :not_found} -> not_found(conn)
        end

      :error when page? ->
        sign_in(conn, id, version)

      :error ->
        text(
          conn,
          401,
          "This file is served to a signed-in viewer only: open the artifact's address again to sign in."
        )
    end
  end

  defp to_key(conn, id, version, path, viewer) do
    case Artifacts.files_key(id, version, viewer) do
      {:ok, n, key} ->
        conn
        |> put_resp_header("location", "/a/#{id}/v#{n}/~#{key}/#{path}")
        |> send_resp(303, "")

      :error ->
        not_found(conn)
    end
  end

  # A version's keyed address: the key names the viewer, so no cookie is read. Whether they
  # are active and may see the artifact is read at every request, as the cookie's viewer's
  # is. A key past its hour is never renewed: a page opened again goes round by its plain
  # address (the cookie, else sign-in) for a fresh one, and a file the old page asks for is
  # refused with the reason. A key forged or made for another artifact or version is a 404.
  defp keyed(conn, id, n, key, path) do
    with {:ok, viewer} <- Artifacts.files_viewer(key, id, n),
         {:ok, found} <- Artifacts.fetch(id, n, join(path), viewer) do
      answer(conn, found)
    else
      :expired ->
        if path == [] or navigation?(conn),
          do: serve(conn, id, ["v#{n}" | path]),
          else:
            text(
              conn,
              401,
              "This page's key to its files has expired: reload the page to read them again."
            )

      _no ->
        not_found(conn)
    end
  end

  # `["v3", "~<key>", ...]` is version 3's keyed address; anything else is a plain one.
  defp keyed_address(["v" <> n, "~" <> key | path]) do
    case Integer.parse(n) do
      {number, ""} when number > 0 and key != "" -> {:ok, number, key, path}
      _not_a_version -> :plain
    end
  end

  defp keyed_address(_rest), do: :plain

  # A page the browser is opening, as against a file a page loads: its fetch metadata says
  # so. A request without it (an older browser, a command line) asking for a file is taken
  # for a file.
  defp navigation?(conn), do: get_req_header(conn, "sec-fetch-mode") == ["navigate"]

  # `[]` is the current version's entry, `["v3"]` version 3's, `["v3", ...]` a file of it,
  # and anything else a file of the current version. A path never starts with `v<n>`: a
  # publish refuses one.
  defp address([]), do: {:current, nil}

  defp address(["v" <> n = segment | path]) do
    case Integer.parse(n) do
      {number, ""} when number > 0 -> {number, join(path)}
      _not_a_version -> {:current, join([segment | path])}
    end
  end

  defp address(path), do: {:current, join(path)}

  defp directory?([]), do: true
  defp directory?(["v" <> n]), do: match?({number, ""} when number > 0, Integer.parse(n))

  defp directory?([_version, "~" <> _key] = rest),
    do: match?({:ok, _, _, []}, keyed_address(rest))

  defp directory?(_path), do: false

  defp join([]), do: nil
  defp join(path), do: Enum.join(path, "/")

  # A Markdown artifact's own document is a page rendered here; everything else is served
  # as it was published, with the type it was published with.
  defp answer(conn, %{artifact: artifact, file: file, body: body}) do
    conn =
      if String.starts_with?(conn.request_path, "/p/"),
        do: register_before_send(conn, &put_resp_header(&1, "cache-control", "no-store")),
        else: conn

    if artifact.kind == "markdown" and Markdown.document?(file["path"]) do
      conn
      |> put_resp_content_type("text/html")
      |> private()
      |> send_resp(200, Markdown.page(body, artifact.title))
    else
      raw(conn, file, body)
    end
  end

  defp raw(conn, file, body) do
    conn
    |> put_resp_header("content-type", file["content_type"] || "application/octet-stream")
    |> private()
    |> send_resp(200, body)
  end

  # What a viewer reads is theirs to read now, and not a cache's.
  defp private(conn), do: put_resp_header(conn, "cache-control", "private, no-cache")

  # Signed out: the console's door for this artifact (`#/artifacts/open/<id>[/v<n>]`),
  # which signs the viewer in at the plane and comes back here with a ticket, to the version
  # they asked for. Not the artifact's page there: a person who followed an address to an
  # artifact wants the artifact, and the page is for whoever is already in the console. A
  # plane with no console says where to go instead.
  defp sign_in(conn, id, version) do
    case console_url() do
      nil ->
        text(
          conn,
          401,
          "Sign in to your Troupe plane's console and open this artifact from its Artifacts page."
        )

      console ->
        at = if is_integer(version), do: "/v#{version}", else: ""

        conn
        |> put_resp_header(
          "location",
          "#{console}#/artifacts/open/#{URI.encode_www_form(id)}#{at}"
        )
        |> send_resp(302, "")
    end
  end

  defp console_url, do: Artifacts.console_url()

  # The cookie slides: every answer to a viewer it names carries a fresh one, signed now, so
  # its hour runs from the last request rather than from `/enter`, and a person reading for
  # an afternoon is not sent round to sign in every hour. A cookie unused for the hour still
  # lapses. It renews who the viewer is and nothing else: who they are now, and what they
  # may see, are still read at every request.
  defp renew(conn, viewer),
    do: put_resp_cookie(conn, @cookie, Artifacts.viewer_cookie(viewer.subject), cookie_options())

  # Host-only (no `Domain`), so no other host is sent it, and out of every script's reach.
  # `SameSite=None` where it can be `Secure`: a sandboxed page is a document of no site, and
  # its own stylesheets and scripts are fetched as from another one, which a `Lax` cookie is
  # not sent with. Over plain HTTP, which only a machine of one's own serves, `Lax`.
  defp cookie_options do
    secure = secure?()

    [
      http_only: true,
      secure: secure,
      same_site: if(secure, do: "None", else: "Lax"),
      path: "/",
      max_age: Artifacts.viewer_seconds()
    ]
  end

  defp secure? do
    case Artifacts.host_url() && URI.parse(Artifacts.host_url()) do
      %URI{scheme: "https"} ->
        true

      # A browser holds this machine's own addresses secure over plain HTTP too.
      %URI{scheme: "http", host: host} ->
        host in ["localhost", "127.0.0.1"] or String.ends_with?(host || "", ".localhost")

      _other ->
        false
    end
  end

  defp not_found(conn),
    do: text(conn, 404, "There is no such artifact here, or it is not yours to see.")

  defp text(conn, status, sentence) do
    conn
    |> put_resp_content_type("text/plain")
    |> send_resp(status, sentence <> "\n")
  end

  @stylesheet """
  :root { color-scheme: light dark; --fg: #1c1d21; --bg: #ffffff; --muted: #5b5f6b; --line: #d9dbe1; --code: #f4f5f7; --k: #8a3ffc; --s: #1a7f37; --c: #6e7781; --n: #b35900; --accent: #2f5bd3; }
  @media (prefers-color-scheme: dark) { :root { --fg: #e6e7ea; --bg: #16171b; --muted: #a0a4ae; --line: #33363e; --code: #1f2127; --k: #c39bff; --s: #6fd28a; --c: #8b929e; --n: #f0a35a; --accent: #8fb0ff; } }
  html { background: var(--bg); color: var(--fg); }
  body { margin: 0; font: 16px/1.6 system-ui, -apple-system, "Segoe UI", sans-serif; }
  .document { max-width: 46rem; margin: 0 auto; padding: 2rem 1rem 4rem; }
  h1, h2, h3, h4 { line-height: 1.25; margin: 1.6em 0 0.5em; }
  h1 { font-size: 2rem; } h2 { font-size: 1.5rem; border-bottom: 1px solid var(--line); padding-bottom: 0.2em; }
  a { color: var(--accent); }
  code { font: 0.9em/1.4 ui-monospace, "Cascadia Code", Menlo, monospace; background: var(--code); padding: 0.1em 0.3em; border-radius: 3px; }
  pre { background: var(--code); padding: 0.8rem 1rem; overflow-x: auto; border-radius: 6px; }
  pre code { background: none; padding: 0; }
  blockquote { margin: 1em 0; padding: 0 1em; color: var(--muted); border-left: 3px solid var(--line); }
  table { border-collapse: collapse; margin: 1em 0; display: block; overflow-x: auto; }
  th, td { border: 1px solid var(--line); padding: 0.35em 0.7em; }
  img { max-width: 100%; }
  .not-shown { display: inline-block; color: var(--muted); font-size: 0.9em; border: 1px dashed var(--line); border-radius: 4px; padding: 0.2em 0.6em; }
  hr { border: none; border-top: 1px solid var(--line); margin: 2em 0; }
  .k { color: var(--k); } .s { color: var(--s); } .c { color: var(--c); font-style: italic; } .n { color: var(--n); }
  figure.diagram { margin: 1.5em 0; overflow-x: auto; }
  figure.diagram figcaption { color: var(--muted); font-size: 0.9em; }
  svg.mermaid { max-width: 100%; height: auto; font: 14px system-ui, sans-serif; }
  .m-node { fill: var(--code); stroke: var(--accent); stroke-width: 1.5; }
  .m-text, .m-label { fill: var(--fg); }
  .m-label-box { fill: var(--bg); }
  .m-edge { stroke: var(--muted); stroke-width: 1.5; }
  .m-dotted { stroke-dasharray: 4 4; } .m-thick { stroke-width: 3; }
  .m-head { fill: var(--muted); }
  """

  defp stylesheet, do: @stylesheet
end
