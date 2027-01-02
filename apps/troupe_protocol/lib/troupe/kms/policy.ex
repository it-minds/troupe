defmodule Troupe.KMS.Policy do
  @moduledoc """
  Who may do what with session keys, written down once.

  Three credentials touch the key store and none of them can do what another can:

  * **a worker pod** may create and read keys, but only under the teams its profile is
    granted. A `ux` pod asking for a key of a team granted only to `dev` is refused by
    OpenBao, not by Troupe. No pod rule mentions `people/` at all.
  * **a person's daemon** may create and read keys under its own name, and no other's.
    The policy is templated on the name the plane vouched for, which is the person's name
    at the key manager, so there is one policy for everybody and no rule anybody has to
    write per person.
  * **the plane** may destroy key *metadata* — which is what erasure needs — and may not
    read a key at all. That is the Forbidden list's "no plane credential that can read
    session keys", and it is the reason a compromised plane cannot decrypt anything.
  * **the owner of a private session**, for one invitee and one session, may create in
    that invitee's area and do nothing else there (`invite/2`), on the plane's word for it.
  * **the operator** touches keys not at all. It writes the roles; it is not in the
    path of a session.

  A pod also signs, with the transit key of its profile's identity at an MCP server
  (`mcp_identity/2`), and with no other.

  Rendered here rather than written into a chart by hand so that the policy the tests
  prove and the policy a cluster installs are the same string.
  """

  @doc """
  The policy for a profile's pods: create and read, under its granted teams only.

  `create` and `update` on the data path, because a session key is written once and a
  retry must be able to write it again; `read` on both paths, because KV v2 needs the
  metadata path to answer whether a key exists. No `delete` anywhere: a pod must not be
  able to make a session unreadable, even its own.
  """
  @spec worker(String.t(), [String.t()]) :: String.t()
  def worker(mount \\ "secret", teams) do
    teams
    |> Enum.sort()
    |> Enum.map_join("\n", fn team ->
      """
      path "#{mount}/data/troupe/teams/#{team}/sessions/*" {
        capabilities = ["create", "read", "update"]
      }

      path "#{mount}/metadata/troupe/teams/#{team}/sessions/*" {
        capabilities = ["read", "list"]
      }
      """
    end)
  end

  @doc """
  The policy for a person's daemon: create and read, under their own name only.

  Templated rather than per-person: `identity.entity.aliases.<accessor>.name` is the
  `sub` OpenBao itself put on the entity when it verified the plane's assertion, and the
  plane writes the person's name at the key manager there, so a daemon
  cannot name somebody else's subtree by asking. That name is their subject unless they
  have been moved to another claim since they were first known, and is what keeps a
  moved person's subtree theirs. One policy, attached to one JWT role, and adding a
  person is the identity provider's business rather than an operator's.

  The whole subtree under the person, not one prefix of it. There are two tenants there
  already — `sessions/` for a private session's data key, `mcp/` for a credential they
  connected — and a policy written per prefix is a policy somebody has to remember to
  widen. Everything under a person belongs to that person; that is the whole statement,
  and it is the one worth writing down.

  Read and write, no `delete`, exactly as a pod has: a person must not be able to make
  their own session unreadable outside erasure, for the same reason a pod must not.

  A person's credential reaches their own subtree and nothing else. A copy of a key for a
  person invited into a private session (`Troupe.KMS.invited_slot/3`) is put in their
  `invited/` area with the credential `invite/2` gives, not with this one.
  """
  @spec person(String.t(), String.t()) :: String.t()
  def person(mount \\ "secret", accessor) do
    person_for(mount, "{{identity.entity.aliases.#{accessor}.name}}")
  end

  @doc """
  The same policy with a name already in it, rather than a template.

  This is what OpenBao evaluates `person/2` to once it has verified a token and resolved
  the entity — the template decides *which* name lands here and changes nothing about
  the capabilities. Exposed because a test that wants to prove what a person's credential
  may and may not reach can then issue a token with this policy directly, instead of
  standing up a JWT auth mount and an identity provider to arrive at the same string.
  """
  @spec person_for(String.t(), String.t()) :: String.t()
  def person_for(mount, name) do
    """
    path "#{mount}/data/troupe/people/#{name}/*" {
      capabilities = ["create", "read", "update"]
    }

    path "#{mount}/metadata/troupe/people/#{name}/*" {
      capabilities = ["read", "list"]
    }
    """
  end

  @doc """
  The policy for putting a private session's key in an invitee's slot: `create` under one
  invitee's `invited/<session>/`, and nothing else.

  Templated on what the plane vouched for, the invitee's name at the key manager and the
  session, which the role `invite_role/0` copies from the assertion to the login's
  metadata. `accessor` is the JWT auth mount's. No `read` and no `update`: whoever puts
  the copy there cannot read it back or put another over it.
  """
  @spec invite(String.t(), String.t()) :: String.t()
  def invite(mount \\ "secret", accessor) do
    metadata = "identity.entity.aliases.#{accessor}.metadata"
    invite_for(mount, "{{#{metadata}.invitee}}", "{{#{metadata}.session}}")
  end

  @doc """
  The same policy with an invitee and a session already in it, as OpenBao evaluates
  `invite/2`; a test issues a token with this one, as `person_for/2` is used.
  """
  @spec invite_for(String.t(), String.t(), String.t()) :: String.t()
  def invite_for(mount, invitee, session) do
    render([{"#{mount}/data/troupe/people/#{invitee}/invited/#{session}/*", ["create"]}])
  end

  @doc "The name `invite/2` is installed under, and the JWT role that carries it."
  @spec invite_policy_name() :: String.t()
  def invite_policy_name, do: "troupe-invite"

  @doc "The audience of the assertion the plane signs for an invitation, and of its role."
  @spec invite_audience() :: String.t()
  def invite_audience, do: "troupe-kms-invite"

  @doc """
  The JWT auth role the plane's assertion for an invitation is exchanged through, for a
  token that lasts as long as it takes to put the keys there.

  Its own audience, so neither kind of assertion is good at the other's role. The `sub` is
  one per invitee and session: the two claims the policy is templated on are kept on the
  alias and not on the token, so invitations sharing an alias would take each other's scope.
  """
  @spec invite_role() :: map()
  def invite_role do
    %{
      "role_type" => "jwt",
      "user_claim" => "sub",
      "bound_audiences" => [invite_audience()],
      "claim_mappings" => %{"invitee" => "invitee", "session" => "session"},
      "token_policies" => [invite_policy_name()],
      "token_ttl" => "5m",
      "token_max_ttl" => "5m",
      "token_type" => "service"
    }
  end

  @doc """
  The policy the plane takes one connected value back with: `delete` on that one slot's
  metadata, which removes every version, and nothing that reads.

  Templated as `lease/2` is, on the name and slot the plane vouched for.
  """
  @spec connect(String.t(), String.t()) :: String.t()
  def connect(mount \\ "secret", accessor) do
    metadata = "identity.entity.aliases.#{accessor}.metadata"
    connect_for(mount, "{{#{metadata}.name}}", "{{#{metadata}.slot}}")
  end

  @doc "The same policy with a name and a slot already in it, as OpenBao evaluates `connect/2`."
  @spec connect_for(String.t(), String.t(), String.t()) :: String.t()
  def connect_for(mount, name, slot),
    do: render([{"#{mount}/metadata/troupe/people/#{name}/mcp/#{slot}", ["delete"]}])

  @doc "The name `connect/2` is installed under, and the JWT role that carries it."
  @spec connect_policy_name() :: String.t()
  def connect_policy_name, do: "troupe-connect"

  @doc "The audience of the assertion the plane signs to take a slot back, and of its role."
  @spec connect_audience() :: String.t()
  def connect_audience, do: "troupe-kms-connect"

  @doc "The JWT auth role `connect/2` is carried by, as `lease_role/0` is."
  @spec connect_role() :: map()
  def connect_role, do: slot_role(connect_audience(), connect_policy_name())

  @doc """
  The policy for lending one slot to a run: `read` on that one data path and nothing else.

  Templated on the name and the slot the plane vouched for, which the role `lease_role/0`
  copies from the assertion to the login's metadata, so a run can be lent a credential and
  never the rest of what is its person's. `accessor` is the JWT auth mount's.
  """
  @spec lease(String.t(), String.t()) :: String.t()
  def lease(mount \\ "secret", accessor) do
    metadata = "identity.entity.aliases.#{accessor}.metadata"
    lease_for(mount, "{{#{metadata}.name}}", "{{#{metadata}.slot}}")
  end

  @doc "The same policy with a name and a slot already in it, as OpenBao evaluates `lease/2`."
  @spec lease_for(String.t(), String.t(), String.t()) :: String.t()
  def lease_for(mount, name, slot),
    do: render([{"#{mount}/data/troupe/people/#{name}/mcp/#{slot}", ["read"]}])

  @doc "The name `lease/2` is installed under, and the JWT role that carries it."
  @spec lease_policy_name() :: String.t()
  def lease_policy_name, do: "troupe-lease"

  @doc "The audience of the assertion the plane signs to lend a slot, and of its role."
  @spec lease_audience() :: String.t()
  def lease_audience, do: "troupe-kms-lease"

  @doc """
  The JWT auth role the plane's assertion to lend a slot is exchanged through, for a token
  that lasts a minute and is not renewed.

  The `sub` is one per name and slot: the two claims the policy is templated on are kept
  on the alias, so two leases sharing an alias would take each other's scope.
  """
  @spec lease_role() :: map()
  def lease_role, do: slot_role(lease_audience(), lease_policy_name())

  defp slot_role(audience, policy) do
    %{
      "role_type" => "jwt",
      "user_claim" => "sub",
      "bound_audiences" => [audience],
      "claim_mappings" => %{"name" => "name", "slot" => "slot"},
      "token_policies" => [policy],
      "token_ttl" => "1m",
      "token_max_ttl" => "1m",
      "token_type" => "service"
    }
  end

  @doc """
  The lines an OpenBao administrator runs for people's policies and roles where the setup
  Job does not: the lease and invite ones first, which can go in at any time, and the
  person policy last. The mount is `jwt` unless `:people_auth_path` says otherwise;
  `:kv_mount`.
  """
  @spec people_lines(keyword()) :: String.t()
  def people_lines(opts \\ []) do
    kv = Keyword.get(opts, :kv_mount, "secret")
    jwt = Keyword.get(opts, :people_auth_path, "jwt")

    """
    ACCESSOR=$(bao read -field=accessor sys/auth/#{jwt})
    bao policy write #{invite_policy_name()} - <<POLICY
    #{String.trim_trailing(invite(kv, "${ACCESSOR}"))}
    POLICY
    bao write auth/#{jwt}/role/#{invite_policy_name()} - <<'ROLE'
    #{Jason.encode!(invite_role(), pretty: true)}
    ROLE
    bao policy write #{lease_policy_name()} - <<POLICY
    #{String.trim_trailing(lease(kv, "${ACCESSOR}"))}
    POLICY
    bao write auth/#{jwt}/role/#{lease_policy_name()} - <<'ROLE'
    #{Jason.encode!(lease_role(), pretty: true)}
    ROLE
    bao policy write #{connect_policy_name()} - <<POLICY
    #{String.trim_trailing(connect(kv, "${ACCESSOR}"))}
    POLICY
    bao write auth/#{jwt}/role/#{connect_policy_name()} - <<'ROLE'
    #{Jason.encode!(connect_role(), pretty: true)}
    ROLE
    # last, once the plane is upgraded and people's apps are updated
    bao policy write #{person_policy_name()} - <<POLICY
    #{String.trim_trailing(person(kv, "${ACCESSOR}"))}
    POLICY
    """
  end

  @doc """
  The policy for the plane: destroy metadata, read nothing.

  `delete` on the metadata path removes every version of a key, which is what makes an
  erasure final. There is deliberately no rule for the data path at all — not a deny,
  but an absence, because OpenBao denies by default and a deny rule invites somebody to
  "fix" it later by narrowing it.

  Both subtrees, because erasure is erasure: a person asking for their private session to
  be destroyed gets the same finality a team's session gets, and a plane that could erase
  one and not the other would have two answers to one promise.

  One widening, and the smallest that answers the question. A person's connections carry
  `list` and `read` on **metadata only**, which in KV v2 is versions and timestamps and
  never a value — so a panel can say "Ada has connected Jira" and can say nothing more.
  No `delete`: removing a credential is the person's, and an admin who could do it is an
  admin who has a reason to want to.
  """
  @spec plane(String.t()) :: String.t()
  def plane(mount \\ "secret"), do: render(plane_rules(mount))

  defp plane_rules(mount) do
    [
      {"#{mount}/metadata/troupe/teams/+/sessions/*", ["delete", "list", "read"]},
      {"#{mount}/metadata/troupe/people/+/sessions/*", ["delete", "list", "read"]},
      {"#{mount}/metadata/troupe/people/+/mcp/*", ["list", "read"]}
    ]
  end

  @doc """
  The policy for signing session tokens: sign, and read the public key.

  Signing only. The key is created without `exportable`, so even this credential cannot
  take a copy of it — which is what makes a compromised plane able to mint tokens while
  it is compromised and forge nothing afterwards.
  """
  @spec signing(String.t(), String.t()) :: String.t()
  def signing(mount \\ "transit", key \\ "troupe-session-tokens"),
    do: render(signing_rules(mount, key))

  defp signing_rules(mount, key) do
    [
      {"#{mount}/sign/#{key}", ["create", "update"]},
      {"#{mount}/keys/#{key}", ["read"]}
    ]
  end

  @doc """
  The policy for the plane's own signing key (#657), which signs what it tells people's
  machines: create it on first use, read its public half, rotate it and sign with it.

  `create` and `update` on the key's path are the create; transit makes a key there with
  the type the plane sends, `ed25519`, not exportable. There is no `export`, `backup` or
  `config` path, so not even the plane can take a copy of it or make it exportable later.
  """
  @spec plane_signing(String.t(), String.t()) :: String.t()
  def plane_signing(mount \\ "transit", key \\ "troupe-plane-signing"),
    do: render(plane_signing_rules(mount, key))

  defp plane_signing_rules(mount, key) do
    [
      {"#{mount}/keys/#{key}", ["create", "read", "update"]},
      {"#{mount}/keys/#{key}/rotate", ["update"]},
      {"#{mount}/sign/#{key}", ["create", "update"]}
    ]
  end

  @doc """
  The policy for the plane's Web Push key (#1315): make it, read its public half and sign
  with it; nothing that exports or rotates it.

  `create` and `update` on the key's path are the create, as the signing key's are; transit
  makes it `ecdsa-p256`, not exportable. A browser subscribes with its public half, so a
  rotation would cut every subscription off, and the plane is not given one.
  """
  @spec web_push(String.t(), String.t()) :: String.t()
  def web_push(mount \\ "transit", key \\ "troupe-plane-web-push"),
    do: render(web_push_rules(mount, key))

  defp web_push_rules(mount, key) do
    [
      {"#{mount}/keys/#{key}", ["create", "read", "update"]},
      {"#{mount}/sign/#{key}", ["create", "update"]}
    ]
  end

  @doc """
  The policy for the plane's GitHub App key: import it, add a version, sign with it, and
  read its public half; nothing that exports it.

  The plane is handed the App's private key once and imports it, wrapped for transit's
  bring-your-own-key import, so it reads the wrapping key and writes `import` and
  `import_version` on this key alone. The key is created without `exportable`, and this
  policy has no `export` path either, so not even the plane can take the key back out.

  The App's webhook secret is the same, as an HMAC key (`webhook_key`): imported, given a
  version, and asked for the HMAC of each delivery's body, which the plane compares with
  the signature GitHub sent; never exported.

  Both are deleted when the App is removed (`admin.github.delete`), which transit allows
  once a key's `config` says so: `update` on each `config` and `delete` on each key.
  """
  @spec github_app(String.t(), String.t(), String.t()) :: String.t()
  def github_app(
        mount \\ "transit",
        key \\ "troupe-github-app",
        webhook_key \\ "troupe-github-webhook"
      ),
      do: render(github_app_rules(mount, key, webhook_key))

  defp github_app_rules(mount, key, webhook_key) do
    [
      {"#{mount}/wrapping_key", ["read"]},
      {"#{mount}/keys/#{key}", ["read", "delete"]},
      {"#{mount}/keys/#{key}/config", ["update"]},
      {"#{mount}/keys/#{key}/import", ["create", "update"]},
      {"#{mount}/keys/#{key}/import_version", ["create", "update"]},
      {"#{mount}/sign/#{key}", ["create", "update"]},
      {"#{mount}/keys/#{webhook_key}", ["read", "delete"]},
      {"#{mount}/keys/#{webhook_key}/config", ["update"]},
      {"#{mount}/keys/#{webhook_key}/import", ["create", "update"]},
      {"#{mount}/keys/#{webhook_key}/import_version", ["create", "update"]},
      {"#{mount}/hmac/#{webhook_key}/sha2-256", ["create", "update"]}
    ]
  end

  @doc """
  The policy for the HMAC keys the plane keeps in transit for webhooks: the secret a webhook
  trigger checks a sender's signature with, one per trigger, `troupe-trigger-<id>`, and the
  key a webhook notification channel signs its posts with, one per channel,
  `troupe-channel-<id>`. Each imported as the App's webhook secret is, asked for HMACs, and
  deleted with what it belongs to; never exported. One grant for both, widened to the
  channels' prefix rather than a second grant, since they are the same capability on keys of
  the same kind.
  """
  @spec trigger_signatures(String.t()) :: String.t()
  def trigger_signatures(mount \\ "transit"), do: render(trigger_signature_rules(mount))

  defp trigger_signature_rules(mount) do
    [
      {"#{mount}/wrapping_key", ["read"]},
      {"#{mount}/keys/troupe-trigger-*", ["create", "read", "update", "delete"]},
      {"#{mount}/hmac/troupe-trigger-*", ["create", "update"]},
      {"#{mount}/keys/troupe-channel-*", ["create", "read", "update", "delete"]},
      {"#{mount}/hmac/troupe-channel-*", ["create", "update"]}
    ]
  end

  @doc """
  The policy for a profile's own identity at its MCP servers (Decision 747): sign with a
  transit key named after the pod's own namespace, `<namespace>.<anything>`, and nothing
  else.

  Templated on the namespace Kubernetes auth vouched for, as `person/2` is on the name:
  one policy, on the one role every pod logs in with, and a pod in `troupe-w-ux` cannot
  sign with `troupe-w-dev.jira` however it asks, because the name its policy evaluates to
  is its own. `accessor` is the Kubernetes auth mount's.

  Sign only. No `read` on the key, which a pod has no use for, and no reach to the plane's
  session-token key, whose name has no dot in it: a pod that could sign session tokens
  could open any session on any pod.
  """
  @spec mcp_identity(String.t(), String.t()) :: String.t()
  def mcp_identity(mount \\ "transit", accessor) do
    mcp_identity_for(
      mount,
      "{{identity.entity.aliases.#{accessor}.metadata.service_account_namespace}}"
    )
  end

  @doc """
  The same policy with a namespace already in it, as OpenBao evaluates `mcp_identity/2`
  for a pod of that namespace; a test issues a token with this one, as `person_for/2`
  is used.
  """
  @spec mcp_identity_for(String.t(), String.t()) :: String.t()
  def mcp_identity_for(mount, namespace) do
    """
    path "#{mount}/sign/#{namespace}.*" {
      capabilities = ["update"]
    }
    """
  end

  @doc "The name `mcp_identity/2` is installed under, on every worker role that signs."
  @spec mcp_identity_policy_name() :: String.t()
  def mcp_identity_policy_name, do: "troupe-worker-mcp-identity"

  @doc "The name a profile's policy is installed under."
  @spec worker_policy_name(String.t()) :: String.t()
  def worker_policy_name(profile), do: "troupe-worker-#{profile}"

  @doc """
  The Kubernetes-auth role a profile's pods log in under, where an installation makes one
  per profile (Decision 753): named as its policy is, and carrying it. Otherwise every pod
  logs in as `troupe-worker`.
  """
  @spec worker_role_name(String.t()) :: String.t()
  def worker_role_name(profile), do: worker_policy_name(profile)

  @doc "The name the plane's policy is installed under."
  @spec plane_policy_name() :: String.t()
  def plane_policy_name, do: "troupe-plane"

  # -- what the plane's own credential must be granted ---------------------------------

  @typedoc """
  One thing the plane does with its OpenBao credential: what it is for, what fails
  without it, the policy it is installed as, and that policy's rules. `required: false`
  is one only some deployments need, the GitHub App's.
  """
  @type grant :: %{
          optional(:only) => String.t(),
          id: String.t(),
          policy: String.t(),
          required: boolean(),
          for: String.t(),
          without: String.t(),
          rules: [{String.t(), [String.t()]}]
        }

  @doc """
  Everything the plane's own credential must be allowed, one grant per thing it does.

  The one list of them. The plane checks each against its own token, look-only, when it
  starts and on the console's Overview, and prints the policy of one it lacks with the
  lines that grant it; `mix troupe.openbao.policy` writes `docs/admin/openbao.md` from the
  same entries. The plane cannot grant itself any of them: writing a policy takes an
  OpenBao administrator, which the plane never is.

  The mounts and key names are the deployment's: `:kv_mount`, `:transit_mount`,
  `:session_key`, `:signing_key`, `:github_key`, `:github_webhook_key` and `:web_push_key`,
  each with the default the plane has.
  """
  @spec plane_grants(keyword()) :: [grant()]
  def plane_grants(opts \\ []) do
    kv = Keyword.get(opts, :kv_mount, "secret")
    transit = Keyword.get(opts, :transit_mount, "transit")

    [
      %{
        id: "session-tokens",
        policy: "troupe-plane-session-tokens",
        required: true,
        for: "sign session tokens, and read the key's public half that workers check them with",
        without: "no session opens, and no pod or person's daemon can check a token",
        rules: signing_rules(transit, Keyword.get(opts, :session_key, "troupe-session-tokens"))
      },
      %{
        id: "plane-signing",
        policy: "troupe-plane-signing",
        required: true,
        for:
          "make, rotate and sign with the plane's own key, which signs what it tells people's machines",
        without:
          "the client versions and defaults go out unsigned, and every client that pinned this plane's key refuses them",
        rules:
          plane_signing_rules(transit, Keyword.get(opts, :signing_key, "troupe-plane-signing"))
      },
      %{
        id: "erasure",
        policy: plane_policy_name(),
        required: true,
        for:
          "destroy an erased session's key, a team's or a person's, and see which credentials a person has connected",
        without:
          "erasing a session cannot destroy its key, and the console cannot say who has connected what",
        rules: plane_rules(kv)
      },
      %{
        id: "invites",
        policy: "troupe-plane-invites",
        required: false,
        only: "only for inviting people into private sessions",
        for:
          "destroy the copy of a private session's key its owner's daemon put in an invitee's own slot, when the invitation is taken back or the session erased",
        without:
          "an erasure of a private session somebody was invited into stays pending, and taking an invitation back leaves the copy it gave in the invitee's slot",
        rules: invites_rules(kv)
      },
      %{
        id: "github-app",
        policy: "troupe-plane-github",
        required: false,
        only: "only with a GitHub App",
        for: "import, sign with and delete the GitHub App's key and webhook secret",
        without: "a GitHub App cannot be set up, and one set up before stops signing",
        rules:
          github_app_rules(
            transit,
            Keyword.get(opts, :github_key, "troupe-github-app"),
            Keyword.get(opts, :github_webhook_key, "troupe-github-webhook")
          )
      },
      %{
        id: "trigger-signatures",
        policy: "troupe-plane-trigger-signatures",
        required: false,
        only:
          "only for webhook triggers that check a sender's signature, and webhook notification channels",
        for:
          "import, compute with and delete the secrets webhook triggers check a sender's signature with and the keys webhook notification channels sign their posts with",
        without:
          "a webhook trigger cannot be given a sender's signature, and one given one before is fired only by its key; no webhook notification channel can be made, and one made before posts nothing",
        rules: trigger_signature_rules(transit)
      },
      %{
        id: "web-push",
        policy: "troupe-plane-web-push",
        required: false,
        only: "only where Web Push is on",
        for:
          "make and sign with the plane's Web Push key, which a person's browser checks a push message came from this plane with",
        without: "no browser can subscribe to Web Push, and none is sent a message",
        rules: web_push_rules(transit, Keyword.get(opts, :web_push_key, "troupe-plane-web-push"))
      }
    ]
  end

  @doc """
  The policy for invitations into a private session: destroy the copies of its key in
  invitees' slots, on the metadata path, and nothing on the data path. The plane holds the
  path of each copy, and can end one and read none, as it can a session's own key.
  """
  @spec invites(String.t()) :: String.t()
  def invites(mount \\ "secret"), do: render(invites_rules(mount))

  defp invites_rules(mount), do: [{"#{mount}/metadata/troupe/people/+/invited/*", ["delete"]}]

  @doc "A grant's rules as the policy text `bao policy write` takes."
  @spec grant_policy(grant()) :: String.t()
  def grant_policy(%{rules: rules}), do: render(rules)

  @doc """
  A path a look-only check can ask about for each rule: the rule's own, with every `+`
  and a trailing `*` filled in, since OpenBao answers what a token may do at a path and
  not at a pattern.
  """
  @spec probe_path(String.t()) :: String.t()
  def probe_path(pattern) do
    pattern
    |> String.split("/")
    |> Enum.map_join("/", fn
      "+" -> "troupe-check"
      "*" -> "troupe-check"
      segment -> String.replace(segment, ~r/\*$/, "troupe-check")
    end)
  end

  @doc """
  The lines an OpenBao administrator runs to give the plane a grant: write its policy,
  then add it to what the plane's login carries. `policies` is what the plane's token
  carries now, so the role keeps them. With `role: nil` the plane uses a static token
  (`bao.tokenSecretName`), and the line says to make it a new one.
  """
  @spec grant_lines(grant(), keyword()) :: String.t()
  def grant_lines(grant, opts \\ []) do
    policies =
      opts
      |> Keyword.get(:policies, [])
      |> Enum.reject(&(&1 in ["default", "root"]))
      |> Kernel.++([grant.policy])
      |> Enum.uniq()
      |> Enum.join(",")

    attach =
      case Keyword.get(opts, :role) do
        nil ->
          "bao token create -policy=#{String.replace(policies, ",", " -policy=")}   # the plane's new static token"

        role ->
          "bao write auth/#{Keyword.get(opts, :auth_path, "kubernetes")}/role/#{role} token_policies=#{policies}"
      end

    """
    bao policy write #{grant.policy} - <<'POLICY'
    #{String.trim_trailing(grant_policy(grant))}
    POLICY
    #{attach}
    """
  end

  @doc """
  The line that makes the plane's Kubernetes-auth role, carrying the policies of every
  required grant (or `:policies`): the plane's ServiceAccount in its namespace, for the
  audience its projected token carries. Options `:auth_path`, `:role`, `:namespace`,
  `:audience`, and the names `plane_grants/1` takes.
  """
  @spec plane_role_line(keyword()) :: String.t()
  def plane_role_line(opts \\ []) do
    policies =
      Keyword.get_lazy(opts, :policies, fn ->
        for grant <- plane_grants(opts), grant.required, do: grant.policy
      end)

    "bao write auth/#{Keyword.get(opts, :auth_path, "kubernetes")}/role/" <>
      "#{Keyword.get(opts, :role, "troupe-plane")} bound_service_account_names=troupe-plane " <>
      "bound_service_account_namespaces=#{Keyword.get(opts, :namespace, "troupe-system")} " <>
      "audience=#{Keyword.get(opts, :audience, "troupe-kms")} " <>
      "token_policies=#{Enum.join(policies, ",")} ttl=1h"
  end

  @doc """
  The fields of the plane's Kubernetes-auth role, as `plane_role_line/1` writes them, for a
  caller that writes the role itself: the plane's ServiceAccount in its namespace, for the
  audience its projected token carries, for an hour. The policies are the caller's.
  """
  @spec plane_role(keyword()) :: map()
  def plane_role(opts \\ []) do
    %{
      "bound_service_account_names" => ["troupe-plane"],
      "bound_service_account_namespaces" => [Keyword.get(opts, :namespace, "troupe-system")],
      "audience" => Keyword.get(opts, :audience, "troupe-kms"),
      "token_ttl" => 3600
    }
  end

  @doc """
  The fields of a profile's own Kubernetes-auth role (`worker_role_name/1`): the
  `troupe-worker` ServiceAccount in that profile's namespace alone, so a pod cannot log in
  as another profile. `:namespace_prefix` is the policy's, `troupe-w-` by default.
  """
  @spec worker_role(String.t(), keyword()) :: map()
  def worker_role(profile, opts \\ []) do
    %{
      "bound_service_account_names" => ["troupe-worker"],
      "bound_service_account_namespaces" => [
        Keyword.get(opts, :namespace_prefix, "troupe-w-") <> profile
      ],
      "audience" => Keyword.get(opts, :audience, "troupe-kms"),
      "token_ttl" => 3600
    }
  end

  @doc "The name the setup token's own policy is written under: not `troupe-*`, so the token cannot rewrite it."
  @spec setup_policy_name() :: String.t()
  def setup_policy_name, do: "setup-troupe"

  @doc """
  The lines an OpenBao administrator runs once to give the chart's setup Job its token:
  the policy that lets it do what `Troupe.KMS.Setup` does, and the token.

  What it may do is what setup does and no more: read and enable the two engines, read
  the auth mounts' accessors, enable the `jwt` auth method (`sudo`, which OpenBao asks of
  every auth enable), create and read the plane's own transit keys, and write `troupe-*`
  policies and roles. No `delete` anywhere, no key it could sign or read a secret with,
  nothing under the KV mount. Its own policy is named outside `troupe-*`, so it cannot
  widen itself. Options: the mounts and key names `plane_grants/1` takes, `:auth_path`,
  `:people_auth_path`.
  """
  @spec setup_token(keyword()) :: String.t()
  def setup_token(opts \\ []) do
    kv = Keyword.get(opts, :kv_mount, "secret")
    transit = Keyword.get(opts, :transit_mount, "transit")
    auth = Keyword.get(opts, :auth_path, "kubernetes")
    jwt = Keyword.get(opts, :people_auth_path, "jwt")

    keys =
      for key <- [
            Keyword.get(opts, :session_key, "troupe-session-tokens"),
            Keyword.get(opts, :signing_key, "troupe-plane-signing"),
            Keyword.get(opts, :web_push_key, "troupe-plane-web-push")
          ],
          do: {"#{transit}/keys/#{key}", ["create", "read", "update"]}

    rules =
      [
        {"sys/mounts/#{transit}", ["create", "read", "update"]},
        {"sys/mounts/#{kv}", ["create", "read", "update"]},
        {"sys/mounts/auth/#{auth}", ["read"]},
        {"sys/mounts/auth/#{jwt}", ["read"]},
        {"sys/auth/#{jwt}", ["create", "update", "sudo"]}
      ] ++
        keys ++
        [
          {"sys/policies/acl/troupe-*", ["create", "read", "update"]},
          {"auth/#{auth}/role/troupe-*", ["create", "read", "update"]},
          {"auth/#{jwt}/role/troupe-*", ["create", "read", "update"]},
          {"auth/#{jwt}/config", ["create", "read", "update"]}
        ]

    """
    bao policy write #{setup_policy_name()} - <<'POLICY'
    #{String.trim_trailing(render(rules))}
    POLICY
    bao token create -policy=#{setup_policy_name()} -ttl=24h -field=token > setup-token
    """
  end

  # The text of one policy: a `path` block per rule, a blank line between them.
  defp render(rules) do
    Enum.map_join(rules, "\n", fn {path, capabilities} ->
      """
      path "#{path}" {
        capabilities = [#{Enum.map_join(capabilities, ", ", &~s("#{&1}"))}]
      }
      """
    end)
  end

  @doc "The name the person policy is installed under, and the JWT role that carries it."
  @spec person_policy_name() :: String.t()
  def person_policy_name, do: "troupe-person"

  @doc """
  The JWT auth role a person's assertion is exchanged through.

  Rendered here for the same reason the policies are: what the tests prove and what a
  cluster installs should be one string rather than two that drift.

  Every field is a narrowing. `bound_audiences` says the assertion has to be one the
  plane minted for the key manager — a session token, whose audience is a pod, is refused
  here. The issuer is bound on the mount (`person_auth_config/2`), because OpenBao keeps
  `bound_issuer` there and drops it from a role. `user_claim: "sub"` is what makes the
  alias name the person, by the name the plane keeps for them at the key manager, and the
  alias name is what the policy templates on, so a caller cannot name somebody else's
  subtree by asking.
  """
  @spec person_role(String.t()) :: map()
  def person_role(audience) do
    %{
      "role_type" => "jwt",
      "user_claim" => "sub",
      "bound_audiences" => [audience],
      "token_policies" => [person_policy_name()],
      "token_ttl" => "20m",
      "token_max_ttl" => "1h",
      # No renewal and no periodic token: a session that outlives an hour exchanges a
      # fresh assertion, which is a round trip the plane is on the path of anyway.
      "token_type" => "service"
    }
  end

  @doc """
  The JWT auth mount's own configuration: which keys a signature is checked against, and
  which issuer an assertion must name.

  The transit key's public half, in PEM, every version of it — a token minted moments
  before a rotation is signed by the old one and stays good until it expires, which is
  the same reason `Tokens.jwks/1` answers with every version. `bound_issuer` is the
  plane's own address: an assertion that names another issuer is refused, even signed by
  the right key.

  Separate from the role because OpenBao keeps them apart: the mount decides what a valid
  signature is and whose it must say it is, the role decides the rest of a valid *claim
  set*, and a mount with no keys answers every login with "could not load configuration"
  rather than a refusal anybody could read. OpenBao takes `bound_issuer` on a role too,
  and keeps nothing of it there.
  """
  @spec person_auth_config([String.t()], String.t()) :: map()
  def person_auth_config(public_keys, issuer) do
    %{
      "jwt_validation_pubkeys" => public_keys,
      "bound_issuer" => issuer,
      "default_role" => person_policy_name()
    }
  end
end
