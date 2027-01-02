defmodule Troupe.Plane.Connections do
  @moduledoc """
  What a person has connected, how they connect one more, and how they take one back.

  A person-mode MCP server reaches out as the session's owner, with a credential that
  person put in the key manager themselves. This module is everything the plane is
  allowed to know about that, which is deliberately very little:

  * **whether** a slot has been filled — `list` on the key manager's metadata, which
    answers versions and timestamps and no value at all;
  * **an assertion** for the caller's own name at the key manager, which the client
    exchanges itself;
  * **removing** a slot its person asks to have removed, with a token good for that one
    slot and able to read nothing.

  Every function here takes that name, `User.kms_name/1`, and not the subject: the name
  is fixed when a person is first known and their subject is not (Decision 755).

  ## The plane never holds the value, and never holds a token that could read it

  `grant/2` does not take a value and does not return one. It returns an assertion the
  plane has just signed for the caller — the same kind a pod exchanges — and the client
  presents that to the key manager to get a token scoped to its own subtree.

  That is stronger than answering with a token the plane minted on the caller's behalf,
  which is what `stage-6.md` §3c sketched: a token the plane minted is a token the plane
  held, and a plane that held one could have read the slot. Here the only thing that
  crosses is a signed statement of *who the caller is*, which the plane is entitled to
  make because it is the thing that authenticated them.

  ## Removal is the person's

  `delete/2` is asked for by the person whose slot it is and nobody else: an admin can
  retire a server from the bundle and can neither read nor remove somebody's credential.
  The plane's own token cannot delete it either; for each removal the plane signs an
  assertion for `troupe-connect`, whose token deletes that one slot's versions and reads
  nothing.
  """

  alias Troupe.KMS
  alias Troupe.Plane.{Bundles, Fleet, Tokens}
  alias Troupe.Protocol.Bundle, as: Document
  alias Troupe.Protocol.Error

  @typedoc "A server that acts as its person: its name, the slot its value is in, its host."
  @type server :: %{
          name: String.t(),
          slot: String.t(),
          host: String.t() | nil,
          summary: String.t() | nil
        }

  @doc "The servers of a profile's current bundle that act as the person, by name."
  @spec person_servers(String.t()) :: [server()]
  def person_servers(profile) do
    with %{config_bundle_channel: channel} <- Fleet.get_profile(profile),
         %{} = bundle <- Bundles.current(channel),
         {:ok, %{mcp_servers: servers}} <- Document.validate(bundle.content) do
      for server <- servers, server.credential_mode == :person do
        %{
          name: server.name,
          slot: server.credential_ref || server.name,
          host: URI.parse(server.url).host,
          summary: server.about && server.about.summary
        }
      end
    else
      _ -> []
    end
  end

  @doc """
  Whether this person has put something in this slot, and when it was last written.

  `{:error, _}` where the key manager cannot be asked, which is not the same as nothing
  being there.
  """
  @spec state(String.t(), String.t()) ::
          {:ok, :absent} | {:ok, {:present, String.t() | nil}} | {:error, term()}
  def state(name, slot), do: metadata(name, slot)

  @doc """
  Whether this person has put something in this slot.

  `false` where the key manager cannot be reached, because "we could not ask" and "there
  is nothing there" lead to the same next step for the person — connect it — and an error
  in a listing of six servers would hide the five that answered.
  """
  @spec connected?(String.t(), String.t()) :: boolean()
  def connected?(name, slot) do
    case metadata(name, slot) do
      {:ok, {:present, _at}} -> true
      _other -> false
    end
  end

  @doc """
  What a client needs in order to write its own credential into a slot.

  The assertion, and where to spend it. No value in, no value out.
  """
  @spec grant(String.t(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def grant(name, slot), do: assertion(name, KMS.slot_path(name, slot))

  @doc """
  The same assertion, for any path under this person's own subtree.

  A private session's key is at `troupe/people/<name>/sessions/<id>`, which the person
  policy covers for the same reason it covers their MCP slots: it is theirs. The daemon
  sealing that session needs a key manager token exactly as a pod does, and gets one the
  same way — a signed statement of who the caller is, exchanged by the caller.

  The path is spelled out rather than left to the client, and so is the name. A client
  that built its own would one day build one under somebody else, and be refused — which
  is right, and confusing — and one that took its subject for the name would look in the
  wrong place for anybody moved to another claim.
  """
  @spec assertion(String.t(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def assertion(name, path),
    do: answer(Tokens.mint_kms_assertion(name), Tokens.kms_audience(), role(), name, path)

  @doc """
  What a private session's owner puts its key in one invitee's slot with: an assertion for
  that invitee (by their name at the key manager) and that session, and where to spend it,
  answered as `assertion/2` is. The key manager gives for it a token that may create in
  that slot and do nothing else; the plane holds none.
  """
  @spec invite_grant(String.t(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def invite_grant(name, session_id) do
    answer(
      Tokens.mint_kms_invite_assertion(name, session_id),
      KMS.Policy.invite_audience(),
      KMS.Policy.invite_policy_name(),
      name,
      KMS.invited_prefix(name, session_id)
    )
  end

  defp answer({:ok, assertion, claims}, audience, role, name, path) do
    {:ok,
     %{
       "assertion" => assertion,
       "expires_at" => claims["exp"],
       "audience" => audience,
       "key_manager" => %{
         "address" => address(),
         "mount" => mount(),
         "auth_path" => auth_path(),
         "role" => role,
         "name" => name,
         "path" => path
       }
     }}
  end

  defp answer({:error, reason}, _audience, _role, _name, _path),
    do: {:error, Error.new(:unavailable, %{reason: inspect(reason)})}

  @doc """
  Remove what this person put in `slot`, every version of it. Nothing there is not an
  error.
  """
  @spec delete(String.t(), String.t()) :: :ok | {:error, Error.t()}
  def delete(name, slot) do
    with {:ok, assertion, _claims} <- Tokens.mint_kms_connect_assertion(name, slot),
         {:ok, %{token: token}} <-
           KMS.OpenBao.jwt_login(
             address(),
             auth_path(),
             KMS.Policy.connect_policy_name(),
             assertion
           ),
         :ok <- destroy(name, slot, token) do
      :ok
    else
      _refused ->
        {:error,
         Error.new(:unavailable, %{
           reason:
             "the key manager did not remove it; an administrator may need to run the " <>
               "OpenBao setup again"
         })}
    end
  end

  defp destroy(name, slot, token) do
    path = name |> KMS.slot_path(slot) |> encode()

    case Req.request(
           method: :delete,
           url: address() <> "/v1/#{mount()}/metadata/#{path}",
           headers: [{"x-vault-token", token}],
           retry: false,
           receive_timeout: 5_000
         ) do
      {:ok, %{status: status}} when status in [200, 204, 404] -> :ok
      {:ok, %{status: status}} -> {:error, {:unexpected_status, status}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Whether `slot` is written as a slot is, whether or not any server asks for it now."
  @spec slot_name?(term()) :: boolean()
  def slot_name?(slot),
    do: is_binary(slot) and Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9_.-]{0,127}\z/, slot)

  @doc """
  Refuse a slot no bundle on the caller's profiles asks for.

  Not a security boundary — the key manager's policy is, and it would refuse a path under
  anybody else regardless. This is so that a typo puts nothing in a slot that will never
  be read, which is a credential sitting somewhere for no reason.
  """
  @spec known_slot([String.t()], String.t()) :: :ok | {:error, Error.t()}
  def known_slot(slots, slot) do
    if slot in slots do
      :ok
    else
      {:error,
       Error.new(:not_found, %{
         slot: slot,
         reason: "no server on your profiles asks for that slot",
         slots: Enum.sort(slots)
       })}
    end
  end

  # -- the key manager --------------------------------------------------------

  # KV v2 metadata: versions and timestamps, never a value. The plane's policy has `list`
  # and `read` here and nothing at all on the data path, which is the same absence that
  # stops it reading a session key.
  defp metadata(name, slot) do
    path = name |> KMS.slot_path(slot) |> encode()

    case Req.request(
           method: :get,
           url: address() <> "/v1/#{mount()}/metadata/#{path}",
           headers: [{"x-vault-token", token()}],
           decode_body: true,
           retry: false,
           receive_timeout: 5_000
         ) do
      {:ok, %{status: 200, body: body}} -> {:ok, {:present, written_at(body)}}
      {:ok, %{status: 404}} -> {:ok, :absent}
      {:ok, %{status: status}} -> {:error, {:unexpected_status, status}}
      {:error, reason} -> {:error, reason}
    end
  end

  # When the latest version was written, from the metadata's own timestamp.
  defp written_at(%{"data" => %{"updated_time" => at}}) when is_binary(at), do: at
  defp written_at(_body), do: nil

  defp encode(path) do
    path
    |> String.split("/")
    |> Enum.map_join("/", &URI.encode(&1, fn char -> URI.char_unreserved?(char) end))
  end

  defp config, do: Application.get_env(:troupe_plane, :transit, [])
  defp address, do: config()[:address]
  defp token, do: config()[:token] || ""
  defp mount, do: Tokens.kv_mount()

  defp auth_path do
    Application.get_env(:troupe_plane, :person_auth_path, "jwt")
  end

  defp role do
    Application.get_env(:troupe_plane, :person_role, KMS.Policy.person_policy_name())
  end
end
