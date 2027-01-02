defmodule Troupe.MCP.Tool do
  @moduledoc """
  One MCP tool, as the agent loop sees it.

  A value rather than a module, because which tools exist is a property of a running
  server rather than of the code. Everything else about it is ordinary: it has a name
  the model calls, a schema, a default permission, and a `run` — and it goes through the
  same allowlist, the same permission map and the same approval gate as `shell` does.

  `ask` by default, deliberately. A built-in tool's blast radius is known and written
  down here; a tool on somebody else's server is whatever that server decided this
  morning. The bundle that configured the server may lower it to `auto` for servers an
  admin trusts, and a profile's `permissions:` map may still tighten it from there.
  """

  alias Troupe.MCP
  alias Troupe.MCP.{Client, OAuth, Server}
  alias Troupe.Tools.{Output, SaveAnswer}
  alias Troupe.Views

  @enforce_keys [:name, :description, :schema, :run]
  # `files`: the server's config says this tool is where the organisation keeps files
  # (`stores: files`), which the harness names to the agent; nothing else reads it.
  # `outside`: the server's config says this tool returns text someone outside the session
  # wrote (`returns: outside_text`), so its result reaches the model behind the line that
  # says so (`Troupe.Tools.OutsideText`).
  # `view`: the `ui://` resource the server names as the tool's view (MCP Apps), which a
  # successful call reads and keeps for the session's clients (`Troupe.Views`).
  # `title`, `summary` and `read_only` are what the server says of the tool for a person:
  # its display title, its own description, and its `readOnlyHint`. A client shows them;
  # nothing decides on them, since a hint is the server's word and not a guarantee.
  defstruct [
    :name,
    :description,
    :schema,
    :run,
    :server,
    :remote_name,
    :title,
    :summary,
    :view,
    default_permission: :ask,
    files: false,
    outside: false,
    read_only: false
  ]

  @type t :: %__MODULE__{
          name: String.t(),
          description: String.t(),
          schema: map(),
          run: (map(), Troupe.Tool.Ctx.t() -> Troupe.Tool.result()),
          server: String.t(),
          remote_name: String.t(),
          default_permission: :auto | :ask | :deny,
          files: boolean(),
          outside: boolean(),
          title: String.t() | nil,
          summary: String.t() | nil,
          view: String.t() | nil,
          read_only: boolean()
        }

  @doc "Build a Troupe tool from one entry of a server's `tools/list`."
  @spec new(Server.t(), map()) :: t()
  def new(%Server{} = server, listed) do
    remote_name = listed["name"]
    view = Views.uri_of(listed)
    about_view = view && %{server: server.name, tool: remote_name, uri: view}

    %__MODULE__{
      name: MCP.tool_name(server.name, remote_name),
      remote_name: remote_name,
      server: server.name,
      description: description_of(server, listed),
      schema: listed["inputSchema"] || %{"type" => "object", "properties" => %{}},
      default_permission: server.permission,
      files: Server.stores_files?(server, remote_name),
      outside: Server.outside_text?(server, remote_name),
      view: view,
      run: fn args, ctx ->
        server
        |> call(remote_name, args, ctx)
        |> finish(ctx, &read_view(server, &1, ctx), about_view)
      end
    }
    |> Map.merge(said(listed))
  end

  @doc """
  A call's raw answer as its result: the text the model reads, cut at the session's limit,
  with the tool's view attached; or, for a call that asked for its answer to be saved, the
  file and what is said of it (`Troupe.Tools.SaveAnswer`), which makes no view, since the
  view would be handed the first lines as the tool's result. `read` reads the view's page.
  """
  @spec finish(
          {:ok, term()} | {:said, String.t()} | {:error, String.t()},
          Troupe.Tool.Ctx.t(),
          (String.t() -> term()),
          map() | nil
        ) :: Troupe.Tool.result()
  def finish(raw, %{save_to: nil} = ctx, read, about_view) do
    raw
    |> rendered()
    |> Output.cap_result(ctx)
    |> Views.attach(read, about_view, ctx)
  end

  def finish(raw, ctx, _read, _about_view), do: SaveAnswer.deliver(raw, ctx)

  # A raw answer as the text of a result: what the server said, or what Troupe said for it.
  # A result that says `isError` is a failed call: the server answered, and the tool did not
  # do its work. The model reads the same words, as an error's.
  defp rendered({:ok, %{"isError" => true} = result}), do: {:error, failure_text(result)}
  defp rendered({:ok, result}), do: {:ok, render(result)}
  defp rendered({:said, text}), do: {:ok, text}
  defp rendered({:error, text}), do: {:error, text}

  @no_reason "the server said the call failed, and gave no reason"

  @doc "What a result that says `isError` reads as: its text, or that it gave no reason."
  @spec failure_text(map()) :: String.t()
  def failure_text(%{"content" => _blocks} = result) do
    case render(result) do
      "(no output)" -> @no_reason
      text -> text
    end
  end

  def failure_text(result) do
    case Map.delete(result, "isError") do
      empty when map_size(empty) == 0 -> @no_reason
      _said -> render(result)
    end
  end

  @doc """
  What a server says of one tool for a person, from its `tools/list` entry: its
  `title`, its own description as `summary`, and its `readOnlyHint` as `read_only`.
  """
  @spec said(map()) :: %{title: String.t() | nil, summary: String.t() | nil, read_only: boolean()}
  def said(listed) do
    %{
      title: title_of(listed),
      summary: text_of(listed["description"]),
      read_only: get_in(listed, ["annotations", "readOnlyHint"]) == true
    }
  end

  @doc "A tool as a status lists it for a person: its server's name for it, and `said/1`."
  @spec about(t()) :: map()
  def about(%__MODULE__{} = tool),
    do: %{
      name: tool.remote_name,
      title: tool.title,
      summary: tool.summary,
      read_only: tool.read_only
    }

  # The tool's `title`, or its annotations' (the older place for it), when either is text.
  defp title_of(listed),
    do: text_of(listed["title"]) || text_of(get_in(listed, ["annotations", "title"]))

  defp text_of(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      text -> text
    end
  end

  defp text_of(_value), do: nil

  defp description_of(server, listed) do
    text = listed["description"] || "A tool provided by the #{server.name} MCP server."
    String.trim(text) <> "\n\nProvided by the #{server.name} MCP server."
  end

  # The session's identity goes as metadata, for the server's logs. Never as a token: a
  # server that received one could act as that user against anything else trusting the
  # same issuer, and it has no need to act as anyone.
  defp call(%Server{credential_mode: :person} = server, remote_name, args, ctx) do
    case MCP.person_credential(server, ctx) do
      # Whose it is goes beside it, so the MCP session it opens replaces only an older one
      # of the same person's when their token is renewed.
      {:ok, credential} ->
        server = %{server | credential: credential, owner: MCP.owner_of(ctx)}
        dispatch(server, remote_name, args, ctx)

      {:error, :not_connected} ->
        # A structured refusal the model can read and relay, not a 401 it will retry four
        # times. Not an error on purpose: nobody has connected this server, which is a fact
        # about the session's owner rather than a failure of the call, and the session
        # carries on.
        {:said, not_connected(server)}

      # A run the owner's connection is not lent to, which is for its owner to change.
      {:error, {:not_approved, why}} ->
        {:said, not_approved(server, why)}

      {:error, reason} ->
        {:error, describe(reason)}
    end
  end

  defp call(%Server{oauth: %{}} = server, remote_name, args, ctx),
    do: invoke_raw(server, remote_name, args, meta(ctx))

  # The profile's own identity: its token, renewed before it runs out, and a new one tried
  # once on a `401`; on a server told who the turn is for, the assertion that names them
  # beside it.
  defp call(%Server{credential_mode: :client_credentials} = server, remote_name, args, ctx) do
    call_tool = &Client.call_tool(&1, remote_name, args, meta(ctx))

    case MCP.authorized(server, &MCP.acting_for(&1, ctx, call_tool)) do
      {:ok, result} -> {:ok, result}
      {:error, reason} -> {:error, describe(reason)}
    end
  end

  defp call(server, remote_name, args, ctx), do: dispatch(server, remote_name, args, ctx)

  # A tool's view, read with the credential the call went out with, by the same four paths:
  # the person's own, the person's sign-in, the profile's identity, or the server's own.
  defp read_view(server, uri, ctx) do
    case read_as(server, uri, ctx) do
      {:ok, contents} -> {:ok, contents}
      {:error, reason} -> {:error, describe(reason)}
    end
  end

  defp read_as(%Server{credential_mode: :person} = server, uri, ctx) do
    with {:ok, credential} <- MCP.person_credential(server, ctx),
         do: Client.read_resource(%{server | credential: credential, owner: MCP.owner_of(ctx)}, uri)
  end

  defp read_as(%Server{oauth: %{}} = server, uri, _ctx),
    do: OAuth.authorized(server, &Client.read_resource(&1, uri))

  defp read_as(%Server{credential_mode: :client_credentials} = server, uri, _ctx),
    do: MCP.authorized(server, &Client.read_resource(&1, uri))

  defp read_as(server, uri, _ctx), do: Client.read_resource(server, uri)

  @doc """
  Call one of a person's own servers' tools as a session's tool calls it, from outside a
  session too: what `mcp.call` answers a client that offers the server to a session
  somewhere else (Decision 748), with `meta` for the server's logs.

  A server that wants the person signed in (Decision 741) gets the daemon's token,
  refreshed and tried again once on a `401`. A sign-in that has run out is, like an
  unconnected person-mode server, a fact the model can relay rather than a failure to
  retry: the person signs in again and the next call works. So is a tool that wants a
  scope the sign-in did not grant (Decision 872), with the scope it named.
  """
  @spec invoke(Server.t(), String.t(), map(), map()) :: Troupe.Tool.result()
  def invoke(%Server{credential_mode: :profile} = server, remote_name, args, meta),
    do: server |> invoke_raw(remote_name, args, meta) |> rendered()

  defp invoke_raw(%Server{credential_mode: :profile} = server, remote_name, args, meta) do
    case OAuth.authorized(server, &Client.call_tool(&1, remote_name, args, meta)) do
      {:ok, result} -> {:ok, result}
      {:error, :sign_in_required} -> {:said, sign_in_required(server)}
      {:error, {:sign_in_required, scope}} -> {:said, scope_required(server, scope)}
      {:error, reason} -> {:error, describe(reason)}
    end
  end

  defp dispatch(server, remote_name, args, ctx) do
    case Client.call_tool(server, remote_name, args, meta(ctx)) do
      {:ok, result} -> {:ok, result}
      {:error, reason} -> {:error, describe(reason)}
    end
  end

  defp meta(ctx) do
    %{
      "troupe/session" => ctx.session_id,
      "troupe/agent" => Enum.join(ctx.agent_path, "/")
    }
  end

  defp sign_in_required(server) do
    Jason.encode!(%{
      "error" => "sign_in_required",
      "server" => server.name,
      "hint" =>
        "#{server.name} acts as the person who runs this session, and their sign-in to it " <>
          "has run out or was never made: they sign in with /mcp sign-in #{server.name} in " <>
          "the terminal, or Sign in on the desktop app's Tools and skills, then ask again"
    })
  end

  # The same answer, for a sign-in that is good but grants less than this tool wants. The
  # person decides whether to grant it; nothing signs in for them.
  defp scope_required(server, scope) do
    Jason.encode!(%{
      "error" => "sign_in_required",
      "server" => server.name,
      "scope" => scope,
      "hint" =>
        "#{server.name} acts as the person who runs this session, and this tool wants more " <>
          "than their sign-in grants: the scope #{scope}. If they choose to grant it, they " <>
          "sign in again with /mcp sign-in #{server.name} in the terminal, or Sign in on the " <>
          "desktop app's Tools and skills, which asks for it, then ask again"
    })
  end

  defp not_connected(server) do
    Jason.encode!(%{
      "error" => "not_connected",
      "server" => server.name,
      "hint" =>
        "connect #{server.name} in Troupe under Connections, then ask again — " <>
          "this server acts as you, and nobody has given it a credential of yours"
    })
  end

  defp not_approved(server, why) do
    Jason.encode!(%{
      "error" => "not_approved",
      "server" => server.name,
      "hint" =>
        "this run may not use #{server.name}: #{why}. Its trigger's owner says yes to it " <>
          "on the trigger, and the next run may"
    })
  end

  @doc """
  A `tools/call` result as the text a model reads, from a remote server or a local one.
  MCP returns content blocks. Text is what a model can read; anything else is named
  rather than dumped, because a base64 image in a tool result is a wasted context
  window.
  """
  @spec render(term()) :: String.t()
  def render(%{"content" => blocks}) when is_list(blocks) do
    blocks
    |> Enum.map_join("\n", fn
      %{"type" => "text", "text" => text} -> text
      %{"type" => type} -> "[#{type} content]"
      other -> inspect(other)
    end)
    |> String.trim()
    |> case do
      "" -> "(no output)"
      text -> text
    end
  end

  def render(result), do: Jason.encode!(result)

  @doc """
  Why a call to a server failed, as a sentence a model can relay and an administrator can
  act on: the server's refusal, a status, or what kept it from being reached.
  """
  @spec describe(term()) :: String.t()
  def describe({:mcp_error, %{"message" => message}}), do: "the MCP server refused: #{message}"

  def describe({:unauthorized, _challenge}),
    do: "the MCP server answered 401: it wants a credential it was not given"

  def describe(reason) when is_binary(reason), do: reason
  def describe({:not_approved, why}), do: "this run may not use that connection: #{why}"

  def describe({:acting_for_refused, reason}),
    do:
      "the MCP server answered 403: it refused the assertion of who this turn is for " <>
        "(#{reason}), and a call without it would have been answered as the system alone"

  def describe({:unexpected_status, 403, _body}),
    do: "the MCP server answered 403: the identity this call went out as may not use this tool"

  def describe({:insufficient_scope, challenge}) do
    case OAuth.challenge(challenge)["scope"] do
      scope when is_binary(scope) and scope != "" ->
        "the MCP server answered 403: this tool wants the scope #{scope}, which the " <>
          "credential this call went out with was not granted"

      _none ->
        "the MCP server answered 403: this tool wants a scope the credential this call " <>
          "went out with was not granted, and did not say which"
    end
  end

  def describe({:unexpected_status, status, _body}), do: "the MCP server answered #{status}"
  # A transport's own words (a name that does not resolve, a certificate refused) say more
  # than its struct printed.
  def describe(%{__exception__: true} = exception),
    do: "the MCP server could not be reached: #{Exception.message(exception)}"

  def describe(reason), do: "the MCP server could not be reached: #{inspect(reason)}"
end
