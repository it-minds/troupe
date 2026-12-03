defmodule Troupe.MCP.Server do
  @moduledoc """
  One configured MCP server.

  In `troupe_protocol` rather than in core because two very different callers hold this
  same contract: a worker pod, which offers a *profile's* MCP servers to every session on
  it, and a harness, which offers a *person's* to one session they are attached to. Both
  speak the same wire protocol to the same kind of server, and a second copy of it in the
  TUI would be a second thing to keep in step.

  The credential is held here as a resolved value because the worker has to send it, but
  it arrives as a *reference* — the name of a secret the pod was given — and that is the
  only form anything else ever sees. `inspect/1` is overridden for the same reason: a
  crash report with a bearer token in it is a leaked credential. The headers a person's
  own server's entry names (Decision 820) often are one, and it leaves them out too.
  """

  @enforce_keys [:name, :url]
  defstruct [
    :name,
    :url,
    :credential,
    :credential_ref,
    # Whose credential goes out with a call. `:profile` is the service account in
    # `credential`, resolved once at discovery and the same for every session.
    # `:person` is the session's owner, and there is nothing resolved here at all: the
    # value is read per session, at call time, from the key manager. `:client_credentials`
    # is the profile's own identity, a token the pod gets by signing an assertion through
    # the key manager and puts in `credential` per call (Decision 747).
    credential_mode: :profile,
    # Whose `credential` a person-mode call carries: the session's owner, as the pod was
    # told at activation, set per call beside the credential. `nil` when nobody said, and
    # on every other mode.
    owner: nil,
    header: "authorization",
    timeout_ms: 30_000,
    # What a bundle said about this server's tools: the permission they start at, and
    # which of them may be offered at all. Applied at discovery, so an unlisted tool is
    # not merely denied but absent from what a model can see.
    permission: :ask,
    tools: :all,
    # Where the organisation keeps files (`stores: files`): the harness names this server's
    # tools to its agents as where a file the person asks for goes first, all of them or
    # those `files` names. Declared, never guessed from a tool's name.
    stores: nil,
    files: :all,
    # Its tools return text someone outside the session wrote (`returns: outside_text`): a
    # document, a page, a record. The harness says so to the model in front of each result,
    # for all of the server's tools or those `outside_text` names. Declared, never guessed.
    returns: nil,
    outside_text: :all,
    # A person's own server that wants them signed in (Decision 741): where the daemon
    # keeps that sign-in, so `credential` is filled per call from it. Never set on a
    # pod, which holds nobody's sign-in.
    oauth: nil,
    # Where the MCP sessions this server issues are kept (`Troupe.MCP.Sessions`, Decision
    # 746): the table of whoever calls it, a local session or a pod. `nil` opens one per
    # call.
    sessions: nil,
    # The headers a person's own server's entry names (Decision 820), `{name, value}` with
    # each `{env:VAR}` already read, sent with every request beside the credential. A
    # bundle's server has none: it carries its one credential.
    headers: [],
    # A person's own server, called from their machine (Decision 875): every request goes
    # to an address its name was resolved to and checked at, never a link-local, cloud
    # metadata or unspecified one (`Troupe.MCP.Address`). Set by the daemon, never from a
    # file; a pod's egress is its network policy's.
    pinned: false,
    # A function told of each request that goes out to the server, as it comes back: an
    # administrator's test call reads what crossed the wire from it. `nil` everywhere
    # else, and never told the credential.
    trace: nil,
    # A server the profile calls as itself that is told who a turn is for: each call in a
    # turn with a person or a team behind it carries an assertion the plane signed naming
    # them, beside the profile's own token. Only with `:client_credentials`, whose token
    # names the system the assertion's `act` must equal.
    acting_for: false,
    # That assertion, set per call beside the credential and sent as
    # `X-Acting-For-Assertion`; `nil` on a call that names nobody.
    assertion: nil
  ]

  @type t :: %__MODULE__{
          name: String.t(),
          url: String.t(),
          credential: String.t() | nil,
          credential_ref: String.t() | nil,
          owner: String.t() | nil,
          header: String.t(),
          timeout_ms: pos_integer(),
          permission: :ask | :auto,
          tools: :all | [String.t()],
          stores: :files | nil,
          files: :all | [String.t()],
          returns: :outside_text | nil,
          outside_text: :all | [String.t()],
          oauth: map() | nil,
          sessions: :ets.tid() | nil,
          headers: [{String.t(), String.t()}],
          pinned: boolean(),
          trace: (map() -> term()) | nil,
          acting_for: boolean(),
          assertion: String.t() | nil
        }

  # What the client sends on its own, per request: a header of the entry's with one of
  # these names would go out twice, or say something about the session it has no say in.
  @reserved ~w(accept content-type content-length host connection transfer-encoding
               mcp-session-id mcp-protocol-version x-acting-for-assertion)
  @acting_for_header "x-acting-for-assertion"
  @token ~r/^[!#$%&'*+.^_`|~0-9A-Za-z-]+$/

  @doc """
  Build a server from configuration, resolving its secret reference.

  The reference names an environment variable, because that is how a pod receives a
  secret it was granted: the operator mounts it, the container sees it, and nothing in
  between — not the plane, not a config bundle, not the panel — ever holds the value.
  """
  @spec from_config(map() | keyword()) :: t()
  def from_config(config) do
    config = Map.new(config, fn {key, value} -> {to_string(key), value} end)
    reference = config["credential_ref"] || config["secret_ref"]
    mode = mode(config["credential_mode"])

    %__MODULE__{
      name: config["name"],
      url: config["url"],
      credential_ref: reference,
      credential_mode: mode,
      # Nothing is resolved for a person-mode server. There is no environment variable
      # to read and the value is not the pod's to hold: it belongs to whoever owns the
      # session, and is fetched per call. Nor for the profile's own identity, whose token
      # runs out and is asked for per call too.
      credential: if(mode == :profile, do: resolve(reference, config["credential"]), else: nil),
      header: config["header"] || "authorization",
      timeout_ms: config["timeout_ms"] || 30_000,
      permission: permission(config["permission"]),
      tools: allowlist(config["tools"]),
      stores: stores(config["stores"]),
      files: allowlist(config["files"]),
      returns: returns(config["returns"]),
      outside_text: allowlist(config["outside_text"]),
      headers: header_list(config["headers"]),
      # Said of a server the profile calls as itself, and of no other: a server called with
      # a service account's secret or a person's own credential has no system for `act`.
      acting_for: config["acting_for"] == true and mode == :client_credentials
    }
  end

  # Only the one word: anything else stores nothing the harness would name.
  defp stores(value) when value in ["files", :files], do: :files
  defp stores(_value), do: nil

  @doc """
  Whether a tool of this server is where the organisation keeps files: the server says
  `stores: files`, and its `files` names the tool or names none.
  """
  @spec stores_files?(t(), String.t()) :: boolean()
  def stores_files?(%__MODULE__{stores: :files, files: :all}, _remote_name), do: true
  def stores_files?(%__MODULE__{stores: :files, files: names}, remote_name), do: remote_name in names
  def stores_files?(%__MODULE__{}, _remote_name), do: false

  # Only the one word, as `stores` is read.
  defp returns(value) when value in ["outside_text", :outside_text], do: :outside_text
  defp returns(_value), do: nil

  @doc """
  Whether a tool of this server returns outside text: the server says
  `returns: outside_text`, and its `outside_text` names the tool or names none.
  """
  @spec outside_text?(t(), String.t()) :: boolean()
  def outside_text?(%__MODULE__{returns: :outside_text, outside_text: :all}, _remote_name), do: true

  def outside_text?(%__MODULE__{returns: :outside_text, outside_text: names}, remote_name),
    do: remote_name in names

  def outside_text?(%__MODULE__{}, _remote_name), do: false

  # In name order, so two reads of one entry are one credential to `Troupe.MCP.Sessions`;
  # a name the client sends itself is left out, which `header_problem/1` refused already.
  defp header_list(headers) when is_map(headers) do
    headers
    |> Enum.filter(fn {name, value} -> is_binary(name) and is_binary(value) end)
    |> Enum.reject(fn {name, _value} -> String.downcase(name) in @reserved end)
    |> Enum.sort()
  end

  defp header_list(_none), do: []

  @doc """
  Why an entry's headers cannot be sent, or `nil`: a name that is not an HTTP token, a
  value with a line break or another control character in it, or a name the client
  sends itself (`Accept`, `Mcp-Session-Id` and the like).
  """
  @spec header_problem(%{optional(String.t()) => String.t()}) :: String.t() | nil
  def header_problem(headers) when is_map(headers) do
    Enum.find_value(Enum.sort(headers), fn {name, value} ->
      cond do
        not Regex.match?(@token, name) ->
          "headers: #{inspect(name)} is not a header name"

        String.downcase(name) in @reserved ->
          "headers: #{name} is sent by Troupe itself, and cannot be set"

        not is_binary(value) or String.match?(value, ~r/[\x00-\x08\x0A-\x1F\x7F]/) ->
          "headers: the value of #{name} has a line break or a control character in it"

        true ->
          nil
      end
    end)
  end

  # Anything but an explicit `person` is `profile`: a typo in a bundle should leave a
  # server reaching out as the service account it always did, never start sending
  # somebody's own credential somewhere.
  defp mode(value) when value in ["person", :person], do: :person

  defp mode(value) when value in ["client_credentials", :client_credentials],
    do: :client_credentials

  defp mode(_value), do: :profile

  @doc """
  The slot a person-mode server's credential lives in, under its person.

  The bundle's `credential_ref` in person mode, which defaults to the server's name.
  """
  @spec slot(t()) :: String.t()
  def slot(%__MODULE__{credential_ref: ref, name: name}), do: ref || name

  # Anything but an explicit `auto` is `ask`. A typo in a bundle should make a tool ask
  # more, never less.
  defp permission(value) when value in ["auto", :auto], do: :auto
  defp permission(_value), do: :ask

  defp allowlist(list) when is_list(list), do: Enum.filter(list, &is_binary/1)
  defp allowlist(_all), do: :all

  @doc "Whether a tool the server listed may be offered under this configuration."
  @spec offers?(t(), String.t()) :: boolean()
  def offers?(%__MODULE__{tools: :all}, _remote_name), do: true
  def offers?(%__MODULE__{tools: list}, remote_name), do: remote_name in list

  defp resolve(nil, explicit), do: explicit

  defp resolve(reference, explicit) do
    case System.get_env(reference) do
      nil -> explicit
      "" -> explicit
      value -> value
    end
  end

  @doc """
  The headers a call to this server carries: the ones its entry names (Decision 820), and
  the credential, which wins over one of the entry's with the same name — a sign-in's
  token over an `Authorization` written in the file, since the token is the one kept
  fresh. Last, the acting-for assertion where a call carries one.
  """
  @spec headers(t()) :: [{String.t(), String.t()}]
  def headers(%__MODULE__{} = server), do: credentialed(server) ++ assertion(server)

  defp credentialed(%__MODULE__{credential: nil, headers: headers}), do: headers

  defp credentialed(%__MODULE__{} = server) do
    credential = String.downcase(server.header)

    Enum.reject(server.headers, fn {name, _value} -> String.downcase(name) == credential end) ++
      [{server.header, value_for(server)}]
  end

  defp assertion(%__MODULE__{assertion: assertion}) when is_binary(assertion),
    do: [{@acting_for_header, assertion}]

  defp assertion(_server), do: []

  @doc """
  The headers an MCP session is kept under and ended with: a call's, without the acting-for
  assertion. The assertion names whoever one call is for and is renewed within minutes; the
  session is the system's, opened with its token, and shared by every call it makes.
  """
  @spec lasting([{String.t(), String.t()}]) :: [{String.t(), String.t()}]
  def lasting(headers),
    do: Enum.reject(headers, fn {name, _value} -> name == @acting_for_header end)

  # A bearer token is conventionally prefixed; anything else — an API key header — is
  # sent as it is.
  defp value_for(%__MODULE__{header: "authorization", credential: credential}) do
    if String.contains?(credential, " "), do: credential, else: "Bearer " <> credential
  end

  defp value_for(%__MODULE__{credential: credential}), do: credential

  defimpl Inspect do
    import Inspect.Algebra

    def inspect(server, opts) do
      concat([
        "#Troupe.MCP.Server<",
        to_doc(
          %{name: server.name, url: server.url, credential_ref: server.credential_ref},
          opts
        ),
        ">"
      ])
    end
  end
end
