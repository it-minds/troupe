defmodule Troupe.Plane.Triggers.Signature do
  @moduledoc """
  A sender's signature over a webhook trigger's deliveries, which fires it beside its key.

  An issue tracker or a chat signs each delivery with an HMAC over the body, in a header of
  its own, and lets nobody set an `Authorization` header; so the key alone needs a relay in
  between that checks the sender and adds the bearer. Three schemes cover the senders that
  ask for it:

  * `hmac_sha256_hex`: the body's HMAC-SHA256 as hex in the header the trigger names, with
    or without a `sha256=` in front (Linear's `Linear-Signature`, GitHub-style senders);
  * `standard_webhooks`: `webhook-signature` is one or more `v1,<base64>` over
    `<webhook-id>.<webhook-timestamp>.<body>`, the secret `whsec_` and base64 (Svix, GitLab);
  * `slack_v0`: `X-Slack-Signature` is `v0=` and the hex HMAC over
    `v0:<X-Slack-Request-Timestamp>:<body>`.

  The two with a timestamp are refused more than five minutes either side of the plane's
  clock, so a delivery somebody recorded cannot be sent again later.

  The secret is either minted here and shown once, or pasted where the sender issues its
  own (Linear and Slack do). Either way it is imported into transit as an HMAC key that
  cannot be exported (`Troupe.Plane.TransitHmac`), one per trigger, and the row keeps only
  the scheme, the header and the key's version.
  """

  alias Troupe.Plane.TransitHmac

  @schemes ~w(hmac_sha256_hex standard_webhooks slack_v0)

  # The header each fixed scheme signs in, as the sender spells it.
  @fixed %{"standard_webhooks" => "webhook-signature", "slack_v0" => "X-Slack-Signature"}

  @window_seconds 300

  # Below this a secret is guessable from one signed delivery. Svix's are 24 bytes.
  @min_bytes 16
  @max_bytes 512

  # Transit takes an HMAC key of 32 bytes and more. HMAC pads a key shorter than SHA-256's
  # 64-byte block with zeros to the block's length, so a shorter secret padded with zeros
  # to 32 bytes is the same key and computes the same MAC.
  @transit_min_bytes 32

  # Not a header a sender signs in: the bearer's own, and the ones a proxy rewrites.
  @not_a_signature ~w(authorization content-type content-length host idempotency-key)

  @doc "The schemes a trigger's signature may be checked with."
  @spec schemes() :: [String.t()]
  def schemes, do: @schemes

  @doc "How far a signed timestamp may be from the plane's clock, in seconds."
  @spec window_seconds() :: pos_integer()
  def window_seconds, do: @window_seconds

  @doc "The transit key a trigger's signature secret is held under."
  @spec transit_name(String.t()) :: String.t()
  def transit_name(trigger_id), do: "troupe-trigger-" <> trigger_id

  @doc """
  What a `signature` argument says, checked before anything is written: the scheme, the
  header it is read from, and the secret where one was pasted (`nil` to have one minted).
  `current` is the signature the trigger has, whose scheme and header a rotation that names
  neither keeps.
  """
  @spec read(term(), map() | nil) ::
          {:ok, %{scheme: String.t(), header: String.t(), secret: String.t() | nil}}
          | {:error, String.t()}
  def read(spec, current \\ nil)

  def read(%{} = spec, current) when not is_struct(spec) do
    spec = Map.new(spec, fn {key, value} -> {to_string(key), value} end)
    scheme = spec["scheme"] || (current && current.scheme)

    with {:ok, scheme} <- scheme(scheme),
         {:ok, header} <- header(scheme, spec["header"] || same_scheme_header(current, scheme)),
         {:ok, secret} <- secret(scheme, spec["secret"]) do
      {:ok, %{scheme: scheme, header: header, secret: secret}}
    end
  end

  def read(_spec, _current),
    do: {:error, "signature is {scheme, header, secret}, the secret left out to have one minted"}

  defp same_scheme_header(%{scheme: scheme, header: header}, scheme), do: header
  defp same_scheme_header(_current, _scheme), do: nil

  defp scheme(scheme) when scheme in @schemes, do: {:ok, scheme}

  defp scheme(nil),
    do: {:error, "signature.scheme is one of #{Enum.join(@schemes, ", ")}"}

  defp scheme(other),
    do: {:error, "signature.scheme #{inspect(other)} is not one of #{Enum.join(@schemes, ", ")}"}

  defp header("hmac_sha256_hex", header) when is_binary(header) do
    cond do
      not Regex.match?(~r/^[A-Za-z0-9-]{1,64}$/, header) ->
        {:error, "signature.header is a header's name, such as Linear-Signature"}

      String.downcase(header) in @not_a_signature ->
        {:error, "signature.header #{header} is not one a sender signs in"}

      true ->
        {:ok, header}
    end
  end

  defp header("hmac_sha256_hex", _none),
    do:
      {:error, "signature.header names the header the sender signs in, such as Linear-Signature"}

  defp header(scheme, header) do
    fixed = Map.fetch!(@fixed, scheme)

    if is_nil(header) or String.downcase(to_string(header)) == String.downcase(fixed),
      do: {:ok, fixed},
      else: {:error, "#{scheme} signs in #{fixed}, not #{header}"}
  end

  defp secret(scheme, secret), do: check_secret(scheme, secret, "signature.secret")

  @doc """
  Whether `secret` is one `scheme` can sign with: `{:ok, secret}`, `{:ok, nil}` where none
  was given and one is to be minted, or the refusal, naming `field`.
  """
  @spec check_secret(String.t(), term(), String.t()) ::
          {:ok, String.t() | nil} | {:error, String.t()}
  def check_secret("slack_v0", nil, field),
    do:
      {:error,
       "Slack issues the signing secret: paste it, from the app's Basic Information page, as #{field}"}

  def check_secret(_scheme, nil, _field), do: {:ok, nil}

  def check_secret(scheme, secret, field) when is_binary(secret) do
    with {:ok, bytes} <- key_bytes(scheme, secret) do
      cond do
        byte_size(bytes) < @min_bytes ->
          {:error, "#{field} is at least #{@min_bytes} bytes; leave it out to have one minted"}

        byte_size(bytes) > @max_bytes ->
          {:error, "#{field} is at most #{@max_bytes} bytes"}

        true ->
          {:ok, secret}
      end
    end
  end

  def check_secret(_scheme, _other, field), do: {:error, "#{field} is the sender's secret, as text"}

  # Standard Webhooks' secret is `whsec_` and the key in base64; the others' is the text.
  defp key_bytes("standard_webhooks", secret) do
    case secret |> String.replace_prefix("whsec_", "") |> Base.decode64(padding: false) do
      {:ok, bytes} -> {:ok, bytes}
      :error -> {:error, "a standard_webhooks secret is whsec_ and the key in base64"}
    end
  end

  defp key_bytes(_scheme, secret), do: {:ok, secret}

  @doc """
  A new secret for a scheme, as the sender is to be given it: 32 random bytes as 64 hex
  digits (what `openssl rand -hex 32` makes), or `whsec_` and their base64.
  """
  @spec mint(String.t()) :: String.t()
  def mint("standard_webhooks"),
    do: "whsec_" <> Base.encode64(:crypto.strong_rand_bytes(32))

  def mint(_scheme), do: 32 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)

  @doc "Import a trigger's secret into transit; answers the version transit holds it at."
  @spec store(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, pos_integer()} | {:error, term()}
  def store(trigger_id, scheme, secret, opts \\ []),
    do: store_as(transit_name(trigger_id), scheme, secret, opts)

  @doc """
  Import a secret `check_secret/3` passed into transit as the HMAC key `name`, padded as
  transit takes it; answers the version transit holds it at. A webhook channel's signing
  key is kept this way too (`Troupe.Plane.Notifications.Instances`).
  """
  @spec store_as(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, pos_integer()} | {:error, term()}
  def store_as(name, scheme, secret, opts \\ []) do
    {:ok, bytes} = key_bytes(scheme, secret)
    TransitHmac.import(name, pad(bytes), opts)
  end

  @doc "Take a trigger's secret out of transit, every version. `:ok` where there was none."
  @spec destroy(String.t(), keyword()) :: :ok | {:error, term()}
  def destroy(trigger_id, opts \\ []), do: TransitHmac.destroy(transit_name(trigger_id), opts)

  defp pad(bytes) when byte_size(bytes) < @transit_min_bytes,
    do: bytes <> :binary.copy(<<0>>, @transit_min_bytes - byte_size(bytes))

  defp pad(bytes), do: bytes

  @doc """
  Whether a delivery carries the signature its trigger's scheme asks for: `:ok`, `:refused`
  for one missing, malformed, stale or wrong, or an error for a transit that did not
  answer. `headers` are the request's, by lower-case name, as Plug keeps them; `now` is
  Unix seconds. Every comparison is constant-time.
  """
  @spec verify(map(), String.t(), %{String.t() => String.t()}, binary(), integer(), keyword()) ::
          :ok | :refused | {:error, term()}
  def verify(signature, trigger_id, headers, body, now, opts \\ [])

  def verify(%{scheme: "hmac_sha256_hex", header: header}, id, headers, body, _now, opts) do
    with {:ok, presented} <- hex(headers[String.downcase(header)], "sha256=") do
      compare(id, body, [presented], opts)
    end
  end

  def verify(%{scheme: "standard_webhooks"}, id, headers, body, now, opts) do
    with msg_id when is_binary(msg_id) and msg_id != "" <- headers["webhook-id"],
         {:ok, timestamp} <- timestamp(headers["webhook-timestamp"], now),
         [_ | _] = presented <- standard_signatures(headers["webhook-signature"]) do
      compare(id, "#{msg_id}.#{timestamp}.#{body}", presented, opts)
    else
      _missing -> :refused
    end
  end

  def verify(%{scheme: "slack_v0"}, id, headers, body, now, opts) do
    with {:ok, timestamp} <- timestamp(headers["x-slack-request-timestamp"], now),
         {:ok, presented} <- hex(headers["x-slack-signature"], "v0=", :required) do
      compare(id, "v0:#{timestamp}:#{body}", [presented], opts)
    end
  end

  def verify(_signature, _id, _headers, _body, _now, _opts), do: :refused

  defp compare(id, input, presented, opts) do
    case TransitHmac.hmac(transit_name(id), input, opts) do
      {:ok, expected} ->
        # Every candidate compared, so how many there were and which matched says nothing.
        matched =
          Enum.reduce(presented, false, fn candidate, matched ->
            (byte_size(candidate) == byte_size(expected) and
               :crypto.hash_equals(candidate, expected)) or matched
          end)

        if matched, do: :ok, else: :refused

      {:error, :no_secret} ->
        :refused

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp hex(value, prefix, required \\ :optional)

  defp hex(value, prefix, required) when is_binary(value) do
    digits =
      case {String.starts_with?(value, prefix), required} do
        {true, _} -> String.replace_prefix(value, prefix, "")
        {false, :optional} -> value
        {false, :required} -> nil
      end

    case digits && byte_size(digits) == 64 && Base.decode16(digits, case: :mixed) do
      {:ok, bytes} -> {:ok, bytes}
      _other -> :refused
    end
  end

  defp hex(_value, _prefix, _required), do: :refused

  # A space-separated list, each `v1,<base64>`; any other version is not one this checks.
  defp standard_signatures(value) when is_binary(value) do
    value
    |> String.split(" ", trim: true)
    |> Enum.flat_map(fn
      "v1," <> encoded ->
        case Base.decode64(encoded) do
          {:ok, bytes} -> [bytes]
          :error -> []
        end

      _other ->
        []
    end)
  end

  defp standard_signatures(_value), do: []

  defp timestamp(value, now) when is_binary(value) do
    case Integer.parse(value) do
      {seconds, ""} when abs(now - seconds) <= @window_seconds -> {:ok, value}
      _stale_or_not_a_number -> :refused
    end
  end

  defp timestamp(_value, _now), do: :refused
end
