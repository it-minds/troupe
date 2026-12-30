defmodule Troupe.Operator.Resources do
  @moduledoc """
  What a `WorkerProfile` means, as Kubernetes objects.

  A pure function from a profile, a policy and the installation's settings to the list
  of manifests that profile implies. All the decisions live here — how pods are
  addressed, what egress is opened, which volumes are bound at which mode — so they can
  be tested without a cluster, and the reconciler is left with apply-and-compare.

  Every object carries the same labels and an owner reference to the profile, so a
  listing can find what belongs to a profile and deleting the profile takes the rest
  with it.
  """

  alias Troupe.KMS.Policy, as: KMSPolicy
  alias Troupe.Operator.{Names, Settings}
  alias Troupe.Policy
  alias Troupe.WorkerProfile, as: Profile
  alias Troupe.WorkerProfile.{MCPIdentity, MCPServer, Reach}

  # Where a worker keeps everything it can rebuild: sealed segments, materialised
  # bundles, restored workspaces. The mount and `TROUPE_STATE_HOME` have to name the same
  # directory, so they name the same constant.
  @state_dir "/var/lib/troupe"

  # Where the profile's `mcpIdentities` are, in a pod that has any (Decision 747). The
  # whole directory is the mount, not the file: the kubelet updates a ConfigMap volume by
  # swapping a symlink, and a `subPath` mount is never updated at all.
  @identities_dir "/etc/troupe/mcp-identities"
  @identities_file "identities.json"

  # Where the plane's control CA is in a pod, mounted the same way and for the same
  # reason: the kubelet replaces the file when the operator writes a renewed CA, and the
  # link reads it again at each dial.
  @plane_ca_dir "/etc/troupe/plane-ca"
  @plane_ca_file "ca.crt"

  # The cluster's resolver, as both network policies select it: CoreDNS keeps the
  # `k8s-app` label kube-dns had, in the namespace kube-dns ran in.
  @dns_namespace "kube-system"
  @dns_app "kube-dns"

  # Where a NodeLocal DNSCache listens on each node, as its manifests and most clusters
  # that run one have it: a link-local address, which a worker is otherwise denied.
  @node_local_dns "169.254.20.10"

  @doc "Every object a profile implies, in dependency order."
  @spec for_profile(Profile.t(), Policy.t(), Settings.t()) :: [map()]
  def for_profile(%Profile{} = profile, %Policy{} = policy, %Settings{} = settings) do
    namespace = Names.namespace(policy.namespace_prefix, profile.name)

    List.flatten([
      namespace(namespace, profile, settings),
      service_account(namespace, profile),
      mcp_identities(namespace, profile),
      plane_ca(namespace, profile, settings),
      team_claims(namespace, profile),
      org_claim(namespace, profile, policy),
      headless_service(namespace, profile, policy),
      pod_services(namespace, profile, policy),
      pod_ingresses(namespace, profile, policy, settings),
      network_policy(namespace, profile, policy, settings),
      cilium_network_policy(namespace, profile, settings),
      pod_disruption_budget(namespace, profile, policy),
      stateful_set(namespace, profile, policy, settings)
    ])
  end

  @doc """
  The identities of everything `for_profile/3` produces, for pruning.

  Nothing in a worker namespace carries an owner reference, because it cannot: owner
  references may not cross namespaces, and the `WorkerProfile` lives in
  `troupe-system` while its objects live in `troupe-w-<profile>`. Kubernetes would
  treat such an owner as missing and garbage-collect the lot — which it did, once.

  So the operator prunes instead: it lists what carries its labels and deletes whatever
  is no longer in this set. That is what scaling a profile down has to do anyway, since
  an Ingress for a pod that no longer exists is not garbage collected by anything.
  """
  @spec identities([map()]) :: MapSet.t({String.t(), String.t(), String.t()})
  def identities(resources) do
    resources
    |> Enum.map(&{&1["apiVersion"], &1["kind"], get_in(&1, ["metadata", "name"])})
    |> MapSet.new()
  end

  @doc """
  Whether a profile's workers have egress by hostname, as its `EgressByHostname`
  condition says it: the objects `for_profile/3` produced, and those of them that did not
  apply.

  The plane shows this per profile and cannot work it out for itself. Whether there is a
  `CiliumNetworkPolicy` at all is this installation's setting, and whether the cluster
  took it is this pass's apply; both are the operator's to know. Anything short of both
  is an allowlist checked at admission and at every reconcile, which is less, and the
  condition says which it is rather than leave the plane to claim the stronger one.
  """
  @spec egress_by_hostname([map()], [map()]) :: {boolean(), String.t(), String.t()}
  def egress_by_hostname(desired, failed) do
    cilium? = &(&1["kind"] == "CiliumNetworkPolicy")

    cond do
      not Enum.any?(desired, cilium?) ->
        {false, "NoCilium",
         "no CiliumNetworkPolicy: the egress allowlist is checked at admission and at " <>
           "every reconcile, not on the wire, and a worker reaches any public host on 443 and 80"}

      Enum.any?(failed, cilium?) ->
        {false, "CiliumPolicyNotApplied",
         "the CiliumNetworkPolicy did not apply, so nothing limits egress to the allowlist by hostname"}

      true ->
        {true, "CiliumFQDN",
         "a worker reaches the hosts its profile names, the installation's own OpenBao and " <>
           "object storage, and nothing else outside the cluster"}
    end
  end

  # -- namespace and identity -------------------------------------------------

  # `troupe.dev/workers=true` is what the plane's own NetworkPolicy selects on: the
  # control port is open to namespaces carrying it and to nothing else in the cluster.
  # It is put here rather than in `Names.managed_labels/1` because it says something
  # about the namespace — workers live in it — and nothing about the objects inside.
  #
  # And the Pod Security level its pods need, the same for enforce, audit and warn, so a
  # cluster whose default is higher admits them and nothing in the namespace is warned
  # about that the namespace was made for. Applied on every pass, so a namespace made
  # without them is labelled at the next one.
  defp namespace(namespace, profile, settings) do
    labels =
      profile.name
      |> Names.managed_labels()
      |> Map.put("troupe.dev/workers", "true")
      |> Map.merge(pod_security_labels(settings))

    %{
      "apiVersion" => "v1",
      "kind" => "Namespace",
      "metadata" => %{"name" => namespace, "labels" => labels}
    }
  end

  defp pod_security_labels(%Settings{pod_security_labels: true} = settings) do
    level = Settings.pod_security_level(settings)

    Map.new(~w(enforce audit warn), &{"pod-security.kubernetes.io/#{&1}", level})
  end

  defp pod_security_labels(_settings), do: %{}

  # `automountServiceAccountToken: false`, and the pod gets a *projected* token with
  # audience `troupe-plane` instead. A token scoped to one audience cannot be replayed
  # against the Kubernetes API, which is what makes a worker's enrolment credential
  # useless for anything else.
  defp service_account(namespace, profile) do
    %{
      "apiVersion" => "v1",
      "kind" => "ServiceAccount",
      "metadata" => metadata(Names.service_account(), namespace, profile),
      "automountServiceAccountToken" => false
    }
  end

  # Who the profile is at the servers it calls with client credentials (Decision 747), as
  # the file its pods read. A ConfigMap and not an environment variable because a
  # variable is in the pod template, and changing one (a rotation's new thumbprint and key
  # version) would replace every pod; a ConfigMap volume is replaced in place, and the
  # worker reads the file again whenever it asks for a token. Nothing in it is secret.
  # None at all for a profile with no identities, which is every profile before this.
  defp mcp_identities(_namespace, %Profile{mcp_identities: []}), do: []

  defp mcp_identities(namespace, profile) do
    entries = Enum.map(profile.mcp_identities, &MCPIdentity.to_spec/1)

    %{
      "apiVersion" => "v1",
      "kind" => "ConfigMap",
      "metadata" => metadata(Names.mcp_identities(), namespace, profile),
      "data" => %{@identities_file => Jason.encode!(entries)}
    }
  end

  # The CA of the plane's control certificate, copied into the namespace because a pod can
  # mount a ConfigMap of its own namespace only, and the Secret it comes from is the
  # plane's and holds the plane's key. Only the certificates (`Settings.with_plane_ca/1`),
  # and not secret: it proves nothing on its own. None where the installation gives pods
  # no CA, and none on a pass that could not read it, which the reconciler then leaves
  # standing rather than prunes.
  defp plane_ca(_namespace, _profile, %Settings{plane_ca: nil}), do: []

  defp plane_ca(namespace, profile, %Settings{plane_ca: pem}) do
    %{
      "apiVersion" => "v1",
      "kind" => "ConfigMap",
      "metadata" => metadata(Names.plane_ca(), namespace, profile),
      "data" => %{@plane_ca_file => pem}
    }
  end

  # -- storage ----------------------------------------------------------------

  # The claims that bind a team's shared volume into this namespace. A volume granted
  # `ro` is still claimed `ReadOnlyMany` rather than merely mounted read-only: the mode
  # is enforced by the cluster, not only by the pod spec that asks for it.
  #
  # Named by `team_claim_name/1`, the same expression the pod's volume uses. They were
  # two expressions that had to agree and did not: the plane projects a `claimName` of
  # `troupe-team-<name>`, the mount preferred it, and creation always used the operator's
  # own `team-<name>`. So the operator created one claim and mounted another, and the
  # pod stuck at `persistentvolumeclaim "troupe-team-…" not found` — a pod that cannot be
  # scheduled at all, which is every session on that profile.
  # What the plane declared, or the operator's own name when it declared nothing. One
  # expression, so the claim that is created and the claim that is mounted cannot differ.
  defp team_claim_name(team), do: team.claim_name || Names.team_claim(team.name)

  defp team_claims(namespace, profile) do
    Enum.map(profile.teams, fn team ->
      claim(
        team_claim_name(team),
        namespace,
        profile,
        team.storage_class,
        team.size || "10Gi",
        access_mode(team.mode)
      )
    end)
  end

  defp org_claim(_namespace, %Profile{org_mount: false}, _policy), do: []
  defp org_claim(_namespace, _profile, %Policy{org_volume: nil}), do: []

  defp org_claim(namespace, profile, %Policy{org_volume: org}) do
    [
      claim(
        Names.org_claim(),
        namespace,
        profile,
        Map.get(org, "storageClassName"),
        Map.get(org, "size", "10Gi"),
        "ReadOnlyMany"
      )
    ]
  end

  defp access_mode(:rw), do: "ReadWriteMany"
  defp access_mode(:ro), do: "ReadOnlyMany"

  defp claim(name, namespace, profile, storage_class, size, access_mode) do
    spec =
      %{
        "accessModes" => [access_mode],
        "resources" => %{"requests" => %{"storage" => size}}
      }
      |> put_unless_nil("storageClassName", storage_class)

    %{
      "apiVersion" => "v1",
      "kind" => "PersistentVolumeClaim",
      "metadata" => metadata(name, namespace, profile),
      "spec" => spec
    }
  end

  # -- services and addressing ------------------------------------------------

  defp headless_service(namespace, profile, policy) do
    %{
      "apiVersion" => "v1",
      "kind" => "Service",
      "metadata" =>
        metadata(Names.workload(policy.namespace_prefix, profile.name), namespace, profile),
      "spec" => %{
        "clusterIP" => "None",
        "selector" => Names.labels(profile.name),
        "ports" => [%{"name" => "harness", "port" => 4000, "targetPort" => 4000}]
      }
    }
  end

  # One Service and one Ingress per pod, not one per profile. A session lives on
  # exactly one pod, so a load balancer that sent the second connection somewhere else
  # would split a session's clients across pods that cannot see each other's state.
  defp pod_services(namespace, profile, policy) do
    for ordinal <- 0..(profile.replicas - 1)//1 do
      selector =
        Names.labels(profile.name)
        |> Map.put(
          "statefulset.kubernetes.io/pod-name",
          Names.pod(policy.namespace_prefix, profile.name, ordinal)
        )

      %{
        "apiVersion" => "v1",
        "kind" => "Service",
        "metadata" => metadata(Names.pod_service(profile.name, ordinal), namespace, profile),
        "spec" => %{
          "selector" => selector,
          "ports" => [%{"name" => "harness", "port" => 4000, "targetPort" => 4000}]
        }
      }
    end
  end

  defp pod_ingresses(namespace, profile, policy, settings) do
    for ordinal <- 0..(profile.replicas - 1)//1 do
      host = Names.host(profile.name, ordinal, policy.workers_domain)

      spec =
        %{
          "ingressClassName" => settings.ingress_class_name,
          "rules" => [
            %{
              "host" => host,
              "http" => %{
                "paths" => [
                  %{
                    "path" => "/",
                    "pathType" => "Prefix",
                    "backend" => %{
                      "service" => %{
                        "name" => Names.pod_service(profile.name, ordinal),
                        "port" => %{"number" => 4000}
                      }
                    }
                  }
                ]
              }
            }
          ]
        }
        |> put_unless_nil("tls", tls(profile.name, ordinal, host, settings))

      %{
        "apiVersion" => "networking.k8s.io/v1",
        "kind" => "Ingress",
        "metadata" =>
          Names.pod_service(profile.name, ordinal)
          |> metadata(namespace, profile)
          |> put_unless_nil("annotations", ingress_annotations(settings)),
        "spec" => spec
      }
    end
  end

  # Two ways to have a certificate, and the issuer wins where both are configured.
  #
  # With a cert-manager issuer each pod gets its own certificate for its own hostname,
  # in its own secret, over HTTP-01 — which works wherever the hostname already resolves
  # to the ingress controller, and therefore on any DNS host. Without one, every pod
  # shares a secret somebody else put in the namespace, which in practice is a wildcard
  # for `*.workers.<domain>` and can only be issued over DNS-01.
  defp tls(profile, ordinal, host, %Settings{cert_issuer: issuer}) when is_binary(issuer) do
    [%{"hosts" => [host], "secretName" => "#{Names.pod_service(profile, ordinal)}-tls"}]
  end

  defp tls(_profile, _ordinal, _host, %Settings{tls_secret_name: nil}), do: nil

  defp tls(_profile, _ordinal, host, %Settings{tls_secret_name: secret}) do
    [%{"hosts" => [host], "secretName" => secret}]
  end

  # ingress-nginx reads these. Another controller would ignore them at best, so they are
  # written only for the class they mean something to. The cert-manager annotation is
  # added on top where an issuer is configured, because that one is read by cert-manager
  # rather than by the ingress controller and is not class-specific.
  defp ingress_annotations(settings) do
    settings
    |> controller_annotations()
    |> put_unless_nil("cert-manager.io/cluster-issuer", settings.cert_issuer)
    |> case do
      empty when map_size(empty) == 0 -> nil
      annotations -> annotations
    end
  end

  defp controller_annotations(%Settings{ingress_class_name: "nginx"}) do
    %{
      # The harness connection is a long-lived WebSocket, not a request: the proxy has to
      # sit on an idle socket for as long as a session sits between two tool calls.
      "nginx.ingress.kubernetes.io/proxy-read-timeout" => "3600",
      "nginx.ingress.kubernetes.io/proxy-send-timeout" => "3600",
      # Concurrent connections per client address. A pod holds a handful of sessions and
      # each session a handful of clients, so fifty is a whole office behind one NAT
      # address rather than a limit anybody reaches by using the thing.
      "nginx.ingress.kubernetes.io/limit-connections" => "50"
    }
  end

  defp controller_annotations(_settings), do: %{}

  # -- network ----------------------------------------------------------------

  # Default-deny in both directions, then exactly what a worker needs. Standard
  # NetworkPolicy cannot express a hostname, so where Cilium is present the allowlist is
  # the `CiliumNetworkPolicy` alongside, and nothing in this object reaches outside the
  # cluster. It has to be nothing: Cilium enforces both objects and admits the union of
  # what they allow, so any wider rule here would be wider than the allowlist too, and
  # the FQDN rules could not take it back.
  #
  # Without Cilium there is nothing to write a hostname in, so the external destinations
  # stay one wide rule, with the installation's own OpenBao and object storage and the
  # profile's own endpoints beside it on their own ports, and the gap is written down
  # rather than hidden: a policy that silently allows more than it says is worse than one
  # that admits what it cannot do.
  defp network_policy(namespace, profile, policy, settings) do
    %{
      "apiVersion" => "networking.k8s.io/v1",
      "kind" => "NetworkPolicy",
      "metadata" =>
        metadata(Names.workload(policy.namespace_prefix, profile.name), namespace, profile),
      "spec" => %{
        "podSelector" => %{"matchLabels" => Names.labels(profile.name)},
        "policyTypes" => ["Ingress", "Egress"],
        "ingress" => [
          %{
            "from" => [
              %{"namespaceSelector" => %{"matchLabels" => %{"troupe.dev/ingress" => "true"}}}
            ],
            "ports" => [%{"protocol" => "TCP", "port" => 4000}]
          }
        ],
        "egress" => egress_rules(profile, settings)
      }
    }
  end

  defp egress_rules(profile, settings) do
    [
      # DNS, without which none of the rest resolves: the cluster's resolver, in the
      # namespace it runs in. The label alone would be any pod anywhere that carries it.
      %{
        "to" => [
          %{
            "namespaceSelector" => %{
              "matchLabels" => %{"kubernetes.io/metadata.name" => @dns_namespace}
            },
            "podSelector" => %{"matchLabels" => %{"k8s-app" => @dns_app}}
          }
        ],
        "ports" => [%{"protocol" => "UDP", "port" => 53}, %{"protocol" => "TCP", "port" => 53}]
      },
      # The plane's control listener, which is never exposed through ingress.
      %{
        "to" => [
          %{
            "namespaceSelector" => %{
              "matchLabels" => %{"kubernetes.io/metadata.name" => settings.plane_namespace}
            }
          }
        ],
        "ports" => [%{"protocol" => "TCP", "port" => settings.plane_control_port}]
      }
    ] ++
      public_rule(settings) ++ admitted_rules(profile, settings) ++ in_cluster_rules(profile, settings)
  end

  # Everything outside the cluster — the LLM endpoint, the MCP servers, the git hosts,
  # and OpenBao and object storage when they are external — as public addresses on 443
  # and 80, because that is as close as a NetworkPolicy can come to a list of names. Only
  # where there is no Cilium to hold the names instead; see `network_policy/4`.
  defp public_rule(%Settings{cilium_available: true}), do: []
  defp public_rule(_settings), do: [admission_rule({:public, Reach.public_ports()})]

  # And without Cilium, what is outside the cluster but not where the public rule reaches,
  # each on the port it names. OpenBao and object storage first (Decision 724): a hosted S3
  # service on 9000, a key manager at an address on the office network; a worker that
  # reaches neither activates no session. Then the profile's own endpoints (Decision 752):
  # an LLM gateway on 8443, an MCP server on the office network, an `egress.fqdns` entry
  # with a port. The public rule stays 443 and 80 for every other destination.
  #
  # An address is that one address. A name on another port is the public rule's addresses
  # on that port, since a NetworkPolicy cannot name a host; so a name that resolves to a
  # private address is admitted by nothing here, and such an endpoint has to be given by
  # its address, or admitted by a NetworkPolicy of the installation's own in the worker
  # namespace. A name on 443 or 80 needs nothing more.
  #
  # Which rules those are is `Troupe.WorkerProfile.Reach`'s to say, and the plane's refusal
  # and the profile's `EndpointUnreachable` read the same judgement: a profile's endpoint
  # at a loopback or link-local address gets no rule, and is what those name.
  defp admitted_rules(_profile, %Settings{cilium_available: true}), do: []

  defp admitted_rules(%Profile{} = profile, %Settings{} = settings) do
    platform =
      for url <- [settings.bao_address, settings.object_store_endpoint],
          host <- external_host(url),
          port = URI.parse(url).port,
          is_integer(port),
          admission <- Reach.admission(host, [port]),
          do: admission

    (platform ++ Reach.admitted(profile))
    |> Enum.uniq()
    |> Enum.map(&admission_rule/1)
  end

  defp admission_rule({to, ports}) do
    %{"to" => peers(to), "ports" => Enum.map(ports, &%{"protocol" => "TCP", "port" => &1})}
  end

  # The ranges left out are read from `Troupe.WorkerProfile.Reach` too, so the rule and the
  # judgement cannot drift apart.
  defp peers(:public), do: [%{"ipBlock" => %{"cidr" => "0.0.0.0/0", "except" => Reach.excepted()}}]
  defp peers(block), do: [%{"ipBlock" => %{"cidr" => block}}]

  # And when they are *not* external. A worker fetches its session key from the key
  # manager and reads and writes sealed segments in object storage; a pod that could
  # reach neither could not activate a session at all. The same goes for a model gateway,
  # an MCP server or an MCP identity's token endpoint the profile names by a `.svc` host. None of these is reachable by
  # an FQDN rule — the name resolves to a Service address, which Cilium translates to a
  # pod before it applies policy — nor by the public rule above, which leaves out the
  # private ranges a cluster lives in. So each is its namespace and its port.
  defp in_cluster_rules(%Profile{} = profile, %Settings{} = settings) do
    [settings.bao_address, settings.object_store_endpoint, profile.llm_endpoint]
    |> Enum.concat(Enum.map(profile.mcp_servers, & &1.url))
    |> Enum.concat(Enum.map(profile.mcp_identities, & &1.token_url))
    |> Enum.flat_map(&in_cluster_rule/1)
    |> Enum.uniq()
  end

  defp in_cluster_rule(nil), do: []

  defp in_cluster_rule(url) do
    # `URI.parse/1` fills the port in from the scheme, so by the time a host is in the
    # cluster the port is known.
    case URI.parse(url) do
      %URI{host: host, port: port} when is_binary(host) and is_integer(port) ->
        case cluster_namespace(host) do
          nil -> []
          namespace -> [namespace_rule(namespace, port)]
        end

      _other ->
        []
    end
  end

  # `openbao.troupe-system.svc` and `openbao.troupe-system.svc.cluster.local` both name
  # a Service in `troupe-system`. Anything else is a name this cluster does not serve,
  # and the FQDN rule covers it — or, without Cilium, the public one and
  # `admitted_rules/2`.
  defp cluster_namespace(host) do
    case String.split(host, ".") do
      [_service, namespace, "svc" | _rest] -> namespace
      _other -> nil
    end
  end

  defp namespace_rule(namespace, port) do
    %{
      "to" => [
        %{
          "namespaceSelector" => %{"matchLabels" => %{"kubernetes.io/metadata.name" => namespace}}
        }
      ],
      "ports" => [%{"protocol" => "TCP", "port" => port}]
    }
  end

  defp cilium_network_policy(_namespace, _profile, %Settings{cilium_available: false}), do: []

  # The allowlist, by name, or by address where a host is one: every host the profile
  # declares, the platform's own OpenBao and object storage where they are outside the
  # cluster, and nothing else outside it, since the NetworkPolicy beside it no longer
  # reaches past the cluster at all. And what no name reaches, denied.
  defp cilium_network_policy(namespace, profile, settings) do
    [
      %{
        "apiVersion" => "cilium.io/v2",
        "kind" => "CiliumNetworkPolicy",
        "metadata" => metadata("troupe-egress", namespace, profile),
        "spec" => %{
          "endpointSelector" => %{"matchLabels" => Names.labels(profile.name)},
          "egress" => [cilium_dns_rule() | allowlist_rules(profile, settings)],
          "egressDeny" => [deny_rule(settings)]
        }
      }
    ]
  end

  # A `toFQDNs` rule admits a name at whatever address Cilium watched it resolve to, so a
  # name in `allowedEgress` pointed at 169.254.169.254 reached the node's metadata service,
  # whatever `Reach.refused?/1` said of the profile's addresses (issue #361). The deny is
  # by address: link-local in both families and the two metadata addresses outside it.
  # Cilium takes a deny before any allow, this policy's or another's, so it holds whatever
  # name leads there.
  #
  # Except the installation's own OpenBao and object store, which it chose and which the
  # allowlist admits by address (Decision 758), and the address a NodeLocal DNSCache
  # listens on by convention: nothing here admits that, but a policy of the installation's
  # own that admits its DNS cache would be undone by a deny that covered it (Decision 856).
  defp deny_rule(settings) do
    blocks =
      for {block, kept} <- Reach.denied([@node_local_dns | platform_hosts(settings)]) do
        if kept == [], do: %{"cidr" => block}, else: %{"cidr" => block, "except" => kept}
      end

    %{"toCIDRSet" => blocks}
  end

  # A `toFQDNs` rule admits the addresses Cilium has watched a name resolve to, and it
  # watches only lookups that pass through its DNS proxy — which is what a `dns` rule on
  # the resolver's port turns on. Without one the FQDN rule learns nothing and admits
  # nothing. Every lookup is let through; it is the connection afterwards that the
  # allowlist decides.
  #
  # The namespace is a label here, and it has to be there: in a namespaced
  # `CiliumNetworkPolicy` an endpoint selector without one means this namespace, where
  # no resolver runs.
  defp cilium_dns_rule do
    %{
      "toEndpoints" => [
        %{
          "matchLabels" => %{
            "k8s:io.kubernetes.pod.namespace" => @dns_namespace,
            "k8s:k8s-app" => @dns_app
          }
        }
      ],
      "toPorts" => [
        %{
          "ports" => [%{"port" => "53", "protocol" => "ANY"}],
          "rules" => %{"dns" => [%{"matchPattern" => "*"}]}
        }
      ]
    }
  end

  # A host that is an address rather than a name is a `toCIDR` of that one address. As a
  # `matchName` it admitted nothing: Cilium learns what a name admits from the DNS
  # answers its proxy sees, and nothing looks an address up. Like the FQDN rule it names
  # no port, so the endpoint's own port needs nothing more.
  #
  # No rule at all where there is nothing to put in it, rather than a `toFQDNs` or a
  # `toCIDR` that is empty and means whatever the Cilium version at hand takes an empty
  # list to mean.
  #
  # Except a host of the profile's at a loopback or link-local address, or a cloud's
  # metadata address outside that range, which is left out as the NetworkPolicy leaves it
  # out without Cilium, with Cilium as without: from a pod, loopback is the pod itself, and
  # link-local is the node's, where a cloud's metadata service answers. The policy's
  # `allowedEgress` naming it is not enough. `EndpointUnreachable` says so on the profile,
  # from the same judgement.
  #
  # And an entry that is not a pattern (`Troupe.Policy.pattern?/1`) gets no rule at all.
  # The policy check refuses such a profile before anything is rendered; this holds
  # whatever path reaches here, because a bare `*` written as a `matchPattern` is every
  # name there is, and `**.` any number of labels.
  #
  # An entry written `host:port` is its host on that port alone (`Policy.host_and_port/1`):
  # the host is the name or the address, and the port a `toPorts` beside it, one rule per
  # port. As a `matchName` that carried the port it admitted nothing, and without Cilium the
  # NetworkPolicy admits the same entry on that port (`Reach.admitted/1`).
  defp allowlist_rules(profile, settings) do
    own =
      profile
      |> Profile.egress_destinations()
      |> Enum.filter(&Policy.pattern?/1)
      |> Enum.map(&Policy.host_and_port/1)
      |> Enum.reject(fn {host, _port} -> Reach.refused?(host) end)

    platform = for host <- platform_hosts(settings), do: {host, nil}

    (own ++ platform)
    |> Enum.uniq()
    |> Enum.group_by(fn {_host, port} -> port end, fn {host, _port} -> host end)
    |> Enum.sort_by(fn {port, _hosts} -> port || 0 end)
    |> Enum.flat_map(fn {port, hosts} -> port_rules(Enum.uniq(hosts), port) end)
  end

  defp port_rules(hosts, port) do
    {addresses, names} = Enum.split_with(hosts, &address_block/1)

    (fqdn_rule(names) ++ cidr_rule(addresses |> Enum.map(&address_block/1) |> Enum.uniq()))
    |> Enum.map(&on_port(&1, port))
  end

  defp on_port(rule, nil), do: rule

  defp on_port(rule, port),
    do: Map.put(rule, "toPorts", [%{"ports" => [%{"port" => Integer.to_string(port), "protocol" => "TCP"}]}])

  defp fqdn_rule([]), do: []
  defp fqdn_rule(hosts), do: [%{"toFQDNs" => Enum.map(hosts, &fqdn_selector/1)}]

  defp cidr_rule([]), do: []
  defp cidr_rule(blocks), do: [%{"toCIDR" => blocks}]

  # The one address a literal names, as a block of one in its shortest form, or `nil` for
  # a name. Strictly: `:inet.parse_address/1` also takes `10.1` for an address, which
  # nobody writing an endpoint means by it. Printed as `Reach` prints its blocks, so `::2`
  # is `::2/128` and not the dotted form `:inet.ntoa/1` gives it.
  defp address_block(host) do
    case :inet.parse_strict_address(String.to_charlist(host)) do
      {:ok, {_a, _b, _c, _d} = address} -> "#{Reach.ntoa(address)}/32"
      {:ok, address} -> "#{Reach.ntoa(address)}/128"
      {:error, _not_an_address} -> nil
    end
  end

  # OpenBao and object storage when they are *not* in the cluster: a hosted S3 service, a
  # key manager run somewhere else. They are the installation's, not the profile's, so
  # they are added here rather than to the profile's allowlist, which is what the plane
  # shows and admission checks. With Cilium nothing else admits them — the public rule is
  # gone and `in_cluster_rules/2` covers only a `.svc` host — and a worker that reaches
  # neither activates no session at all. An FQDN rule with no ports admits every port, so
  # an endpoint's own port needs nothing more.
  defp platform_hosts(%Settings{} = settings) do
    Enum.flat_map([settings.bao_address, settings.object_store_endpoint], &external_host/1)
  end

  defp external_host(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: host} when is_binary(host) and host != "" ->
        if cluster_namespace(host), do: [], else: [host]

      _other ->
        []
    end
  end

  defp external_host(_nil), do: []

  # `matchName` is an exact hostname and nothing else: a `*` in it is a literal star,
  # which no DNS answer ever carries, so a wildcard the policy admitted became a rule
  # that allowed nothing. `matchPattern` is what Cilium reads a wildcard with, and its
  # `*` stands for a run of hostname characters that does not include a dot — one label,
  # which is what `Troupe.Policy.matches?/2` and the admission CEL take `*.example.com`
  # to mean as well. The three agree, so a wildcard means the same thing wherever it is
  # checked. Only a pattern reaches here (`allowlist_rules/2`), so a star is a leading
  # label's and never a bare `*`.
  defp fqdn_selector(host) do
    if String.contains?(host, "*"),
      do: %{"matchPattern" => host},
      else: %{"matchName" => host}
  end

  defp pod_disruption_budget(namespace, profile, policy) do
    %{
      "apiVersion" => "policy/v1",
      "kind" => "PodDisruptionBudget",
      "metadata" =>
        metadata(Names.workload(policy.namespace_prefix, profile.name), namespace, profile),
      "spec" => %{
        # A pod holds live sessions, so at most one may be gone at a time — and a
        # single-replica profile is protected entirely, which is what an eviction
        # should have to argue with.
        "maxUnavailable" => 1,
        "selector" => %{"matchLabels" => Names.labels(profile.name)}
      }
    }
  end

  # -- the workload -----------------------------------------------------------

  defp stateful_set(namespace, profile, policy, settings) do
    name = Names.workload(policy.namespace_prefix, profile.name)

    %{
      "apiVersion" => "apps/v1",
      "kind" => "StatefulSet",
      "metadata" => metadata(name, namespace, profile),
      "spec" => %{
        "serviceName" => name,
        "replicas" => profile.replicas,
        "podManagementPolicy" => "Parallel",
        # A pod holds live sessions. Rolling it on an image change would kill work in
        # progress, so the profile reports `UpgradePending` and waits for a drain.
        "updateStrategy" => %{"type" => "OnDelete"},
        "selector" => %{"matchLabels" => Names.labels(profile.name)},
        "template" => %{
          "metadata" => %{"labels" => Names.labels(profile.name)},
          "spec" => pod_spec(profile, policy, settings)
        },
        "volumeClaimTemplates" => [data_volume_template(profile)]
      }
    }
  end

  # A pod's own disk: the working copies of its live sessions, and nothing that has to
  # outlive them — the log is in object storage. Sized by the profile, 20Gi when it does
  # not say, and on the cluster's default storage class unless it names one. A volume
  # claim template is immutable once the StatefulSet exists, so changing either
  # afterwards is a new StatefulSet rather than a resize, and the apply that tries to
  # change it in place is refused by the API server.
  defp data_volume_template(profile) do
    spec =
      %{
        "accessModes" => ["ReadWriteOnce"],
        "resources" => %{"requests" => %{"storage" => profile.storage_size || "20Gi"}}
      }
      |> put_unless_nil("storageClassName", profile.storage_class)

    %{"metadata" => %{"name" => Names.data_volume()}, "spec" => spec}
  end

  defp pod_spec(profile, policy, settings) do
    %{
      "serviceAccountName" => Names.service_account(),
      "automountServiceAccountToken" => false,
      "securityContext" => %{
        "runAsNonRoot" => true,
        "runAsUser" => 1000,
        "fsGroup" => 1000,
        "seccompProfile" => %{"type" => "RuntimeDefault"}
      },
      # Kubernetes injects a `<SERVICE>_PORT=tcp://ip:port` variable per Service for
      # Docker-links compatibility, and `troupe-plane-control` becomes
      # `TROUPE_PLANE_CONTROL_PORT` — the name a release reads a port number from. A pod
      # that inherited it would fail in its config provider before it logged anything.
      "enableServiceLinks" => false,
      "terminationGracePeriodSeconds" => settings.drain_timeout_seconds,
      "containers" => [container(profile, policy, settings)],
      "volumes" => volumes(profile, settings)
    }
    |> put_unless_nil("imagePullSecrets", pull_secrets(settings))
    |> Map.merge(user_namespace(settings))
  end

  # A user namespace of the pod's own, where the installation asks for one: the
  # container's root is then an unprivileged user on the node, and Kubernetes lets the
  # worker container's `/proc` go unmasked (`container_user_namespace/1`), which it allows
  # in nothing else. Bubblewrap mounts a fresh `/proc` for the sandbox, and the kernel
  # refuses that while the container's own has paths masked over. The two always come
  # together: an unmasked `/proc` outside a user namespace is never rendered.
  defp user_namespace(%Settings{worker_user_namespaces: true}), do: %{"hostUsers" => false}
  defp user_namespace(_settings), do: %{}

  defp container_user_namespace(%Settings{worker_user_namespaces: true}),
    do: %{"procMount" => "Unmasked"}

  defp container_user_namespace(_settings), do: %{}

  # The installation's AppArmor profile, which allows the mounts bubblewrap makes and keeps
  # the worker confined when it makes the sandbox's user namespace. Where a node enforces
  # AppArmor, the runtime's default profile refuses those mounts, and an unconfined process
  # is refused the namespace's uid map where the kernel restricts unprivileged user
  # namespaces. Off, the field is left out and the container keeps the runtime's default.
  defp container_apparmor(settings) do
    case Settings.worker_apparmor(settings) do
      nil -> %{}
      profile -> %{"appArmorProfile" => profile}
    end
  end

  defp pull_secrets(%Settings{image_pull_secrets: []}), do: nil
  defp pull_secrets(%Settings{image_pull_secrets: names}), do: Enum.map(names, &%{"name" => &1})

  defp container(profile, policy, settings) do
    %{
      "name" => "worker",
      "image" => profile.image,
      "imagePullPolicy" => "IfNotPresent",
      "ports" => [%{"name" => "harness", "containerPort" => 4000}],
      "env" => env(profile, policy, settings),
      "resources" => profile.resources,
      "volumeMounts" => volume_mounts(profile, settings),
      "readinessProbe" => probe("/health/ready"),
      "livenessProbe" => probe("/health/live"),
      "securityContext" =>
        Map.merge(
          %{
            "allowPrivilegeEscalation" => false,
            "readOnlyRootFilesystem" => false,
            # `bubblewrap` needs user namespaces, not privileges: every capability is
            # dropped and the sandbox is built from unprivileged namespaces.
            "capabilities" => %{"drop" => ["ALL"]},
            # And a seccomp profile that lets it make them. The runtime's default, which
            # the pod as a whole keeps, refuses a user namespace to a process without
            # CAP_SYS_ADMIN, and a pod under it refuses every command. This container's is
            # the installation's: the chart's profile, the default plus what bubblewrap
            # needs, or `Unconfined` on a development cluster.
            "seccompProfile" => Settings.worker_seccomp(settings)
          },
          Map.merge(container_user_namespace(settings), container_apparmor(settings))
        )
    }
  end

  defp probe(path) do
    %{
      "httpGet" => %{"path" => path, "port" => 4000},
      "initialDelaySeconds" => 5,
      "periodSeconds" => 5
    }
  end

  defp env(profile, policy, settings) do
    base = [
      # Two things a BEAM in a container gets wrong unless told.
      #
      # `+S` — the scheduler count comes from the host's CPU count, which in a container
      # is the node's. Only the downward API knows the pod's real limit.
      #
      # `+Q` — the port table is sized from `RLIMIT_NOFILE`, which containerd sets to
      # 1073741816. The table is then 1.5GB, allocated before a module is loaded, and the
      # pod is OOMKilled in a second with nothing in its log.
      %{
        "name" => "TROUPE_SCHEDULERS",
        "valueFrom" => %{
          "resourceFieldRef" => %{
            "containerName" => "worker",
            "resource" => "limits.cpu",
            "divisor" => "1"
          }
        }
      },
      %{
        "name" => "ERL_FLAGS",
        "value" => "+S $(TROUPE_SCHEDULERS):$(TROUPE_SCHEDULERS) +Q #{settings.max_ports}"
      },
      # Without this the release boots an empty supervision tree, which is what the same
      # image does on a laptop and must not do here.
      %{"name" => "TROUPE_WORKER_AUTOSTART", "value" => "true"},
      # And this is what makes the volume below a volume rather than a decoration. Without
      # it the worker writes to `$HOME/.local/state/troupe`, which is the container's own
      # ephemeral layer: the sealed-segment cache, the materialised bundles and every
      # restored workspace went there, and a pod restart threw all of it away while the
      # PersistentVolumeClaim this profile provisions sat empty. Nothing was *lost* —
      # sessions are in object storage and that is the point of sealing them — but every
      # restart paid to fetch and unpack everything again, and the volume's size class
      # decided nothing at all.
      %{"name" => "TROUPE_STATE_HOME", "value" => @state_dir},
      %{"name" => "TROUPE_PROFILE", "value" => profile.name},
      %{
        "name" => "TROUPE_NAMESPACE",
        "value" => Names.namespace(policy.namespace_prefix, profile.name)
      },
      %{"name" => "TROUPE_WORKERS_DOMAIN", "value" => policy.workers_domain},
      %{"name" => "TROUPE_WORKERS_SCHEME", "value" => settings.workers_scheme},
      %{
        "name" => "TROUPE_PLANE_CONTROL",
        "value" => "#{settings.plane_control_host}:#{settings.plane_control_port}"
      },
      %{"name" => "TROUPE_BAO_ADDR", "value" => settings.bao_address},
      %{"name" => "TROUPE_OBJECT_ENDPOINT", "value" => settings.object_store_endpoint},
      %{"name" => "TROUPE_OBJECT_BUCKET", "value" => settings.object_store_bucket},
      %{"name" => "TROUPE_OBJECT_REGION", "value" => settings.object_store_region},
      %{"name" => "TROUPE_SESSIONS_PER_POD", "value" => to_string(profile.sessions_per_pod)},
      %{"name" => "TROUPE_CONFIG_CHANNEL", "value" => profile.config_bundle_channel},
      %{
        "name" => "TROUPE_POD_ORDINAL",
        "valueFrom" => %{"fieldRef" => %{"fieldPath" => "metadata.name"}}
      }
    ]

    base ++
      plane_ca_env(settings) ++
      bao_role_env(profile, settings) ++
      bao_auth_path_env(settings) ++
      workers_port_env(settings) ++
      allowed_origins_env(settings) ++
      object_store_env(settings) ++
      llm_env(profile) ++ mcp_env(profile) ++ identities_env(profile)
  end

  # The role the pod logs in to OpenBao under (Decision 753). Only where the installation
  # made one per profile: otherwise the worker's own default, `troupe-worker`, applies, and
  # a pod template that names nothing new is not a new revision every pod is replaced for.
  defp bao_role_env(_profile, %Settings{bao_role_per_profile: false}), do: []

  defp bao_role_env(profile, _settings),
    do: [%{"name" => "TROUPE_BAO_ROLE", "value" => KMSPolicy.worker_role_name(profile.name)}]

  # The mount the pod logs in at, the installation's as the plane's is. Named only where
  # it is not the worker's own default, for the same reason as the role.
  defp bao_auth_path_env(%Settings{bao_auth_path: path}) when path in [nil, "", "kubernetes"],
    do: []

  defp bao_auth_path_env(%Settings{bao_auth_path: path}),
    do: [%{"name" => "TROUPE_BAO_AUTH_PATH", "value" => path}]

  # With a CA the link dials the control port with TLS, trusts that CA and nothing else,
  # and checks the certificate against the name in `TROUPE_PLANE_CONTROL`, the control
  # Service's, which the certificate carries. By whether the installation gives pods the
  # CA, not by whether this pass could read it, so a pass that could not changes no pod.
  defp plane_ca_env(%Settings{plane_ca_path: nil}), do: []

  defp plane_ca_env(_settings) do
    [%{"name" => "TROUPE_PLANE_CA_PATH", "value" => Path.join(@plane_ca_dir, @plane_ca_file)}]
  end

  # Where the file is, which never changes; what is in it may.
  defp identities_env(%Profile{mcp_identities: []}), do: []

  defp identities_env(_profile) do
    [
      %{
        "name" => "TROUPE_MCP_IDENTITIES_PATH",
        "value" => Path.join(@identities_dir, @identities_file)
      }
    ]
  end

  # Only when there is a list: a pod with the variable absent admits no page, only the
  # desktop app and clients that are not browsers, and an empty string would say the same
  # thing less clearly.
  defp allowed_origins_env(%Settings{worker_allowed_origins: []}), do: []

  defp allowed_origins_env(%Settings{worker_allowed_origins: origins}) do
    [%{"name" => "TROUPE_ALLOWED_ORIGINS", "value" => Enum.join(origins, ",")}]
  end

  # A pod that has an endpoint and a bucket but no credentials signs with `nil` and
  # crashes inside the signer, which is a long way from where the mistake was made.
  defp object_store_env(%Settings{object_store_secret_name: nil}), do: []

  defp object_store_env(%Settings{object_store_secret_name: name}) do
    [
      {"TROUPE_OBJECT_ACCESS_KEY_ID", "access-key-id"},
      {"TROUPE_OBJECT_SECRET_ACCESS_KEY", "secret-access-key"}
    ]
    |> Enum.map(fn {variable, key} ->
      %{
        "name" => variable,
        "valueFrom" => %{"secretKeyRef" => %{"name" => name, "key" => key, "optional" => true}}
      }
    end)
  end

  defp workers_port_env(%Settings{workers_port: nil}), do: []

  defp workers_port_env(%Settings{workers_port: port}) do
    [%{"name" => "TROUPE_WORKERS_PORT", "value" => to_string(port)}]
  end

  defp llm_env(%Profile{llm_endpoint: nil}), do: []

  defp llm_env(profile) do
    endpoint =
      [
        %{"name" => "TROUPE_BASE_URL", "value" => profile.llm_endpoint},
        %{"name" => "TROUPE_PROVIDER", "value" => profile.llm_provider}
      ] ++
        model_env("TROUPE_MODEL", profile.llm_model) ++
        model_env("TROUPE_SMALL_MODEL", profile.llm_small_model) ++
        max_tokens_env(profile) ++
        max_effort_env(profile) ++
        prices_env(profile)

    key =
      if profile.llm_secret_name do
        [
          %{
            "name" => "TROUPE_API_KEY",
            "valueFrom" => %{
              "secretKeyRef" => %{
                "name" => profile.llm_secret_name,
                "key" => profile.llm_secret_key
              }
            }
          }
        ]
      else
        []
      end

    endpoint ++ key
  end

  defp model_env(_name, nil), do: []
  defp model_env(name, value), do: [%{"name" => name, "value" => value}]

  # The profile's output cap, which a session on the pod asks no model call past; absent,
  # the pods ask for the harness's default.
  defp max_tokens_env(%Profile{llm_max_tokens: tokens}) when is_integer(tokens),
    do: [%{"name" => "TROUPE_MAX_TOKENS", "value" => Integer.to_string(tokens)}]

  defp max_tokens_env(_profile), do: []

  # The highest reasoning effort a model call on the pod asks for; absent, nothing holds.
  defp max_effort_env(%Profile{llm_max_effort: word}) when is_binary(word),
    do: [%{"name" => "TROUPE_MAX_EFFORT", "value" => word}]

  defp max_effort_env(_profile), do: []

  # The profile's prices, as the `models.prices` a pod's config reads from
  # `TROUPE_MODEL_PRICES` (Decision 689): a gateway streaming a response says nothing of
  # its cost, and a pod has no catalog, so without these a model's calls cost nothing on
  # the ledger and no money budget applies to them. Sorted and in the config's own key
  # names, so the value is the same on every reconcile and rolls nothing.
  defp prices_env(%Profile{llm_prices: prices}) when map_size(prices) == 0, do: []

  defp prices_env(%Profile{llm_prices: prices}) do
    value =
      prices
      |> Enum.sort()
      |> Enum.map(fn {model, price} -> {model, price_config(price)} end)
      |> Jason.OrderedObject.new()
      |> Jason.encode!()

    [%{"name" => "TROUPE_MODEL_PRICES", "value" => value}]
  end

  defp price_config(price) do
    [
      {"input", "input"},
      {"output", "output"},
      {"cacheRead", "cache_read"},
      {"cacheWrite", "cache_write"}
    ]
    |> Enum.flat_map(fn {field, key} ->
      if is_number(price[field]), do: [{key, price[field]}], else: []
    end)
    |> Jason.OrderedObject.new()
  end

  # The profile's MCP servers, as a pod learns them before any bundle arrives: the list
  # itself in `TROUPE_MCP_SERVERS`, and one variable per credential.
  #
  # The list is JSON in one variable rather than a variable per field because the worker
  # already has a reader for exactly this shape — `Troupe.MCP.Server.from_config/1`, the
  # same one the bundle push goes through — and a second flattening would be a second
  # contract. The map keys are few enough that Erlang keeps them sorted, so the encoding
  # is stable across reconciles; an env value that changed with map order would roll the
  # StatefulSet for nothing.
  #
  # Every credential is `optional: true`. Without it a missing Secret is a pod stuck in
  # `CreateContainerConfigError` with the reason three `kubectl` calls away; with it the
  # pod starts, the variable is simply absent, the worker sends no credential to that
  # server, and the profile's `SecretMissing` condition says what is wrong and where.
  defp mcp_env(%Profile{mcp_servers: []}), do: []

  defp mcp_env(%Profile{mcp_servers: servers}) do
    credentials =
      for %MCPServer{secret_name: secret} = server when is_binary(secret) <- servers do
        %{
          "name" => MCPServer.credential_env(server),
          "valueFrom" => %{
            "secretKeyRef" => %{"name" => secret, "key" => server.secret_key, "optional" => true}
          }
        }
      end

    configs = Enum.map(servers, &mcp_server_config/1)

    [%{"name" => "TROUPE_MCP_SERVERS", "value" => Jason.encode!(configs)} | credentials]
  end

  # `credential_ref` is only written when there is a Secret behind it: a reference to a
  # variable nothing sets would be a lie the worker then had to see through. The other
  # optional fields are left out when the spec is silent, so the worker's own defaults
  # apply rather than a `null` it has to be taught to ignore.
  #
  # The mode is written for a server the profile calls as itself, and for one it calls as
  # the session's owner with the slot the owner's credential is in, which is what
  # `credential_ref` means in that mode (Decision 753): without it a pod read such a server
  # as one it calls as the profile, with no credential, until its first bundle said
  # otherwise. Left out for the default, so a profile whose servers are all called as the
  # profile with a Secret, or with nothing, keeps the value it had and its pods are not
  # replaced. Whether a call names who the turn is for is written only where it does, for
  # the same reason.
  defp mcp_server_config(%MCPServer{} = server) do
    %{
      "name" => server.name,
      "url" => server.url,
      "credential_ref" => credential_ref(server),
      "credential_mode" =>
        if(server.credential_mode in ["person", "client_credentials"],
          do: server.credential_mode
        ),
      "header" => server.header,
      "timeout_ms" => server.timeout_ms,
      "acting_for" => if(server.acting_for, do: true)
    }
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp credential_ref(%MCPServer{credential_mode: "person", credential_slot: slot}), do: slot
  defp credential_ref(%MCPServer{secret_name: nil}), do: nil
  defp credential_ref(server), do: MCPServer.credential_env(server)

  # The projected token is the pod's enrolment credential, and the only one it has.
  defp volumes(profile, settings) do
    # Two projected tokens rather than one automounted one. The default ServiceAccount
    # token is good at the API server and lasts as long as the pod; these are audience
    # -bound and short, so the one the plane accepts cannot open a session key and the one
    # the key manager accepts cannot enrol.
    token = %{
      "name" => "enrolment-token",
      "projected" => %{
        "sources" => [
          %{
            "serviceAccountToken" => %{
              "path" => "token",
              "audience" => Names.enrolment_audience(),
              "expirationSeconds" => 3600
            }
          },
          %{
            "serviceAccountToken" => %{
              "path" => "kms-token",
              "audience" => Names.kms_audience(),
              "expirationSeconds" => 3600
            }
          }
        ]
      }
    }

    team_volumes =
      Enum.map(profile.teams, fn team ->
        %{
          "name" => Names.team_claim(team.name),
          "persistentVolumeClaim" => %{
            "claimName" => team_claim_name(team),
            "readOnly" => team.mode == :ro
          }
        }
      end)

    org =
      if profile.org_mount do
        [
          %{
            "name" => Names.org_claim(),
            "persistentVolumeClaim" => %{"claimName" => Names.org_claim(), "readOnly" => true}
          }
        ]
      else
        []
      end

    [token] ++ identities_volume(profile) ++ plane_ca_volume(settings) ++ team_volumes ++ org
  end

  defp identities_volume(%Profile{mcp_identities: []}), do: []

  defp identities_volume(_profile) do
    [%{"name" => "mcp-identities", "configMap" => %{"name" => Names.mcp_identities()}}]
  end

  # Optional, so a pod made before the operator could first read the CA still starts: its
  # link says in its log that the CA is not there yet, and dials once the kubelet has put
  # the ConfigMap in place. It never falls back to plaintext.
  defp plane_ca_volume(%Settings{plane_ca_path: nil}), do: []

  defp plane_ca_volume(_settings) do
    [%{"name" => "plane-ca", "configMap" => %{"name" => Names.plane_ca(), "optional" => true}}]
  end

  defp volume_mounts(profile, settings) do
    base =
      [
        %{"name" => Names.data_volume(), "mountPath" => @state_dir},
        %{
          "name" => "enrolment-token",
          "mountPath" => "/var/run/secrets/troupe",
          "readOnly" => true
        }
      ] ++
        if(profile.mcp_identities == [],
          do: [],
          else: [
            %{"name" => "mcp-identities", "mountPath" => @identities_dir, "readOnly" => true}
          ]
        ) ++
        if(settings.plane_ca_path == nil,
          do: [],
          else: [%{"name" => "plane-ca", "mountPath" => @plane_ca_dir, "readOnly" => true}]
        )

    teams =
      Enum.map(profile.teams, fn team ->
        %{
          "name" => Names.team_claim(team.name),
          "mountPath" => "/mnt/teams/#{team.name}",
          "readOnly" => team.mode == :ro
        }
      end)

    org =
      if profile.org_mount do
        # Always read-only, whatever the profile asked for. The org volume is the one
        # mount several teams share, and a writable shared mount is a channel between
        # them.
        [%{"name" => Names.org_claim(), "mountPath" => "/mnt/org", "readOnly" => true}]
      else
        []
      end

    base ++ teams ++ org
  end

  # -- helpers ----------------------------------------------------------------

  defp metadata(name, namespace, profile) do
    %{"name" => name, "namespace" => namespace, "labels" => Names.managed_labels(profile.name)}
  end

  defp put_unless_nil(map, _key, nil), do: map
  defp put_unless_nil(map, key, value), do: Map.put(map, key, value)
end
