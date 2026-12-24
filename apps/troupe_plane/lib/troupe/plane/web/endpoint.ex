defmodule Troupe.Plane.Web.Endpoint do
  @moduledoc """
  The Phoenix endpoint the plane's host answers from.

  The plane's HTTP surface is `Troupe.Plane.Web.Router`, a plain `Plug.Router`: the API
  is a handful of routes and a SCIM path and gains nothing from a framework. What the
  endpoint adds around it is the listener's configuration, the request id and telemetry,
  the one body limit, the static files the front page needs, and the error page a browser
  sees when something inside has failed. The console that used to live here as a
  LiveView under `/admin` is an app of its own now, served beside the plane, and signs in
  as a public client straight to the provider; the plane keeps no browser session.
  """

  use Phoenix.Endpoint, otp_app: :troupe_plane

  alias Troupe.Plane.Web.{BodyLimit, Router}

  # Before anything that answers, so a static file, the API and a 404 all carry it:
  # nothing but this release's own files runs on this origin.
  plug(Troupe.Plane.Web.CSP)

  # What the plane's own pages are drawn with. `themes.css` is the homepage's four themes,
  # which `pnpm tokens` in clients/gui writes here too; `fonts/` the homepage's fonts and
  # their licences; `theme.js` remembers the reader's choice of theme, from a file because
  # the origin runs no inline script; `brand/` the mask's bitmaps and favicons. Their names
  # carry no version and an upgrade can change them, so a browser asks again each time and
  # the ETag makes an unchanged file a 304 rather than a download.
  plug(Plug.Static,
    at: "/static",
    from: :troupe_plane,
    gzip: false,
    only: ~w(themes.css theme.js fonts brand),
    cache_control_for_etags: "public, no-cache"
  )

  plug(Plug.RequestId)
  plug(Plug.Telemetry, event_prefix: [:troupe, :plane, :endpoint])

  # Every body is read here, before the router sees the request, so this is where the
  # plane's one limit on a body holds: refused by its declared length before it is read,
  # and read no further than the limit when it declares none.
  plug(BodyLimit)

  # The GitHub App's webhook is signed over its body as it arrived, so `RawBody` keeps
  # those bytes for that route; the router's own parsers find the body read already.
  # A multipart body is held to the same limit whether its parts stay in memory or
  # land in files: the parser's two lengths are the one limit.
  plug(Plug.Parsers,
    parsers: [
      :urlencoded,
      {:multipart, length: BodyLimit.bytes(), file_length: BodyLimit.bytes()},
      :json
    ],
    pass: ["*/*"],
    json_decoder: Phoenix.json_library(),
    length: BodyLimit.bytes(),
    body_reader: {Troupe.Plane.Web.RawBody, :read_body, []}
  )

  plug(Plug.MethodOverride)
  plug(Plug.Head)

  plug(Router)
end
