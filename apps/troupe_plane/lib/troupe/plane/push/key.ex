defmodule Troupe.Plane.Push.Key do
  @moduledoc """
  The plane's VAPID key (RFC 8292): who a push message is from, as a push service checks it.

  A P-256 key in OpenBao's transit engine, `troupe-plane-web-push` unless the deployment
  names another (`:web_push_key` in the plane's `:transit` configuration), made the first
  time anything asks for it and never exportable, as the plane's signing key is
  (`Troupe.Plane.Signing`): the plane asks transit to sign a token and holds no copy of
  the key. Its public half is what a browser subscribes with (`applicationServerKey`), and
  a push service refuses a message signed by any other, so a rotation would leave every
  subscription unusable until its browser subscribed again; nothing here rotates it.

  The plane's OpenBao policy for it is `Troupe.KMS.Policy.web_push/2`: create and read the
  key, sign with it; nothing that exports it.
  """

  alias Troupe.Plane.Tokens

  @default_name "troupe-plane-web-push"

  # A push service takes a token for at most a day (RFC 8292 section 2); twelve hours
  # leaves room for a clock that is a little out.
  @lifetime_seconds 12 * 3600

  @doc "The transit key's name."
  @spec name() :: String.t()
  def name, do: Application.get_env(:troupe_plane, :transit, [])[:web_push_key] || @default_name

  @doc """
  The public half, as a browser takes it: the uncompressed point, 65 bytes, base64url
  without padding. Made first where there is no key.
  """
  @spec public_key(keyword()) :: {:ok, String.t()} | {:error, term()}
  def public_key(opts \\ []) do
    with {:ok, point} <- point(opts), do: {:ok, Base.url_encode64(point, padding: false)}
  end

  @doc """
  The `Authorization` header for a message to the push service at `endpoint`: a token
  for that service's origin, signed by transit, and the public key it is checked with.
  """
  @spec authorization(String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def authorization(endpoint, opts \\ []) do
    now = Keyword.get_lazy(opts, :now, fn -> System.system_time(:second) end)

    claims =
      %{"aud" => audience(endpoint), "exp" => now + @lifetime_seconds}
      |> put_subject()

    signing_input =
      encode(%{"typ" => "JWT", "alg" => "ES256"}) <> "." <> encode(claims)

    with {:ok, public} <- public_key(opts),
         {:ok, signature} <- sign(signing_input, opts) do
      {:ok, "vapid t=#{signing_input}.#{signature}, k=#{public}"}
    end
  end

  # The push service's origin, which is what it checks the token was made for.
  defp audience(endpoint) do
    %URI{scheme: scheme, host: host, port: port} = URI.parse(endpoint)

    if port == URI.default_port(scheme),
      do: "#{scheme}://#{host}",
      else: "#{scheme}://#{host}:#{port}"
  end

  # Who to write to about this sender: the plane's own address, where it has one. Apple's
  # service refuses a token without one.
  defp put_subject(claims) do
    case Application.get_env(:troupe_plane, :base_url) do
      "https://" <> _rest = url -> Map.put(claims, "sub", String.trim_trailing(url, "/"))
      _none -> Map.put(claims, "sub", "mailto:web-push@troupe.invalid")
    end
  end

  defp encode(map), do: map |> Jason.encode!() |> Base.url_encode64(padding: false)

  # -- transit ------------------------------------------------------------------------

  defp point(opts) do
    case read(opts) do
      {:error, :not_found} ->
        with :ok <- create(opts), do: read(opts)

      other ->
        other
    end
  end

  defp read(opts) do
    case Tokens.request(:get, "/v1/#{Tokens.mount(opts)}/keys/#{name()}", nil, opts) do
      {:ok, %{"data" => %{"type" => "ecdsa-p256", "keys" => keys, "latest_version" => latest}}} ->
        keys |> Map.get(to_string(latest), %{}) |> Map.get("public_key") |> decode_pem()

      {:ok, %{"data" => %{"type" => type}}} ->
        {:error, {:not_ecdsa_p256, type}}

      {:ok, other} ->
        {:error, {:unexpected_response, other}}

      error ->
        error
    end
  end

  # Not exportable, and no plaintext backup. Two replicas making it at once is one key,
  # which the read after says.
  defp create(opts) do
    body = %{"type" => "ecdsa-p256", "exportable" => false, "allow_plaintext_backup" => false}

    case Tokens.request(:post, "/v1/#{Tokens.mount(opts)}/keys/#{name()}", body, opts) do
      {:ok, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # Transit's PEM of the public key, as the 65-byte point a browser takes.
  defp decode_pem(pem) when is_binary(pem) do
    case :public_key.pem_decode(pem) do
      [entry | _rest] ->
        case :public_key.pem_entry_decode(entry) do
          {{:ECPoint, <<4, _xy::binary-size(64)>> = point}, _parameters} -> {:ok, point}
          _other -> {:error, :no_public_key}
        end

      [] ->
        {:error, :no_public_key}
    end
  end

  defp decode_pem(_none), do: {:error, :no_public_key}

  # ES256 as a JWS signs it: r and s, 32 bytes each, which transit gives with `jws`
  # marshalling, base64url already.
  defp sign(input, opts) do
    body = %{
      "input" => Base.encode64(input),
      "hash_algorithm" => "sha2-256",
      "marshaling_algorithm" => "jws"
    }

    case Tokens.request(:post, "/v1/#{Tokens.mount(opts)}/sign/#{name()}", body, opts) do
      {:ok, %{"data" => %{"signature" => "vault:v" <> rest}}} ->
        case String.split(rest, ":", parts: 2) do
          [_version, signature] -> {:ok, signature}
          _unread -> {:error, :unexpected_signature}
        end

      {:ok, other} ->
        {:error, {:unexpected_response, other}}

      error ->
        error
    end
  end
end
