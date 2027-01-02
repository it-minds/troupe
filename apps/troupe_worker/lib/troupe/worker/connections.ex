defmodule Troupe.Worker.Connections do
  @moduledoc """
  A session's key-manager token, for the servers that act as its owner.

  One process for the pod, owning an ETS table of `session_id -> token`. Not one process
  per session: this is on the path of every call to a person-mode MCP server, and a
  lookup that queued behind a session's own manager would put a session's latency on its
  own tool calls.

  ## What is held, and for how long

  The **token**, never the credential. A slot's value is read at the moment a call needs
  it and is gone as soon as the call is made; what stays in memory is a token that can
  read that person's slots, which is exactly the shape the session's data key already
  has — in memory for the life of the session, never on disk.

  The token is obtained by exchanging an assertion the plane signs. The pod cannot mint
  one and cannot choose whose it is: it asks for the assertion of a session it is
  holding, and the plane reads the owner off the row. A pod that has been fenced, or that
  names a session belonging to another pod, is told `not_found`.

  The answer also names the owner's name at the key manager, which the token is for and
  their slots are under, and it is held beside the token. Not the owner the session was
  activated with: that is a subject, and a person moved to another claim keeps their name
  and not their subject (Decision 755). A plane from before that names none, and there
  the subject is the name.

  ## Why it refreshes rather than being handed one

  A token lives twenty minutes and a session can live all day. A pod handed one at
  activation would lose its person's credentials mid-afternoon with no way to ask for
  another, so the exchange happens on demand and again whenever the answer is that the
  token has expired. The plane is on the path of a round trip either way.

  Losing this table costs a round trip per live session and nothing else. There is
  nothing in it that is not derivable from an assertion the plane will sign again.

  ## A run of a person's own trigger

  Such a session is owned by a principal, which holds no credential. The pod asks the
  plane to lend the one slot for the one use (`connection.lease`), exchanges the
  assertion for a token good for that slot alone, reads it, and keeps neither the token
  nor the value. The plane decides every time, so nothing here remembers an answer.
  """

  use GenServer

  alias Troupe.KMS
  alias Troupe.KMS.Policy
  alias Troupe.MCP.Server
  alias Troupe.Worker.{Artifacts, Channels, MemoryRead, PersonTools, Proposals, UserMemory}
  alias Troupe.Worker.Plane.Link

  require Logger

  @table __MODULE__

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc """
  Install this pod as the answer to "what is this session owner's credential".

  Called once, at start-up. `Troupe.MCP` asks through the function registered here, which
  is how `troupe_core` reaches a credential it must not know how to fetch.
  """
  @spec install() :: :ok
  def install do
    Application.put_env(:troupe_core, :person_credentials, &__MODULE__.credential/2)
  end

  @doc """
  The value in a person-mode server's slot, for the owner of this session.

  `{:error, :not_connected}` where nobody has put one there, which is what the model is
  told and is a different thing from the call failing. `{:error, {:not_approved, why}}`
  where the session is a run the plane will not lend it to. `ctx[:use]` is `"list"` where
  the value is for listing the server's tools, which the audit of a lent one says.
  """
  @spec credential(Server.t(), map()) :: {:ok, String.t()} | {:error, term()}
  def credential(%Server{} = server, ctx) do
    case owner(ctx) do
      {:ok, "svc:" <> _principal} ->
        lease(ctx.session_id, server, Map.get(ctx, :use, "call"))

      {:ok, subject} ->
        with {:ok, token, name} <- token(ctx.session_id, subject) do
          read(name, Server.slot(server), token, ctx.session_id, subject)
        end

      error ->
        error
    end
  end

  @doc "Give up a session's token, because the session has gone."
  @spec forget(String.t()) :: :ok
  def forget(session_id) do
    if :ets.whereis(@table) != :undefined, do: :ets.delete(@table, session_id)
    PersonTools.forget(session_id)
  end

  @doc "What is held, for tests. Never the values — there are none — only which sessions."
  @spec sessions() :: [String.t()]
  def sessions do
    case :ets.whereis(@table) do
      :undefined -> []
      _table -> @table |> :ets.tab2list() |> Enum.map(&elem(&1, 0)) |> Enum.sort()
    end
  end

  # -- server -----------------------------------------------------------------

  @impl GenServer
  def init(opts) do
    Process.set_label("troupe connections")
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    if Keyword.get(opts, :install, true) do
      install()
      # And where an agent's entry for its person's own memory goes, asked of the plane
      # the same way: by the session, never by whose it is.
      UserMemory.install()
      # And where its sessions' `publish_artifact` sends an artifact, asked of the plane by
      # the session in the same way.
      Artifacts.install()
      # And how a session's turn asks whether the memory it holds is in force.
      MemoryRead.install()
      # And whether a session may propose something to its owner, and where their never goes.
      Proposals.install()
      # And where an agent's post to a chat channel goes.
      Channels.install()
    end

    {:ok, %{}}
  end

  # -- the exchange -----------------------------------------------------------

  defp owner(ctx) do
    case Troupe.MCP.owner_of(ctx) do
      nil -> {:error, :not_connected}
      subject -> {:ok, subject}
    end
  end

  defp token(session_id, subject) do
    case :ets.lookup(@table, session_id) do
      [{^session_id, token, name}] -> {:ok, token, name}
      [] -> exchange(session_id, subject)
    end
  end

  defp exchange(session_id, subject) do
    with {:ok, %{"assertion" => assertion} = answer} <-
           Link.request(Link, "kms.assertion", %{"session_id" => session_id}),
         {:ok, %{token: token}} <- KMS.OpenBao.jwt_login(address(), auth_path(), role(), assertion) do
      name = get_in(answer, ["key_manager", "name"]) || subject
      :ets.insert(@table, {session_id, token, name})
      {:ok, token, name}
    else
      {:error, reason} ->
        Logger.warning(
          "troupe worker: no key-manager token for #{session_id}: #{inspect(reason)}"
        )

        {:error, :not_connected}

      other ->
        {:error, {:unexpected_assertion, other}}
    end
  end

  # -- a run's lease ------------------------------------------------------------

  # Nothing of this is kept: not the assertion, not the token, not the value past the
  # request it was read for.
  defp lease(session_id, server, use) do
    params = %{"session_id" => session_id, "server" => server.name, "use" => use}

    case Link.request(Link, "connection.lease", params) do
      {:ok, %{"assertion" => assertion, "key_manager" => %{"name" => name, "slot" => slot}} = lent} ->
        if lent_here?(server, slot, lent["host"]),
          do: borrow(server, name, slot, assertion),
          else: {:error, {:not_approved, "#{server.name} here is not the server the yes was said to"}}

      {:ok, _other} ->
        {:error, "the plane answered something other than a lease"}

      # A plane from before leases: a run has no connection there.
      {:error, %{code: code}} when code in [-32_601, -32_001] ->
        {:error, :not_connected}

      {:error, %{code: -32_004} = error} ->
        {:error, {:not_approved, said(error)}}

      {:error, reason} ->
        Logger.warning(
          "troupe worker: no lease of #{server.name} for #{session_id}: #{said(reason)}"
        )

        {:error, "the plane did not answer whether #{server.name} may be used here"}
    end
  end

  # The value goes to this pod's server, so it has to be the slot and host the plane
  # lends for: a pod on an older bundle may hold another.
  defp lent_here?(server, slot, host),
    do: slot == Server.slot(server) and (is_nil(host) or URI.parse(server.url).host == host)

  defp borrow(server, name, slot, assertion) do
    role = config()[:lease_role] || Policy.lease_policy_name()

    with {:ok, %{token: token}} <- KMS.OpenBao.jwt_login(address(), auth_path(), role, assertion),
         {:ok, value} <- fetch_slot(name, slot, token) do
      {:ok, value}
    else
      {:error, :not_connected} ->
        {:error, :not_connected}

      {:error, reason} ->
        Logger.warning(
          "troupe worker: the key manager lent nothing for #{server.name}: #{status_of(reason)}"
        )

        {:error, "the key manager did not lend #{server.name}'s connection"}
    end
  end

  defp status_of({:unexpected_status, status, _body}), do: "it answered #{status}"
  defp status_of({:unexpected_status, status}), do: "it answered #{status}"
  defp status_of(:forbidden), do: "it answered 403"
  defp status_of(%{__exception__: true} = error), do: Exception.message(error)
  defp status_of(_reason), do: "it did not answer as expected"

  # The plane's reason, which never carries an assertion.
  defp said(%{data: %{reason: reason}}) when is_binary(reason), do: reason
  defp said(%{data: %{"reason" => reason}}) when is_binary(reason), do: reason
  defp said(%{message: message}) when is_binary(message), do: message
  defp said(_reason), do: "it did not say why"

  # A token that has expired is indistinguishable from one that was never right, and the
  # answer to both is the same: throw it away and exchange once more. Once, not in a
  # loop — a second refusal is a policy problem that a retry would only repeat.
  defp read(name, slot, token, session_id, subject) do
    case fetch_slot(name, slot, token) do
      {:error, :forbidden} ->
        :ets.delete(@table, session_id)

        with {:ok, fresh, name} <- exchange(session_id, subject) do
          fetch_slot(name, slot, fresh)
        end

      answer ->
        answer
    end
  end

  defp fetch_slot(name, slot, token) do
    path = KMS.slot_path(name, slot)

    case Req.request(
           method: :get,
           url: address() <> "/v1/#{mount()}/data/#{encode(path)}",
           headers: [{"x-vault-token", token}],
           decode_body: true,
           retry: false,
           receive_timeout: 10_000
         ) do
      {:ok, %{status: 200, body: body}} ->
        case get_in(body, ["data", "data", "value"]) do
          value when is_binary(value) and value != "" -> {:ok, value}
          _ -> {:error, :not_connected}
        end

      {:ok, %{status: 404}} ->
        {:error, :not_connected}

      {:ok, %{status: 403}} ->
        {:error, :forbidden}

      {:ok, %{status: status}} ->
        {:error, {:unexpected_status, status}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp encode(path) do
    path
    |> String.split("/")
    |> Enum.map_join("/", &URI.encode(&1, fn char -> URI.char_unreserved?(char) end))
  end

  defp config, do: Application.get_env(:troupe_worker, :kms, [])
  defp address, do: config()[:address] || "http://localhost:8200"
  defp mount, do: config()[:mount] || "secret"
  defp auth_path, do: config()[:person_auth_path] || "jwt"
  defp role, do: config()[:person_role] || Policy.person_policy_name()
end
