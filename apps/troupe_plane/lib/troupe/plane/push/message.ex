defmodule Troupe.Plane.Push.Message do
  @moduledoc """
  A push message's body, encrypted for one browser as RFC 8291 lays it out (`aes128gcm`,
  RFC 8188), so the push service that carries it reads none of it.

  The browser gave two keys when it subscribed: its P-256 public key (`p256dh`) and a
  16-byte authentication secret (`auth`). Each message has a key pair of its own and a
  salt of its own, made here and thrown away after: the shared secret is an ECDH between
  the message's private key and the browser's public one, mixed with the authentication
  secret, and the content key and nonce come from that and the salt. The body is one
  record: the header (salt, record size, the message's public key) and the ciphertext with
  its tag. Nothing here needs the plane's VAPID key, which only says who sent it
  (`Troupe.Plane.Push.Key`).

  `:crypto` does all of it; there is no library in between.
  """

  # One record, never more: what the plane sends is a few hundred bytes of lifecycle.
  @record_size 4096
  # The record's tag, and the one byte that says it is the last.
  @tag_size 16
  @limit @record_size - @tag_size - 1

  @typedoc "The browser's half: its public key (65 bytes, uncompressed) and its secret (16 bytes)."
  @type keys :: %{p256dh: binary(), auth: binary()}

  @doc """
  The encrypted body for `plaintext`. `opts` may give `:salt` and `:keys` (`{public,
  private}`), which a test sets to RFC 8291's example; otherwise both are fresh.
  """
  @spec encrypt(binary(), keys(), keyword()) :: {:ok, binary()} | {:error, String.t()}
  def encrypt(plaintext, %{p256dh: ua_public, auth: auth_secret}, opts \\ [])
      when is_binary(plaintext) do
    cond do
      byte_size(plaintext) > @limit ->
        {:error, "is at most #{@limit} bytes"}

      not public_key?(ua_public) ->
        {:error, "names a P-256 public key"}

      byte_size(auth_secret) != 16 ->
        {:error, "names a 16-byte authentication secret"}

      true ->
        {:ok, seal(plaintext, ua_public, auth_secret, opts)}
    end
  end

  @doc "Whether `key` is a P-256 public key, uncompressed: what a browser's `p256dh` is."
  @spec public_key?(term()) :: boolean()
  def public_key?(<<4, _point::binary-size(64)>>), do: true
  def public_key?(_key), do: false

  defp seal(plaintext, ua_public, auth_secret, opts) do
    salt = Keyword.get_lazy(opts, :salt, fn -> :crypto.strong_rand_bytes(16) end)

    {as_public, as_private} =
      Keyword.get_lazy(opts, :keys, fn -> :crypto.generate_key(:ecdh, :prime256v1) end)

    ecdh_secret = :crypto.compute_key(:ecdh, ua_public, as_private, :prime256v1)

    # RFC 8291 section 3.4: the input keying material is bound to both public keys and the
    # browser's secret, so a message read by anybody without that secret decrypts to nothing.
    prk_key = hmac(auth_secret, ecdh_secret)
    ikm = hmac(prk_key, "WebPush: info" <> <<0>> <> ua_public <> as_public <> <<1>>)

    # RFC 8188 section 2.2: the content key and nonce, from the salt.
    prk = hmac(salt, ikm)
    <<cek::binary-size(16), _rest::binary>> = hmac(prk, "Content-Encoding: aes128gcm" <> <<0, 1>>)
    <<nonce::binary-size(12), _rest::binary>> = hmac(prk, "Content-Encoding: nonce" <> <<0, 1>>)

    # The last record's delimiter is 2, and no padding follows it.
    {ciphertext, tag} =
      :crypto.crypto_one_time_aead(:aes_128_gcm, cek, nonce, plaintext <> <<2>>, <<>>, true)

    salt <>
      <<@record_size::unsigned-big-32, byte_size(as_public)::8>> <>
      as_public <> ciphertext <> tag
  end

  defp hmac(key, data), do: :crypto.mac(:hmac, :sha256, key, data)
end
