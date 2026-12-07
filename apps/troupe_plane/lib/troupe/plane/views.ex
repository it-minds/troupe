defmodule Troupe.Plane.Views do
  @moduledoc """
  A session's views (#1350): custom UI in a session, by one contract, MCP Apps.

  **What one is.** A page bound to a session (`View`), shown by the person's client in the
  artifacts host's sandbox beside the tool call that gave it, and talking to that client over
  `postMessage` as the MCP Apps specification says. Two kinds:

    * **A server's view**: a tool whose `tools/list` entry names a `ui://` resource. The pod
      that ran the call reads the resource from the server (never the client) and sends it
      here (`publish/2`, `session.view.publish`): the document, the tool, the call, and the
      origins the resource declared for `connect-src` (`_meta.ui.csp.connectDomains`).
    * **An artifact's view**: an artifact published from the session whose root holds the
      bridge's manifest, `mcp-app.json` with `"bridge": "mcp-apps"` and the session's MCP
      server it calls tools on (`"server"`). `from_artifact/3` makes the view as the publish
      answers; its files stay the artifact's, read through the artifact at every request.

  **Bound to its session.** Never listed as an artifact, counted against no quota, and gone
  with the session's row (`on_delete: :delete_all`): a session erased, or swept at the end of
  its lifespan, takes its views with it.

  **What the host serves.** A server's document is served as its author wrote it but for its
  inline scripts, each taken out into a file of the view's own (`script-<n>.js`) and named
  by `<script src>`, so the host's `script-src 'self'` runs it unchanged; a module script
  becomes a deferred classic one, which is how a module that imports nothing runs. Its policy
  is the artifacts host's (`Web.Artifacts.CSP`), `connect-src` adding the declared origins
  and nothing else: no script, style or frame from another site, and never
  `allow-same-origin`. What that policy will still block is read here at publish
  (`Artifacts.Blocked`, the same reading as an artifact's) and said in the answer.

  **Who opens it.** A person who may see the session now (`Sessions.role_for/2`), through
  `open/3`: an address on the artifacts host signed for them for two hours, whose every
  request reads again that they may (and, for an artifact's, that they may read the
  artifact). Not a cookie: a client frames the view, where a browser may withhold a
  cookie of another site, so the address is the key, as a card's picture's is.

  **Its link.** The console's page for the view (`#/views/<id>`), which signs the person in
  and frames it with the bridge: what the terminal shows beside the tool's text.
  """

  import Ecto.Query

  alias Troupe.Plane.{Artifacts, Identity, Repo, Sessions}
  alias Troupe.Plane.Artifacts.Blocked
  alias Troupe.Plane.Identity.User
  alias Troupe.Plane.Sessions.Session
  alias Troupe.Plane.Views.View
  alias Troupe.Plane.Web.Artifacts.CSP
  alias Troupe.Protocol.Error

  # A view is a page, not a site: its document and scripts together, as text.
  @max_bytes 2 * 1024 * 1024
  @max_domains 16
  @max_name 200
  @seconds 7200
  @salt "troupe session view"
  @manifest "mcp-app.json"

  @doc "How long an address `open/3` gives lasts, in seconds."
  @spec seconds() :: pos_integer()
  def seconds, do: @seconds

  @doc "The file at an artifact's root that declares the bridge."
  @spec manifest() :: String.t()
  def manifest, do: @manifest

  # -- a server's view ------------------------------------------------------------------

  @doc """
  A server's view for `session`, as its pod sends it: `server`, `tool`, `call_id`, `uri`,
  `html` (the resource's document), `connect_domains` (each an origin `CSP.origin/1` takes)
  and an optional `title`. Answers `{id, link, blocked}`, or why it was refused, by field.
  """
  @spec publish(Session.t(), map()) :: {:ok, map()} | {:error, Error.t()}
  def publish(%Session{} = session, params) when is_map(params) do
    with :ok <- enabled(),
         {:ok, server} <- name(params, "server"),
         {:ok, tool} <- name(params, "tool"),
         {:ok, uri} <- ui_uri(params["uri"]),
         {:ok, html} <- document(params["html"]),
         {:ok, domains} <- domains(params["connect_domains"]) do
      files = split(html)
      blocked = blocked(files, domains)

      view = %View{
        id: "vw_" <> token(),
        session_id: session.id,
        kind: "server",
        server: server,
        tool: tool,
        call_id: text(params["call_id"]),
        uri: uri,
        title: text(params["title"]),
        files: files,
        connect_domains: domains,
        blocked: blocked
      }

      {:ok, view} = Repo.insert(view)
      {:ok, answer(view)}
    end
  end

  # -- an artifact's view ---------------------------------------------------------------

  @doc """
  The view of an artifact `owner` just published from `session`, where its version holds the
  bridge's manifest at its root: `nil` where it holds none, else the view (`{id, link,
  server}`), or `{error}` saying what is wrong with the manifest, for the publish's answer.
  """
  @spec from_artifact(Session.t(), User.t(), map()) :: map() | nil
  def from_artifact(%Session{} = session, %User{} = owner, %{"id" => id, "version" => n} = published) do
    case Artifacts.fetch(id, n, @manifest, owner) do
      {:ok, %{body: body}} ->
        case manifest_of(body) do
          {:ok, server} ->
            view = %View{
              id: "vw_" <> token(),
              session_id: session.id,
              kind: "artifact",
              server: server,
              title: text(published["title"]),
              artifact_id: id,
              artifact_version: n
            }

            {:ok, view} = Repo.insert(view)
            answer(view)

          {:error, sentence} ->
            %{"error" => sentence}
        end

      {:error, :not_found} ->
        nil
    end
  end

  def from_artifact(_session, _owner, _published), do: nil

  defp manifest_of(body) do
    case Jason.decode(body) do
      {:ok, %{"bridge" => "mcp-apps"} = manifest} ->
        case manifest["server"] do
          nil -> {:ok, nil}
          server when is_binary(server) and server != "" and byte_size(server) <= @max_name -> {:ok, server}
          _other -> {:error, "#{@manifest}'s server is the name of one of the session's MCP servers"}
        end

      {:ok, _other} ->
        {:error, ~s(#{@manifest} declares the bridge with "bridge": "mcp-apps")}

      {:error, _} ->
        {:error, "#{@manifest} is not JSON"}
    end
  end

  # -- opening one ----------------------------------------------------------------------

  @doc """
  An address on the artifacts host that shows view `id` to `user`, framed by their client,
  for `seconds/0`: with the session, the kind, the server it calls tools on, and for a
  server's view the tool and the call. `not_found` for a view that is not there and one of
  a session `user` may not see, alike.
  """
  @spec open(String.t(), User.t()) :: {:ok, map()} | {:error, Error.t()}
  def open(id, %User{} = user) when is_binary(id) do
    with :ok <- enabled(),
         {:ok, view, session} <- visible(id, user),
         host when is_binary(host) <- Artifacts.host_url() || no_host() do
      address = Plug.Crypto.sign(Artifacts.secret(), @salt, %{"s" => user.subject, "w" => view.id})

      {:ok,
       Map.merge(answer(view), %{
         "session_id" => session.id,
         "kind" => view.kind,
         "url" => "#{host}/ui/#{address}/",
         "expires_in" => @seconds
       })}
    end
  end

  def open(id, _user), do: {:error, Error.new(:not_found, %{id: id})}

  @doc """
  Where the artifacts host serves the code editor a client frames over a session's files
  (#1351): one static page for everybody, `/editor/`, that holds nothing of anybody's and
  reads and saves a file only by asking the client that framed it, over the bridge. So the
  address is not signed, and artifacts being off does not take it away: it shows the
  session's own files, which the person reads with `fs.read` either way. `unavailable` where
  this plane has no artifacts host.
  """
  @spec editor() :: {:ok, %{String.t() => String.t()}} | {:error, Error.t()}
  def editor do
    with host when is_binary(host) <- Artifacts.host_url() || no_host() do
      {:ok, %{"url" => "#{host}/editor/"}}
    end
  end

  @doc """
  A file of the view an address from `open/3` names, for the artifacts host: its content
  type and body, and the origins its policy adds to `connect-src`; `nil` path is its page.
  `:error` for an address that is forged or past its two hours, a person no longer active or
  no longer able to see the session (or the artifact), and a file the view does not have.
  """
  @spec file(String.t(), String.t() | nil) ::
          {:ok, %{found: map(), connect: [String.t()]}} | :error
  def file(address, path) when is_binary(address) do
    with true <- Artifacts.enabled?(),
         {:ok, %{"s" => subject, "w" => id}} <-
           Plug.Crypto.verify(Artifacts.secret(), @salt, address, max_age: @seconds),
         %User{} = user <- Identity.get_user(subject),
         true <- user.active != false,
         {:ok, view, _session} <- visible(id, user),
         {:ok, found} <- file_of(view, path, user) do
      {:ok, %{found: found, connect: view.connect_domains}}
    else
      _no -> :error
    end
  end

  def file(_address, _path), do: :error

  @doc """
  The artifact and the person an address from `open/3` names, for its page's `/_state` on
  the artifacts host: an artifact's view only, while the address is in its two hours and the
  person may still see the session. Whether they may open the artifact is the state's own
  check. `:error` for anything else.
  """
  @spec artifact_viewer(term()) :: {:ok, String.t(), User.t()} | :error
  def artifact_viewer(address) when is_binary(address) do
    with true <- Artifacts.enabled?(),
         {:ok, %{"s" => subject, "w" => id}} <-
           Plug.Crypto.verify(Artifacts.secret(), @salt, address, max_age: @seconds),
         %User{} = user <- Identity.get_user(subject),
         true <- user.active != false,
         {:ok, %View{kind: "artifact", artifact_id: artifact}, _session} when is_binary(artifact) <-
           visible(id, user) do
      {:ok, artifact, user}
    else
      _no -> :error
    end
  end

  def artifact_viewer(_address), do: :error

  defp file_of(%View{kind: "artifact"} = view, path, user) do
    case Artifacts.fetch(view.artifact_id, view.artifact_version, path, user) do
      {:ok, found} -> {:ok, Map.put(found, :raw, false)}
      {:error, _} -> :error
    end
  end

  defp file_of(%View{files: files}, path, _user) do
    case Enum.find(files, &(&1["path"] == (path || "index.html"))) do
      %{"content_type" => type, "text" => text} -> {:ok, %{content_type: type, body: text, raw: true}}
      nil -> :error
    end
  end

  defp visible(id, user) do
    with %View{} = view <- Repo.get(View, id),
         %Session{} = session <- Sessions.get(view.session_id),
         role when not is_nil(role) <- Sessions.role_for(user, session) do
      {:ok, view, session}
    else
      _no -> {:error, Error.new(:not_found, %{id: id})}
    end
  end

  @doc "The views of `session_id`, oldest first: for a test, and for what erases a session."
  @spec of_session(String.t()) :: [View.t()]
  def of_session(session_id),
    do: Repo.all(from(v in View, where: v.session_id == ^session_id, order_by: v.inserted_at))

  # -- the answer -----------------------------------------------------------------------

  defp answer(%View{} = view) do
    %{
      "id" => view.id,
      "server" => view.server,
      "link" => link(view.id),
      "blocked" => view.blocked
    }
    |> put_some("tool", view.tool)
    |> put_some("call_id", view.call_id)
    |> put_some("title", view.title)
    |> put_some("artifact", view.artifact_id)
  end

  @doc "The console's page for a view, which signs a person in and frames it; `nil` where the plane has no console."
  @spec link(String.t()) :: String.t() | nil
  def link(id) do
    case Artifacts.console_url() do
      nil -> nil
      console -> "#{console}#/views/#{URI.encode_www_form(id)}"
    end
  end

  defp put_some(map, _key, nil), do: map
  defp put_some(map, key, value), do: Map.put(map, key, value)

  # -- the document -----------------------------------------------------------------------

  # A script element with no `src`: its attributes and its text.
  @inline ~r/<script\b([^>]*)>(.*?)<\/script\s*>/is
  # Types a browser runs: none, a JavaScript MIME type, or a module. Anything else (JSON, an
  # import map, a template) is data the policy does not run and is left where it is.
  @runs ~r/\A\s*(text\/javascript|application\/javascript|module)?\s*\z/i

  @doc """
  A document and the scripts taken out of it, as the host serves a server's view: the
  document as `index.html`, each inline script that runs as `script-<n>.js` in order, named
  by a `<script src>` in its place. A module script becomes `defer`red, as it would run.
  """
  @spec split(String.t()) :: [map()]
  def split(html) when is_binary(html) do
    {document, scripts} =
      @inline
      |> Regex.split(html, include_captures: true)
      |> Enum.map_reduce([], &take_out/2)

    [entry("index.html", "text/html; charset=utf-8", Enum.join(document)) | Enum.reverse(scripts)]
  end

  defp take_out(part, scripts) do
    case Regex.run(@inline, part) do
      [^part, attributes, body] -> take_out(part, attributes, body, scripts)
      _text -> {part, scripts}
    end
  end

  defp take_out(part, attributes, body, scripts) do
    type = attribute(attributes, "type")

    if attribute(attributes, "src") || not Regex.match?(@runs, type || "") do
      {part, scripts}
    else
      path = "script-#{length(scripts) + 1}.js"
      defer = if module?(type) or attribute(attributes, "defer"), do: " defer", else: ""
      {~s(<script src="./#{path}"#{defer}></script>), [entry(path, "text/javascript; charset=utf-8", body) | scripts]}
    end
  end

  defp module?(type), do: is_binary(type) and String.downcase(String.trim(type)) == "module"

  defp attribute(attributes, name) do
    case Regex.run(~r/(?:^|\s)#{name}(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+)))?/i, attributes) do
      nil -> nil
      [_whole] -> ""
      [_whole | values] -> Enum.find(values, "", &(&1 != ""))
    end
  end

  defp entry(path, type, text), do: %{"path" => path, "content_type" => type, "text" => text}

  # What the view's policy will block of it: the artifacts host's own reading of each file,
  # less a connection to an origin the view declared, which its `connect-src` names.
  defp blocked(files, domains) do
    files
    |> Enum.flat_map(&Blocked.scan(&1["path"], &1["content_type"], &1["text"]))
    |> Enum.reject(&(&1["kind"] == "connect" and CSP.connects?(domains, &1["reference"])))
  end

  # -- checks ---------------------------------------------------------------------------

  defp enabled do
    if Artifacts.enabled?(),
      do: :ok,
      else: {:error, Error.new(:unavailable, %{reason: "an administrator has switched artifacts off on this plane"})}
  end

  defp no_host,
    do:
      {:error,
       Error.new(:unavailable, %{reason: "this plane was deployed without an artifacts host (plane.artifactsHost)"})}

  defp name(params, field) do
    case params[field] do
      value when is_binary(value) and value != "" and byte_size(value) <= @max_name -> {:ok, value}
      _other -> {:error, invalid(field, "#{field} is a name of at most #{@max_name} bytes")}
    end
  end

  defp ui_uri("ui://" <> rest = uri) when rest != "" and byte_size(uri) <= 2048, do: {:ok, uri}
  defp ui_uri(_other), do: {:error, invalid("uri", "uri is the view's ui:// resource")}

  defp document(html) when is_binary(html) and byte_size(html) <= @max_bytes do
    if String.valid?(html),
      do: {:ok, html},
      else: {:error, invalid("html", "html is the view's document as UTF-8 text")}
  end

  defp document(html) when is_binary(html),
    do: {:error, invalid("html", "a view is at most #{div(@max_bytes, 1024 * 1024)} MiB")}

  defp document(_html), do: {:error, invalid("html", "html is the view's document")}

  defp domains(nil), do: {:ok, []}

  defp domains(list) when is_list(list) and length(list) <= @max_domains do
    Enum.reduce_while(list, {:ok, []}, fn declared, {:ok, acc} ->
      case CSP.origin(declared) do
        {:ok, origin} ->
          {:cont, {:ok, if(origin in acc, do: acc, else: acc ++ [origin])}}

        :error ->
          {:halt,
           {:error,
            invalid(
              "connect_domains",
              "#{inspect(declared)} is not an origin a view may connect to: https:// or wss://, a host and a port, nothing after"
            )}}
      end
    end)
  end

  defp domains(_list),
    do: {:error, invalid("connect_domains", "connect_domains is a list of at most #{@max_domains} origins")}

  defp text(value) when is_binary(value) and value != "", do: String.slice(value, 0, @max_name)
  defp text(_value), do: nil

  defp token, do: 18 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)

  defp invalid(field, reason), do: Error.new(:invalid_params, %{field: field, reason: reason})
end
