defmodule Troupe.Plane.Web.Artifacts.CSP do
  @moduledoc """
  The policy on every answer of the artifacts host (#62), which is what makes an artifact a
  page that can touch nothing.

    * **Sandboxed**, without `allow-same-origin`: the page runs in an origin of no site, so
      `document.cookie` and storage throw, an answer from this host is another origin's it
      cannot read, and it cannot navigate the tab that holds it. It may run its scripts, open
      a link in a new tab and offer a download, which a report needs.
    * **Its own files, and no script but those**: `default-src 'self'`, `script-src 'self'`,
      no inline script and no `eval`; styles may be inline, which runs nothing; images may be
      `data:` as a chart in a report often is.
    * **Nowhere to connect but here**: no `connect-src` to the plane or anywhere else, and no
      form may be sent anywhere.
    * **Framed by the plane's own pages and nothing else** (`frame-ancestors`), so no other
      site can put an artifact under its own words.

  Beside it `nosniff`, so nothing here is run as a script it is not, and no referrer, so a
  link out of an artifact tells nobody where it was.

  What a page may load is also read at publish (`sources/1`), so a page that loads what this
  policy blocks is named to its publisher from these same lists, never from a second copy.

  **A view** (`Troupe.Plane.Views`), the page an MCP server's `ui://` resource is, runs under
  this same policy with one difference: `connect-src` also names the origins the resource
  declared (`connectDomains`), as `policy/2` writes it and `connects?/2` reads it. Nothing
  else widens: no script, style, image, frame or sandbox flag from a declaration, and a view
  that declares nothing has this policy exactly.

  **A page's shared state** (`Troupe.Plane.Artifacts.States`): `connect-src` names this
  host's `/_state`, the one route a page may read and write in CORS mode, under its own
  key, by the script this host serves at `/_bridge.js`. Named whole, path and all, so a
  browser that does not count this host as the sandboxed page's `'self'` still lets that one
  path through and nothing else of the host's.
  """

  @behaviour Plug

  import Plug.Conn

  alias Troupe.Plane.Artifacts

  # What a page may load and from where, as the header says it.
  @loads [
    {"default-src", ["'self'"]},
    {"script-src", ["'self'"]},
    {"style-src", ["'self'", "'unsafe-inline'"]},
    {"img-src", ["'self'", "data:"]},
    {"font-src", ["'self'", "data:"]},
    {"media-src", ["'self'"]},
    {"connect-src", ["'self'"]},
    {"object-src", ["'none'"]},
    {"base-uri", ["'none'"]},
    {"form-action", ["'none'"]}
  ]

  # What the page may do in its sandbox. Never `allow-same-origin`: the page's origin is
  # then `null`, so a load the browser makes in CORS mode (`fetch`, `XMLHttpRequest`,
  # `EventSource`, a module script, a web font) is another origin's even for its own file,
  # and this host answers none readably.
  @sandbox ["allow-scripts", "allow-popups", "allow-popups-to-escape-sandbox", "allow-downloads"]

  @doc """
  The policy, as the header carries it, framed by `plane` (an origin) or by nothing; with
  `connect`, a view's declared origins added to `connect-src` and nothing else changed.
  `connect-src` names this host's `/_state` wherever the host's address is known.
  """
  @spec policy(String.t() | nil, [String.t()]) :: String.t()
  def policy(plane, connect \\ []) do
    @loads
    |> List.keyreplace(
      "connect-src",
      0,
      {"connect-src", sources("connect-src") ++ state_route() ++ connect}
    )
    |> Kernel.++([{"frame-ancestors", [plane || "'none'"]}, {"sandbox", @sandbox}])
    |> Enum.map_join("; ", fn {directive, sources} -> Enum.join([directive | sources], " ") end)
  end

  @doc """
  An origin a view may declare for `connect-src`: `https://` or `wss://`, a host and an
  optional port, nothing after it; a host may start with `*.` for its subdomains, as the
  MCP Apps specification allows. `:error` for anything else, which a publish refuses with
  the declaration named: a scheme alone, `*`, a path, `http:` (but on this machine), a
  quote or a space would each widen the policy past one site or break the header.
  """
  @host ~r/\A(\*\.)?[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*\z/

  @spec origin(term()) :: {:ok, String.t()} | :error
  def origin(declared) when is_binary(declared) do
    with %URI{scheme: scheme, host: host, port: port, path: path} = uri <-
           declared |> String.trim() |> String.downcase() |> URI.parse(),
         %URI{query: nil, fragment: nil, userinfo: nil} <- uri,
         true <- scheme in ~w(https wss) or (scheme in ~w(http ws) and local?(host)),
         true <- path in [nil, "", "/"],
         true <- is_binary(host) and Regex.match?(@host, host) do
      at = if port && port != URI.default_port(scheme), do: ":#{port}", else: ""
      {:ok, "#{scheme}://#{host}#{at}"}
    else
      _no -> :error
    end
  end

  def origin(_declared), do: :error

  defp local?(host), do: host in ["localhost", "127.0.0.1"]

  @doc """
  Whether a view whose `connect-src` adds `declared` (each from `origin/1`) may connect to
  `address` as a browser reads the header: the same scheme and host, or a subdomain of a
  `*.` host, and the same port.
  """
  @spec connects?([String.t()], String.t()) :: boolean()
  def connects?(declared, address) when is_binary(address) do
    case URI.parse(address) do
      %URI{scheme: scheme, host: host, port: port} when is_binary(scheme) and is_binary(host) ->
        Enum.any?(declared, &covers?(&1, String.downcase(scheme), String.downcase(host), port))

      _other ->
        false
    end
  end

  def connects?(_declared, _address), do: false

  defp covers?(declared, scheme, host, port) do
    %URI{scheme: own, host: pattern, port: own_port} = URI.parse(declared)

    own == scheme and own_port == port and
      case pattern do
        "*." <> parent -> String.ends_with?(host, "." <> parent)
        exact -> exact == host
      end
  end

  @doc """
  The sources `directive` allows, as a browser reads the header: a fetch directive the
  policy does not name (`frame-src`, `manifest-src`) falls back to `default-src`.
  `"sandbox"` is the flags the page runs under.
  """
  @spec sources(String.t()) :: [String.t()]
  def sources("sandbox"), do: @sandbox

  def sources(directive) do
    case List.keyfind(@loads, directive, 0) do
      {^directive, sources} -> sources
      nil -> sources("default-src")
    end
  end

  @doc "Where a page reads and saves its shared state: this host's `/_state`, or `nil` without a host address."
  @spec state_url() :: String.t() | nil
  def state_url do
    case Artifacts.host_url() do
      nil -> nil
      host -> host <> "/_state"
    end
  end

  defp state_route, do: List.wrap(state_url())

  @doc "The plane's own origin, which alone may frame an artifact, or `nil`."
  @spec plane_origin() :: String.t() | nil
  def plane_origin do
    with base when is_binary(base) and base != "" <- Application.get_env(:troupe_plane, :base_url),
         %URI{scheme: scheme, host: host} = uri when is_binary(scheme) and is_binary(host) <-
           URI.parse(base) do
      port = if uri.port && uri.port != URI.default_port(scheme), do: ":#{uri.port}", else: ""
      "#{scheme}://#{host}#{port}"
    else
      _none -> nil
    end
  end

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    conn
    |> put_resp_header("content-security-policy", policy(plane_origin()))
    |> put_resp_header("x-content-type-options", "nosniff")
    |> put_resp_header("referrer-policy", "no-referrer")
  end
end
