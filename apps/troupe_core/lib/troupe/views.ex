defmodule Troupe.Views do
  @moduledoc """
  A tool's view (#1350): the page an MCP server offers for one of its tools, by the MCP Apps
  extension, kept on the plane for the session's clients to show beside the call.

  **Which tools have one.** A tool whose `tools/list` entry names a `ui://` resource in
  `_meta.ui.resourceUri` (`uri_of/1`; the older flat key `_meta["ui/resourceUri"]` too).
  The model sees nothing of it: its result is the tool's text, as before.

  **What happens after such a call.** The session's server reads the resource from the MCP
  server with the call's own credential (`resources/read`), never the client (as an artifact
  attached to a message is fetched by the session's server), and sends it with the call's
  names to where the host installed (`install/1`): a pod's control link
  (`session.view.publish`), where the plane keeps it bound to the session. The call's event
  then carries the view (`view`: `id`, `server`, `link`, `blocked`), or `view_error`, a
  sentence saying why there is none. A host that installed nowhere for a view to go (a
  laptop's daemon, a test's) keeps none and says nothing: the session has no views, as it
  would have no `publish_artifact` there.

  What is sent is the resource's document, the origins it declared for connections
  (`_meta.ui.csp.connectDomains`), the server's name, the tool's, the call's id and the
  resource's address; never the call's arguments or its result, which reach the view from
  the client through the bridge.
  """

  @typedoc "What `attach/4` needs of the call: the server, the tool as it names it, and the view's address."
  @type call :: %{server: String.t(), tool: String.t(), uri: String.t()}

  @doc "Install `fun` as where a session's views are kept: `fun.(params, ctx)`."
  @spec install((map(), Troupe.Tool.Ctx.t() -> {:ok, map()} | {:error, String.t()})) :: :ok
  def install(fun) when is_function(fun, 2), do: Application.put_env(:troupe_core, :views, fun)

  @doc "Take it away again: for a test that installed one."
  @spec uninstall() :: :ok
  def uninstall, do: Application.delete_env(:troupe_core, :views)

  @doc "Whether this host installed somewhere for a view to go."
  @spec installed?() :: boolean()
  def installed?, do: is_function(Application.get_env(:troupe_core, :views), 2)

  @doc """
  The `ui://` resource a `tools/list` entry names as the tool's view, or `nil`: the MCP Apps
  key `_meta.ui.resourceUri`, else the older `_meta["ui/resourceUri"]`.
  """
  @spec uri_of(map()) :: String.t() | nil
  def uri_of(%{"_meta" => %{} = meta}) do
    case get_in(meta, ["ui", "resourceUri"]) || meta["ui/resourceUri"] do
      "ui://" <> rest = uri when rest != "" -> uri
      _other -> nil
    end
  end

  def uri_of(_listed), do: nil

  @doc """
  A call's result with its view: where the call succeeded, its tool names a view and the
  host keeps views, the view read with `read` (`read.(uri)`, `{:ok, contents}` or `{:error,
  sentence}`) and kept, and its result carries it in `fields`; anything else as it was.
  """
  @spec attach(Troupe.Tool.result(), (String.t() -> {:ok, [map()]} | {:error, String.t()}), call() | nil, Troupe.Tool.Ctx.t()) ::
          Troupe.Tool.result()
  def attach({:ok, text}, read, %{uri: uri} = call, ctx) when is_binary(text) and is_binary(uri) do
    case Application.get_env(:troupe_core, :views) do
      fun when is_function(fun, 2) ->
        fields =
          case keep(fun, read, call, ctx) do
            {:ok, view} -> %{"view" => view}
            {:error, sentence} -> %{"view_error" => sentence}
          end

        {:ok, text, %{fields: fields}}

      _none ->
        {:ok, text}
    end
  end

  def attach(result, _read, _call, _ctx), do: result

  defp keep(fun, read, call, ctx) do
    with {:ok, contents} <- read.(call.uri),
         {:ok, page} <- document(contents, call.uri) do
      params =
        Map.merge(page, %{
          "server" => call.server,
          "tool" => call.tool,
          "call_id" => ctx.call_id,
          "uri" => call.uri
        })

      case fun.(params, ctx) do
        {:ok, %{"id" => _} = view} -> {:ok, Map.take(view, ~w(id server link blocked))}
        {:ok, _other} -> {:error, "the plane did not keep the view"}
        {:error, sentence} when is_binary(sentence) -> {:error, "the view was not kept: " <> sentence}
        {:error, _reason} -> {:error, "the view was not kept: the plane could not be reached"}
      end
    end
  end

  @doc """
  The view's page from what `resources/read` answered for `uri`: its document (`text`, or a
  `blob` in base64), the origins it declared for connections, and its name; or why there is
  none, in a sentence. An HTML document is what a view is (`text/html`, with or without the
  MCP Apps profile); anything else is refused by its type.
  """
  @spec document([map()], String.t()) :: {:ok, map()} | {:error, String.t()}
  def document(contents, uri) when is_list(contents) do
    case Enum.find(contents, &(is_map(&1) and &1["uri"] in [uri, nil])) || List.first(contents) do
      %{} = content ->
        with :ok <- html(content["mimeType"]),
             {:ok, html} <- body(content) do
          {:ok,
           %{
             "html" => html,
             "connect_domains" => domains(get_in(content, ["_meta", "ui", "csp", "connectDomains"]))
           }}
        end

      nil ->
        {:error, "the server answered #{uri} with nothing to show"}
    end
  end

  def document(_contents, uri), do: {:error, "the server answered #{uri} with nothing to show"}

  defp html(type) when is_binary(type) do
    if type |> String.split(";") |> hd() |> String.trim() |> String.downcase() == "text/html",
      do: :ok,
      else: {:error, "the view is #{type}, and a view is an HTML page (text/html;profile=mcp-app)"}
  end

  defp html(_type), do: {:error, "the view names no type, and a view is an HTML page (text/html;profile=mcp-app)"}

  defp body(%{"text" => text}) when is_binary(text), do: {:ok, text}

  defp body(%{"blob" => blob}) when is_binary(blob) do
    case Base.decode64(blob, ignore: :whitespace) do
      {:ok, html} -> {:ok, html}
      :error -> {:error, "the view's blob is not base64"}
    end
  end

  defp body(_content), do: {:error, "the view has neither text nor a blob"}

  defp domains(list) when is_list(list), do: Enum.filter(list, &is_binary/1)
  defp domains(_none), do: []
end
