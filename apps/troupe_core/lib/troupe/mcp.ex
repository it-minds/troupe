defmodule Troupe.MCP do
  @moduledoc """
  Tools that live on somebody else's server.

  An MCP server is configured per profile: a name, a URL, and a *reference* to the
  secret holding its service credential. The worker resolves the reference, discovers
  the server's tools, and presents them as `mcp.<server>.<tool>` — ordinary tools from
  the agent loop's point of view, under the same allowlists, the same permission map and
  the same approval gate as `write_file`.

  Two rules about the credential, and both are Forbidden-list items rather than
  preferences.

  **A system MCP server sees the service credential and nothing else.** Not the session
  token, not the user's refresh token, not the subject's identity as an authorisation —
  the session's identity travels as *metadata* for the server's logs, never as
  something it could present elsewhere. A server that received a user token could act as
  that user against anything else that trusts the same issuer.

  **A secret reference is not a secret.** What is configured and what a panel shows is
  the name of a secret; the value is read from the environment the pod was given and
  never leaves it.
  """

  alias Troupe.MCP.{Client, Server, Tool}
  alias Troupe.Protocol.Principal

  require Logger

  @doc """
  The session owner's credential for a person-mode server, or why there is not one.

  A function the host installs, the way `:remote_tools` is installed, because reading it
  needs a key-manager token scoped to that person and `troupe_core` is not where that
  lives. A host that installs nothing answers `not_connected`, which is what a laptop
  and a local session both mean.

  Never cached here. The value belongs to whoever owns the session and the pod holds it
  for exactly as long as a call takes.
  """
  @spec person_credential(Server.t(), Troupe.Tool.Ctx.t()) ::
          {:ok, String.t()} | {:error, :not_connected | term()}
  def person_credential(%Server{} = server, ctx) do
    case Application.get_env(:troupe_core, :person_credentials) do
      fun when is_function(fun, 2) -> fun.(server, ctx)
      _none -> {:error, :not_connected}
    end
  end

  @doc """
  Run `call` as the profile's own identity, for a server it calls with client credentials
  (Decision 747): with the profile's token, and once more with a new one when the server
  answers `401`. Any other server is called as it is.

  The token comes from a function the host installs, as a person's credential does,
  because a pod gets one by signing an assertion through its key manager and that is not
  `troupe_core`'s to know. It is asked `(server, nil)` for the token it holds and
  `(server, rejected)` for one other than the token the server just refused. A host that
  installs nothing has no identity to call as, and says so.
  """
  @spec authorized(Server.t(), (Server.t() -> {:ok, term()} | {:error, term()})) ::
          {:ok, term()} | {:error, term()}
  def authorized(%Server{credential_mode: :client_credentials} = server, call) do
    with {:ok, token} <- profile_token(server, nil) do
      case call.(%{server | credential: token}) do
        {:error, {:unauthorized, _challenge}} -> once_more(server, token, call)
        other -> other
      end
    end
  end

  def authorized(%Server{} = server, call), do: call.(server)

  # Once, not in a loop: a second refusal of a token just issued is the identity lacking
  # something, which another token would only repeat.
  defp once_more(server, refused, call) do
    with {:ok, fresh} <- profile_token(server, refused) do
      call.(%{server | credential: fresh})
    end
  end

  @doc """
  The profile's token at a server it calls with client credentials, from the function the
  host installs: the token it holds, or one other than `rejected`. What `authorized/2`
  calls with, and what an administrator's test call reads the token's claims from.
  """
  @spec profile_token(Server.t(), String.t() | nil) :: {:ok, String.t()} | {:error, term()}
  def profile_token(server, rejected) do
    case Application.get_env(:troupe_core, :profile_tokens) do
      fun when is_function(fun, 2) ->
        fun.(server, rejected)

      _none ->
        {:error,
         "mcp server #{server.name}: is called with client credentials, and nothing here " <>
           "holds an identity to call it as"}
    end
  end

  @doc """
  Run `call` with who the turn is for, on a server the profile calls as itself that is told
  so (`Server.acting_for`): with the assertion the plane signed for this server and the
  turn's person or team, or with none where the plane names nobody (a repository trigger's
  run, a session nobody can be named on). Any other server is called as it is.

  The assertion narrows what the system is shown and never widens it, so a call that should
  carry one and cannot get it fails, saying why, rather than going out without it: the
  server would answer that as the system's own view. A server that refuses the assertion as
  expired gets a new one, once; it refuses any other reason because the assertion is built
  wrong, which a new one would repeat, and the reason is the call's error.

  The assertion comes from a function the host installs, as the profile's token does: a pod
  asks the plane, which knows who the session and the turn are for. It is asked
  `(server, %{session_id, actor}, nil)`, and `(server, …, refused)` for one other than the
  assertion the server just refused.
  """
  @spec acting_for(Server.t(), Troupe.Tool.Ctx.t(), (Server.t() -> answer)) :: answer
        when answer: {:ok, term()} | {:error, term()}
  def acting_for(%Server{acting_for: true} = server, ctx, call) do
    turn = %{session_id: ctx.session_id, actor: ctx.turn_actor}

    case assertion(server, turn, nil) do
      :none ->
        call.(server)

      {:ok, assertion} ->
        server
        |> Map.put(:assertion, assertion)
        |> call.()
        |> retried(server, turn, assertion, call)

      {:error, _sentence} = failed ->
        failed
    end
  end

  def acting_for(%Server{} = server, _ctx, call), do: call.(server)

  defp retried({:error, {:acting_for_refused, reason}} = refused, server, turn, assertion, call) do
    if expired?(reason), do: re_signed(server, turn, assertion, call), else: refused
  end

  defp retried(answer, _server, _turn, _assertion, _call), do: answer

  defp re_signed(server, turn, refused, call) do
    case assertion(server, turn, refused) do
      {:ok, fresh} -> call.(%{server | assertion: fresh})
      :none -> call.(server)
      {:error, _sentence} = failed -> failed
    end
  end

  defp expired?(reason), do: String.contains?(String.downcase(reason), "expired")

  defp assertion(server, turn, refused) do
    case Application.get_env(:troupe_core, :acting_for) do
      fun when is_function(fun, 3) ->
        fun.(server, turn, refused)

      _none ->
        {:error,
         "mcp server #{server.name}: is told who a turn is for, and nothing here signs the " <>
           "assertion that says it"}
    end
  end

  @doc """
  Which identity a call to this server goes out as, for the log — both halves of it.

  `subject` is whose credential went out: the profile's service account, or a person's.
  `actor` is who was running the session when it did: a person, or the principal a
  trigger fires as. They are usually the same person and are written anyway, because a
  field omitted when it matches is a field nobody can read afterwards — absent because
  they were equal, or absent because that day's code did not write it, are not
  distinguishable after the fact.

  The case worth the trouble is a person-mode server in a session a trigger started: the
  credential is a person's and the session is a principal's, and a single value had to
  pick one and hide the other.
  """
  @spec identity(Server.t(), Troupe.Tool.Ctx.t()) :: Principal.t()
  def identity(%Server{credential_mode: :person}, ctx) do
    case owner_of(ctx) do
      nil -> Principal.of("person:unknown", actor_of(ctx))
      subject -> Principal.of(subject, actor_of(ctx))
    end
  end

  # A profile-mode server's credential belongs to nobody: it is the service account the
  # operator injected, the same for every session. `"profile"` is the whole answer and
  # naming a person there would be a lie about whose it is.
  def identity(%Server{}, ctx), do: Principal.of("profile", actor_of(ctx))

  # Who the session runs as. The same value `session_created` recorded as its owner, so a
  # reader joining the two does not have to know which spelling each used.
  defp actor_of(ctx), do: owner_of(ctx) || "unknown"

  @doc """
  The subject a session belongs to, from the attribution a pod was told at activation.

  A session has **one** identity. If two people are attached and the server is
  person-mode, calls go out as the session's *owner*, fixed at activation and recorded in
  `session_created` — a collaborator acting through somebody else's credential is a thing
  people should be told once rather than discover.
  """
  @spec owner_of(Troupe.Tool.Ctx.t()) :: String.t() | nil
  def owner_of(%{config: %{attribution: %{owner: owner}}}) when is_binary(owner), do: owner
  def owner_of(_ctx), do: nil

  @doc """
  Discover a server's tools and present them as Troupe tools.

  A server that cannot be reached yields no tools rather than an error: a profile with
  four MCP servers and one of them down should lose that server's tools and keep
  working, not fail to start a session.

  The server's `tools` allowlist is applied here, at discovery, so a tool the bundle
  did not list is never built and never offered — absent from what the model can see
  rather than present and denied.
  """
  @spec tools(Server.t()) :: [Tool.t()]
  def tools(%Server{} = server) do
    case discover(server) do
      {:ok, tools} ->
        tools

      # A sentence already names the server and the cause: the token endpoint refused the
      # profile's client, the key is not in the key manager.
      {:error, reason} when is_binary(reason) ->
        Logger.warning("troupe: no tools from MCP server #{server.name}: #{reason}")
        []

      # Said in words and never the answer itself, whose body is the server's to fill.
      {:error, reason} ->
        Logger.warning("troupe: no tools from MCP server #{server.name}: #{Tool.describe(reason)}")
        []
    end
  end

  @doc """
  A server's tools, or why they could not be listed. `listing` is the server the list is
  asked of, where that differs from the one the tools are built on: a person-mode server
  is listed with their credential, and its tools carry none.
  """
  @spec discover(Server.t(), Server.t() | nil) :: {:ok, [Tool.t()]} | {:error, term()}
  def discover(%Server{} = server, listing \\ nil) do
    with {:ok, listed} <- authorized(listing || server, &Client.list_tools/1) do
      {:ok,
       listed
       |> Enum.filter(&Server.offers?(server, &1["name"]))
       |> Enum.map(&Tool.new(server, &1))}
    end
  end

  @doc "Every configured server's tools, for `Troupe.Tools`."
  @spec all_tools([Server.t()]) :: [Tool.t()]
  def all_tools(servers), do: Enum.flat_map(servers, &tools/1)

  @doc "The name a server's tool is called by."
  @spec tool_name(String.t(), String.t()) :: String.t()
  def tool_name(server, tool), do: "mcp.#{server}.#{tool}"

  @doc """
  Which server a tool name belongs to, or `nil` when it belongs to none.

      iex> Troupe.MCP.server_of("mcp.jira.create_issue")
      "jira"
      iex> Troupe.MCP.server_of("write_file")
      nil

  The inverse of `tool_name/2`, and the reason a session's entitlement filter can work
  on names rather than on the tool values: a client-hosted tool and a built-in are not
  an MCP server's and must not be narrowed by a set that never names them.
  """
  @spec server_of(String.t()) :: String.t() | nil
  def server_of("mcp." <> rest) do
    case String.split(rest, ".", parts: 2) do
      [server, _tool] -> server
      _ -> nil
    end
  end

  def server_of(_name), do: nil
end
