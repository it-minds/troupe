defmodule Troupe.KMS.Setup do
  @moduledoc """
  What an OpenBao administrator would write for a release, written by the chart's setup Job
  with a token the operator made for it (`Troupe.KMS.Policy.setup_token/1`).

  `plan/1` says what the release needs, from `Troupe.KMS.Policy` alone; `run/2` writes it,
  in order, each step once and idempotently, and says of each in one line whether it
  `wrote` it, found it `unchanged`, or `failed`:

  1. the transit and KV v2 engines, where they are not mounted;
  2. the plane's own transit keys, where they are missing, not exportable; a key already
     there is never touched, whatever its type;
  3. every policy the release renders, written where its text differs from what is there,
     so a policy edited by hand is put back;
  4. the roles that carry them: the plane's, and one per profile. A role is widened and
     never narrowed: a policy the role carries that the release does not name, an
     operator's own, stays on it;
  5. where people's keys are asked for, the `jwt` auth method, the invite policy, the
     mount's configuration (the session-token key's public halves and the plane's issuer,
     which OpenBao keeps on the mount and not on a role), the invite role, the lease
     policy and role that lend a connected value to a run and the connect ones that take
     it back, then the person policy and role. Where the invite policy or role could not be written the person policy is left
     as it was, so nobody loses the way to invite.

  A step that fails does not stop the rest; `run/2` answers `{:error, results}` when any
  did, which the Job turns into a failed hook. Nothing here deletes, reads a session key or
  writes under the KV mount.
  """

  alias Troupe.KMS.{OpenBao, Policy}

  @typedoc "One step's outcome: what it was, and wrote, unchanged or failed with why."
  @type result :: {String.t(), :wrote | :unchanged | :failed, String.t() | nil}

  @typedoc "What a release writes, as `plan/1` builds it."
  @type plan :: %{
          engines: [%{path: String.t(), type: String.t(), options: map()}],
          keys: [%{name: String.t(), type: String.t()}],
          policies: [
            %{name: String.t(), text: String.t() | {String.t(), (String.t() -> String.t())}}
          ],
          roles: [
            %{auth_path: String.t(), name: String.t(), fields: map(), policies: [String.t()]}
          ],
          people: nil | map()
        }

  @doc """
  What the release needs written.

  Options: the names `Policy.plane_grants/1` takes (`:kv_mount`, `:transit_mount`,
  `:session_key`, `:signing_key`, `:web_push_key`, `:github_key`, `:github_webhook_key`);
  `:auth_path`, `:plane_role`, `:namespace`, `:audience` for the plane's role;
  `:profiles`, a list of `{profile, teams}`, and `:namespace_prefix` for the workers';
  `:people`, `[issuer: ..., auth_path: "jwt"]` to set up people's keys, or nil.

  A profile with no team granted gets no policy and no role: OpenBao refuses an empty
  policy, and a pod with no team has no key to reach.
  """
  @spec plan(keyword()) :: plan()
  def plan(opts \\ []) do
    kv = Keyword.get(opts, :kv_mount, "secret")
    transit = Keyword.get(opts, :transit_mount, "transit")
    auth_path = Keyword.get(opts, :auth_path, "kubernetes")
    grants = Policy.plane_grants(opts)

    profiles =
      for {name, teams} <- Keyword.get(opts, :profiles, []), teams != [], do: {name, teams}

    signs = Policy.mcp_identity_policy_name()

    %{
      engines: [
        %{path: transit, type: "transit", options: %{}},
        %{path: kv, type: "kv", options: %{"version" => "2"}}
      ],
      keys: [
        %{name: Keyword.get(opts, :session_key, "troupe-session-tokens"), type: "ecdsa-p256"},
        %{name: Keyword.get(opts, :signing_key, "troupe-plane-signing"), type: "ed25519"},
        %{name: Keyword.get(opts, :web_push_key, "troupe-plane-web-push"), type: "ecdsa-p256"}
      ],
      policies:
        Enum.map(grants, &%{name: &1.policy, text: Policy.grant_policy(&1)}) ++
          for(
            {name, teams} <- profiles,
            do: %{name: Policy.worker_policy_name(name), text: Policy.worker(kv, teams)}
          ) ++
          [%{name: signs, text: {auth_path, &Policy.mcp_identity(transit, &1)}}],
      roles:
        [
          %{
            auth_path: auth_path,
            name: Keyword.get(opts, :plane_role, "troupe-plane"),
            fields: Policy.plane_role(opts),
            policies: Enum.map(grants, & &1.policy)
          }
        ] ++
          for {name, _teams} <- profiles do
            %{
              auth_path: auth_path,
              name: Policy.worker_role_name(name),
              fields: Policy.worker_role(name, opts),
              policies: [Policy.worker_policy_name(name), signs]
            }
          end,
      people: people(Keyword.get(opts, :people), kv, opts)
    }
  end

  defp people(nil, _kv, _opts), do: nil

  defp people(people, kv, opts) do
    auth_path = Keyword.get(people, :auth_path, "jwt")

    %{
      auth_path: auth_path,
      session_key: Keyword.get(opts, :session_key, "troupe-session-tokens"),
      issuer: Keyword.fetch!(people, :issuer),
      policy: %{name: Policy.person_policy_name(), text: {auth_path, &Policy.person(kv, &1)}},
      role: %{
        auth_path: auth_path,
        name: Policy.person_policy_name(),
        fields: Policy.person_role(Keyword.get(opts, :audience, "troupe-kms")),
        policies: [Policy.person_policy_name()]
      },
      invite_policy: %{
        name: Policy.invite_policy_name(),
        text: {auth_path, &Policy.invite(kv, &1)}
      },
      invite_role: %{
        auth_path: auth_path,
        name: Policy.invite_policy_name(),
        fields: Policy.invite_role(),
        policies: [Policy.invite_policy_name()]
      },
      slots: [
        slot_role(auth_path, kv, Policy.lease_policy_name(), &Policy.lease/2, Policy.lease_role()),
        slot_role(auth_path, kv, Policy.connect_policy_name(), &Policy.connect/2, Policy.connect_role())
      ]
    }
  end

  # A policy templated on one name and slot, and the role that carries it.
  defp slot_role(auth_path, kv, name, render, fields) do
    %{
      policy: %{name: name, text: {auth_path, &render.(kv, &1)}},
      role: %{auth_path: auth_path, name: name, fields: fields, policies: [name]}
    }
  end

  @doc """
  Write `plan` with the token in `opts[:token]`, at `opts[:address]`. Each step is said
  through `opts[:say]` (`IO.puts/1` unless given) as it is done.

  Refused, with nothing asked of OpenBao, without a token: setup never falls back to the
  credential a pod or a development configuration would use.
  """
  @spec run(plan(), keyword()) :: {:ok, [result()]} | {:error, [result()]} | {:error, String.t()}
  def run(plan, opts) do
    case Keyword.get(opts, :token) do
      token when is_binary(token) and token != "" ->
        bao = [
          address: Keyword.fetch!(opts, :address),
          token: token,
          transit_mount: transit_mount(plan)
        ]

        say = Keyword.get(opts, :say, &IO.puts/1)

        results =
          Enum.flat_map(
            [&engines/2, &keys/2, &policies/2, &roles/2, &people_steps/2],
            fn step -> Enum.map(step.(plan, bao), &said(&1, say)) end
          )

        if Enum.any?(results, &match?({_, :failed, _}, &1)),
          do: {:error, results},
          else: {:ok, results}

      _none ->
        {:error,
         "There is no setup token: the setup Job writes with the token in the Secret bao.setup.tokenSecret names, and without one it writes nothing."}
    end
  end

  defp transit_mount(plan),
    do: Enum.find_value(plan.engines, "transit", &(&1.type == "transit" && &1.path))

  defp said({step, outcome, why} = result, say) do
    say.("openbao setup: #{step}: #{outcome}" <> if(why, do: " (#{why})", else: ""))
    result
  end

  # -- 1. engines ----------------------------------------------------------------

  defp engines(plan, bao) do
    for engine <- plan.engines do
      step = "engine #{engine.path} (#{engine.type})"

      case OpenBao.engine(engine.path, bao) do
        {:ok, _mount} ->
          {step, :unchanged, nil}

        {:error, :not_found} ->
          outcome(step, OpenBao.enable_engine(engine.path, engine.type, engine.options, bao))

        error ->
          outcome(step, error)
      end
    end
  end

  # -- 2. the plane's own transit keys --------------------------------------------

  defp keys(plan, bao) do
    for key <- plan.keys do
      step = "key #{bao[:transit_mount]}/keys/#{key.name}"

      case OpenBao.transit_key(key.name, bao) do
        {:ok, _key} ->
          {step, :unchanged, nil}

        {:error, :not_found} ->
          fields = %{"type" => key.type, "exportable" => false, "allow_plaintext_backup" => false}
          outcome(step, OpenBao.create_transit_key(key.name, fields, bao))

        error ->
          outcome(step, error)
      end
    end
  end

  # -- 3. policies ----------------------------------------------------------------

  defp policies(plan, bao), do: Enum.map(plan.policies, &policy(&1, bao))

  defp policy(%{name: name, text: text}, bao) do
    step = "policy #{name}"

    with {:ok, text} <- text(text, bao),
         {:ok, have} <- current_policy(name, bao) do
      if have == text,
        do: {step, :unchanged, nil},
        else: outcome(step, OpenBao.put_policy(name, text, bao))
    else
      error -> outcome(step, error)
    end
  end

  defp text(text, _bao) when is_binary(text), do: {:ok, text}

  # A templated policy names an auth mount by its accessor, which only that mount knows.
  defp text({auth_path, render}, bao) do
    case OpenBao.auth_mount(auth_path, bao) do
      {:ok, %{"accessor" => accessor}} when is_binary(accessor) -> {:ok, render.(accessor)}
      {:ok, _mount} -> {:error, {:no_accessor, auth_path}}
      {:error, :not_found} -> {:error, {:no_auth, auth_path}}
      error -> error
    end
  end

  defp current_policy(name, bao) do
    case OpenBao.policy(name, bao) do
      {:error, :not_found} -> {:ok, nil}
      answer -> answer
    end
  end

  # -- 4. roles -------------------------------------------------------------------

  defp roles(plan, bao), do: Enum.map(plan.roles, &role(&1, bao))

  defp role(role, bao) do
    step = "role auth/#{role.auth_path}/role/#{role.name}"

    with {:ok, _mount} <- auth(role.auth_path, bao),
         {:ok, have} <- current_role(role, bao) do
      carried = (have && (have["token_policies"] || have["policies"])) || []

      # The policies are compared as a set the role must hold, the other fields as equal.
      if have && role.policies -- carried == [] &&
           same_fields?(have, Map.delete(role.fields, "token_policies")) do
        {step, :unchanged, nil}
      else
        # The release's policies first, then whatever else the role carried: an operator's
        # own policy is never taken off a role by setup.
        policies = role.policies ++ (carried -- role.policies)
        fields = Map.put(role.fields, "token_policies", policies)
        outcome(step, OpenBao.put_auth_role(role.auth_path, role.name, fields, bao))
      end
    else
      error -> outcome(step, error)
    end
  end

  defp auth(auth_path, bao) do
    case OpenBao.auth_mount(auth_path, bao) do
      {:error, :not_found} -> {:error, {:no_auth, auth_path}}
      answer -> answer
    end
  end

  defp current_role(role, bao) do
    case OpenBao.auth_role(role.auth_path, role.name, bao) do
      {:error, :not_found} -> {:ok, nil}
      answer -> answer
    end
  end

  # Every field the release writes, as the role reads it back: one OpenBao does not keep
  # is one the role does not have, and the release names none it does not keep.
  defp same_fields?(have, fields) do
    Enum.all?(fields, fn {key, value} ->
      Map.has_key?(have, key) and normal(have[key]) == normal(value)
    end)
  end

  # OpenBao reads a list back as a list and a duration back as seconds.
  defp normal(list) when is_list(list), do: list |> Enum.map(&to_string/1) |> Enum.sort()

  defp normal(text) when is_binary(text) do
    case Regex.run(~r/^(\d+)([smh])$/, text) do
      [_, n, unit] -> String.to_integer(n) * %{"s" => 1, "m" => 60, "h" => 3600}[unit]
      nil -> text
    end
  end

  defp normal(value), do: value

  # -- 5. people's keys -------------------------------------------------------------

  defp people_steps(%{people: nil}, _bao), do: []

  defp people_steps(%{people: people}, bao) do
    auth = jwt_auth(people.auth_path, bao)
    invite_policy = policy(people.invite_policy, bao)
    config = jwt_config(people, bao)
    invite_role = role(people.invite_role, bao)

    # The roles that lend and take back one slot at a time. Nothing waits on them.
    slots = Enum.flat_map(people.slots, &[policy(&1.policy, bao), role(&1.role, bao)])

    [auth, invite_policy, config, invite_role] ++
      slots ++ [person_policy(people, bao, [invite_policy, invite_role]), role(people.role, bao)]
  end

  # The person policy no longer lets anyone create under another's area, so it is not
  # written until the credential that does so for an invitation is there.
  defp person_policy(people, bao, invite_steps) do
    if Enum.any?(invite_steps, &match?({_, :failed, _}, &1)) do
      {"policy #{people.policy.name}", :failed,
       "left as it was: without the troupe-invite policy and role, nobody could be invited into a private session"}
    else
      policy(people.policy, bao)
    end
  end

  defp jwt_auth(auth_path, bao) do
    step = "auth #{auth_path} (jwt)"

    case OpenBao.auth_mount(auth_path, bao) do
      {:ok, _mount} -> {step, :unchanged, nil}
      {:error, :not_found} -> outcome(step, OpenBao.enable_auth(auth_path, "jwt", bao))
      error -> outcome(step, error)
    end
  end

  # The mount checks a person's assertion against every version of the session-token key,
  # since one minted moments before a rotation is signed by the one before, and binds its
  # issuer to the plane's. A mount written before it bound the issuer is written again.
  defp jwt_config(people, bao) do
    step = "config auth/#{people.auth_path}/config"

    with {:ok, %{"keys" => versions}} <- OpenBao.transit_key(people.session_key, bao),
         pems = public_halves(versions),
         wanted = Policy.person_auth_config(pems, people.issuer),
         {:ok, have} <- current_config(people.auth_path, bao) do
      if have && same_config?(have, wanted),
        do: {step, :unchanged, nil},
        else: outcome(step, OpenBao.put_auth_config(people.auth_path, wanted, bao))
    else
      {:ok, _key} -> outcome(step, {:error, {:no_public_key, people.session_key}})
      error -> outcome(step, error)
    end
  end

  defp public_halves(versions) do
    versions
    |> Enum.sort_by(fn {version, _} -> String.to_integer(version) end)
    |> Enum.flat_map(fn
      {_version, %{"public_key" => pem}} when is_binary(pem) and pem != "" -> [pem]
      _none -> []
    end)
  end

  defp current_config(auth_path, bao) do
    case OpenBao.auth_config(auth_path, bao) do
      {:error, :not_found} -> {:ok, nil}
      answer -> answer
    end
  end

  defp same_config?(have, wanted) do
    trimmed = fn pems -> pems |> List.wrap() |> Enum.map(&String.trim/1) |> Enum.sort() end

    trimmed.(have["jwt_validation_pubkeys"]) == trimmed.(wanted["jwt_validation_pubkeys"]) and
      have["bound_issuer"] == wanted["bound_issuer"] and
      have["default_role"] == wanted["default_role"]
  end

  # -- what a step says ------------------------------------------------------------

  defp outcome(step, :ok), do: {step, :wrote, nil}
  defp outcome(step, {:error, reason}), do: {step, :failed, why(reason)}

  defp why(:forbidden),
    do: "the setup token may not; its policy is the one docs/admin/openbao.md shows"

  defp why({:no_auth, path}),
    do:
      "there is no auth method at auth/#{path}; Kubernetes auth with a reviewer is the OpenBao administrator's to enable"

  defp why({:no_accessor, path}), do: "auth/#{path} answered without an accessor"
  defp why({:no_public_key, key}), do: "the transit key #{key} has no public half to check with"

  defp why({:unexpected_status, status, errors}),
    do:
      "OpenBao answered #{status}" <>
        if(errors == [], do: "", else: ": #{Enum.join(errors, "; ")}")

  defp why(reason), do: "OpenBao did not answer: #{inspect(reason)}"
end
