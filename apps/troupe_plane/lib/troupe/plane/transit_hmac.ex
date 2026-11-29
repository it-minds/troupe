defmodule Troupe.Plane.TransitHmac do
  @moduledoc """
  An HMAC key in OpenBao's transit engine, which the plane can compute with and never read.

  A secret a sender signs its deliveries with is a credential somebody else holds too: the
  plane needs it to check a signature and must not keep it where a row, a log or a backup
  would carry it. So it is imported, wrapped for transit's bring-your-own-key import, as an
  HMAC key created without `exportable`, and every check asks transit for the HMAC of the
  bytes and compares it with the signature itself, in constant time. A second import is
  the key's next version, which is the rotation: transit computes with the newest.

  The GitHub App's webhook secret is one (`Troupe.Plane.GitHub.WebhookSecret`), and a
  webhook trigger's signature secret another (`Troupe.Plane.Triggers.Signature`).
  """

  alias Troupe.Plane.GitHub.Key
  alias Troupe.Plane.Tokens

  @doc """
  Import `secret` as the HMAC key `name`: a new key, or its next version where there is
  one. Answers the version transit now holds it at.
  """
  @spec import(String.t(), binary(), keyword()) :: {:ok, pos_integer()} | {:error, term()}
  def import(name, secret, opts \\ []) when is_binary(name) and is_binary(secret) do
    with {:ok, wrapping} <- Key.wrapping_key(opts),
         ciphertext = Key.wrap(secret, wrapping),
         {:ok, _} <- import_or_rotate(name, ciphertext, opts) do
      Tokens.latest_version(name, opts)
    end
  end

  @doc """
  The HMAC-SHA256 of `input` under the key `name`, as 32 bytes; `{:error, :no_secret}`
  where transit has no such key.
  """
  @spec hmac(String.t(), binary(), keyword()) :: {:ok, binary()} | {:error, term()}
  def hmac(name, input, opts \\ []) when is_binary(name) and is_binary(input) do
    path = "/v1/#{Tokens.mount(opts)}/hmac/#{name}/sha2-256"

    # Transit answers `vault:v<version>:<base64>`; the 32 bytes after it are the HMAC.
    case Tokens.request(:post, path, %{"input" => Base.encode64(input)}, opts) do
      {:ok, %{"data" => %{"hmac" => "vault:v" <> rest}}} ->
        [_version, encoded] = String.split(rest, ":", parts: 2)
        {:ok, Base.decode64!(encoded)}

      {:ok, other} ->
        {:error, {:unexpected_response, other}}

      {:error, :not_found} ->
        {:error, :no_secret}

      error ->
        error
    end
  end

  @doc "Delete the key `name`, every version. `:ok` where there was none."
  @spec destroy(String.t(), keyword()) :: :ok | {:error, term()}
  def destroy(name, opts \\ []), do: Key.destroy_key(name, opts)

  defp import_or_rotate(name, ciphertext, opts) do
    path = "/v1/#{Tokens.mount(opts)}/keys/#{name}"

    case Tokens.request(:get, path, nil, opts) do
      {:error, :not_found} ->
        Tokens.request(
          :post,
          path <> "/import",
          %{
            "ciphertext" => ciphertext,
            "type" => "hmac",
            "hash_function" => "SHA256",
            "exportable" => false,
            "allow_plaintext_backup" => false
          },
          opts
        )

      {:ok, %{"data" => %{"type" => "hmac"}}} ->
        Tokens.request(:post, path <> "/import_version", %{"ciphertext" => ciphertext}, opts)

      {:ok, %{"data" => %{"type" => other}}} ->
        {:error, {:key_type, other, "hmac"}}

      error ->
        error
    end
  end
end
