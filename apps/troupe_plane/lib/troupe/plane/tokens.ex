defmodule Troupe.Plane.Tokens do
  @moduledoc """
  Minting session tokens, without ever holding a signing key.

  The plane assembles the header and the payload and asks OpenBao's transit engine to
  sign the result. The private key never leaves OpenBao and the plane has no way to
  export it, so a compromised plane can mint tokens while it is compromised and forge
  nothing afterwards — and the same OpenBao policy that allows signing allows nothing
  under the session-key paths, which is the Forbidden list's "no plane credential that
  can read session keys".

  ES256 over P-256, because the public half is a JWK a worker can cache and check
  offline, and because transit will marshal an ECDSA signature in JWS form directly.

  The `kid` is the key's RFC 7638 thumbprint rather than a name we assign, so the plane
  that minted a token and the worker that fetched the JWKS agree on it with nothing kept
  in step between them.

  What the plane presents to OpenBao is `Troupe.Plane.Tokens.Credential`'s concern: a
  static token where one is configured, and otherwise a Kubernetes-auth login cached
  for the length of its lease. Every function here answers `{:error, :no_kms_credential}`
  when there is neither, and nothing here has a default to fall back on.
  """

  alias Troupe.KMS.Policy
  alias Troupe.Plane.Tokens.Credential
  alias Troupe.Protocol.Token

  @key_name "troupe-session-tokens"
  @default_lifetime 15 * 60

  @doc """
  Mint a session token.

  `:audience` is the pod's worker id — required, and the reason a token cannot be
  replayed against another pod of the same profile.
  """
  @spec mint(map(), keyword()) :: {:ok, String.t(), map()} | {:error, term()}
  def mint(claims, opts \\ []) do
    lifetime = min(Keyword.get(opts, :lifetime, @default_lifetime), Token.max_lifetime_seconds())
    now = Keyword.get(opts, :now, System.system_time(:second))

    audience =
      Keyword.get_lazy(opts, :audience, fn -> Map.get(claims, "aud") end)

    payload =
      claims
      |> Map.merge(%{
        "aud" => audience,
        "iat" => now,
        "nbf" => now,
        "exp" => now + lifetime,
        "jti" => 16 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
      })
      |> put_issuer(opts)

    with {:ok, jwk} <- public_jwk(opts),
         header = %{"alg" => "ES256", "typ" => "JWT", "kid" => Token.thumbprint(jwk)},
         signing_input = segment(header) <> "." <> segment(payload),
         {:ok, signature} <- sign(signing_input, opts) do
      {:ok, signing_input <> "." <> signature, payload}
    end
  end

  defp put_issuer(payload, opts) do
    case Keyword.get(opts, :issuer, issuer()) do
      nil -> payload
      issuer -> Map.put(payload, "iss", issuer)
    end
  end

  @doc """
  Mint an assertion a pod exchanges for a key-manager token of the session's *owner*.

  The same signer that mints session tokens, a different audience, and one claim that
  matters: `sub` is the person the session belongs to, by their name at the key manager
  (`User.kms_name/1`, Decision 755), which is their subject unless they have been moved to
  another claim since they were first known. OpenBao's JWT auth method verifies it against
  the transit key's public half and issues a token whose policy is templated on that name
  — so a pod running Ada's session can read Ada's slots and nothing else, and a stolen
  plane mints assertions and reads nothing.

  Short-lived on purpose. The pod exchanges it once at activation and holds the *Bao*
  token for the life of the session, as it already does for the data key; the assertion
  itself is worth nothing a minute later.

  Deliberately not a session token. A session token's audience is a pod and its claims
  are about a session; this one's audience is the key manager and its claim is about a
  person, and a single token doing both would be a token that works in two places when
  one of them is compromised.
  """
  @kms_audience "troupe-kms"
  @assertion_lifetime 60

  @spec mint_kms_assertion(String.t(), keyword()) ::
          {:ok, String.t(), map()} | {:error, term()}
  def mint_kms_assertion(name, opts \\ []) when is_binary(name) do
    mint(
      %{"sub" => name},
      Keyword.merge(
        [audience: @kms_audience, lifetime: @assertion_lifetime],
        opts
      )
    )
  end

  @doc "The audience a key-manager assertion carries, which its JWT role binds."
  @spec kms_audience() :: String.t()
  def kms_audience, do: @kms_audience

  @doc """
  Mint the assertion a private session's owner exchanges to put its key in one invitee's
  slot: the invitee's name at the key manager and the session, and nothing about the owner.

  Its own audience, so it is good at the invite role alone. The `sub` is opaque and one per
  invitee and session, lower case because OpenBao folds the case of alias names.
  """
  @spec mint_kms_invite_assertion(String.t(), String.t(), keyword()) ::
          {:ok, String.t(), map()} | {:error, term()}
  def mint_kms_invite_assertion(invitee, session_id, opts \\ [])
      when is_binary(invitee) and is_binary(session_id) do
    pair = :sha256 |> :crypto.hash([invitee, 0, session_id]) |> Base.encode16(case: :lower)

    mint(
      %{"sub" => "invite-" <> pair, "invitee" => invitee, "session" => session_id},
      Keyword.merge(
        [audience: Policy.invite_audience(), lifetime: @assertion_lifetime],
        opts
      )
    )
  end

  @doc """
  Mint the assertion that lends one slot to a run: the person's name at the key manager and
  the slot, and nothing of the session's.

  Its own audience, so it is good at the lease role alone. The `sub` is opaque and one per
  name and slot, lower case because OpenBao folds the case of alias names.
  """
  @spec mint_kms_lease_assertion(String.t(), String.t(), keyword()) ::
          {:ok, String.t(), map()} | {:error, term()}
  def mint_kms_lease_assertion(name, slot, opts \\ []) when is_binary(name) and is_binary(slot),
    do: mint_for_slot("lease-", Policy.lease_audience(), name, slot, opts)

  @doc """
  Mint the assertion the plane itself exchanges to take back one slot a person asked it
  to remove, as `mint_kms_lease_assertion/3` with the role `troupe-connect`.
  """
  @spec mint_kms_connect_assertion(String.t(), String.t(), keyword()) ::
          {:ok, String.t(), map()} | {:error, term()}
  def mint_kms_connect_assertion(name, slot, opts \\ []) when is_binary(name) and is_binary(slot),
    do: mint_for_slot("connect-", Policy.connect_audience(), name, slot, opts)

  defp mint_for_slot(prefix, audience, name, slot, opts) do
    pair = :sha256 |> :crypto.hash([name, 0, slot]) |> Base.encode16(case: :lower)

    mint(
      %{"sub" => prefix <> pair, "name" => name, "slot" => slot},
      Keyword.merge([audience: audience, lifetime: @assertion_lifetime], opts)
    )
  end

  @doc """
  The JWKS a worker caches.

  Every version of the transit key, not only the current one: a token minted moments
  before a rotation carries the old `kid` and stays good until it expires.
  """
  @spec jwks(keyword()) :: {:ok, map()} | {:error, term()}
  def jwks(opts \\ []) do
    case read_key(opts) do
      {:ok, %{"keys" => versions}} ->
        keys =
          versions
          |> Enum.sort_by(fn {version, _} -> -String.to_integer(version) end)
          |> Enum.flat_map(fn {_version, %{"public_key" => pem}} -> [jwk_of(pem)] end)
          |> Enum.reject(&is_nil/1)

        {:ok, %{"keys" => keys}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "The current public key as a JWK, which is what a `kid` is derived from."
  @spec public_jwk(keyword()) :: {:ok, map()} | {:error, term()}
  def public_jwk(opts \\ []) do
    with {:ok, %{"keys" => versions, "latest_version" => latest}} <- read_key(opts) do
      case versions[Integer.to_string(latest)] do
        %{"public_key" => pem} -> {:ok, jwk_of(pem)}
        _ -> {:error, :no_public_key}
      end
    end
  end

  defp jwk_of(pem) do
    {_module, map} = pem |> JOSE.JWK.from_pem() |> JOSE.JWK.to_map()

    map
    |> Map.put("use", "sig")
    |> Map.put("alg", "ES256")
    |> then(&Map.put(&1, "kid", Token.thumbprint(&1)))
  rescue
    _ -> nil
  end

  # -- OpenBao ----------------------------------------------------------------

  defp sign(signing_input, opts) do
    body = %{
      "input" => Base.encode64(signing_input),
      "hash_algorithm" => "sha2-256",
      # Transit's JWS marshalling is r || s, fixed width — exactly what ES256 wants.
      # Its default is ASN.1 DER, which no JWT verifier will accept.
      "marshaling_algorithm" => "jws"
    }

    case request(:post, "/v1/#{mount(opts)}/sign/#{key_name(opts)}", body, opts) do
      {:ok, %{"data" => %{"signature" => signature}}} -> {:ok, strip(signature)}
      {:ok, other} -> {:error, {:unexpected_response, other}}
      error -> error
    end
  end

  # `vault:v1:<signature>`, and with JWS marshalling the signature is already unpadded
  # base64url — which is what a JWT wants, so there is nothing to convert. The key
  # version is implied by the `kid`, so only the bytes matter here.
  defp strip(signature), do: signature |> String.split(":") |> List.last()

  defp read_key(opts) do
    request(:get, "/v1/#{mount(opts)}/keys/#{key_name(opts)}", nil, opts)
    |> case do
      {:ok, %{"data" => data}} -> {:ok, data}
      {:ok, other} -> {:error, {:unexpected_response, other}}
      error -> error
    end
  end

  @doc """
  A request to the plane's OpenBao, with the plane's own credential: what every call here
  makes, and what `Troupe.Plane.GitHub.Key` makes for the GitHub App's transit key.

  The credential comes from `Credential`, which is also told when OpenBao refuses it.
  A 403 on a token that was exchanged for a ServiceAccount token means the lease has
  gone, one way or another, and is worth exactly one fresh login and one more try; a
  403 on a static token is a policy problem that a retry would only repeat.
  """
  @spec request(:get | :post, String.t(), map() | nil, keyword()) ::
          {:ok, term()} | {:error, term()}
  def request(method, path, body, opts \\ []) do
    config = config(opts)

    with {:ok, address} <- address(config),
         {:ok, token} <- Credential.fetch(config) do
      url = address <> path

      timeout = Keyword.get(opts, :receive_timeout, 5_000)

      method
      |> perform(url, token, body, timeout)
      |> retry_refused(config, token, &perform(method, url, &1, body, timeout))
    end
  end

  defp retry_refused({:error, {:unexpected_status, 403, _}} = refused, config, token, again) do
    if config[:token] do
      refused
    else
      Credential.forget(config, token)

      with {:ok, fresh} <- Credential.fetch(config), do: again.(fresh)
    end
  end

  defp retry_refused(other, _config, _token, _again), do: other

  defp perform(method, url, token, body, timeout) do
    options =
      [
        method: method,
        url: url,
        headers: [{"x-vault-token", token}],
        decode_body: true,
        retry: false,
        receive_timeout: timeout
      ] ++ if(body, do: [json: body], else: [])

    case Req.request(options) do
      {:ok, %{status: status, body: body}} when status in 200..299 -> {:ok, body}
      {:ok, %{status: 404}} -> {:error, :not_found}
      {:ok, %{status: status, body: body}} -> {:error, {:unexpected_status, status, body}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp config(opts), do: Keyword.merge(Application.get_env(:troupe_plane, :transit, []), opts)

  # No default. `config.exs` names the development OpenBao for `dev` and `test`, and
  # `runtime.exs` names the cluster's; a plane with neither is not pointed anywhere, and
  # saying so beats signing against a port on localhost that happens to be open.
  defp address(config) do
    case config[:address] do
      nil -> {:error, :no_kms_address}
      address -> {:ok, address}
    end
  end

  @doc "Where the plane's transit engine is mounted in its OpenBao."
  @spec mount(keyword()) :: String.t()
  def mount(opts \\ []), do: config(opts)[:mount] || "transit"

  @doc "The newest version of the transit key `name`: what a key imported beside it rotates."
  @spec latest_version(String.t(), keyword()) :: {:ok, pos_integer()} | {:error, term()}
  def latest_version(name, opts \\ []) do
    case request(:get, "/v1/#{mount(opts)}/keys/#{name}", nil, opts) do
      {:ok, %{"data" => %{"latest_version" => version}}} -> {:ok, version}
      {:ok, other} -> {:error, {:unexpected_response, other}}
      error -> error
    end
  end

  @doc "Where the key-value engine the plane destroys session and invite keys in is mounted."
  @spec kv_mount() :: String.t()
  def kv_mount, do: "secret"

  defp key_name(opts), do: config(opts)[:key] || @key_name

  defp issuer, do: Application.get_env(:troupe_plane, :issuer)

  defp segment(map), do: map |> Jason.encode!() |> Base.url_encode64(padding: false)
end
